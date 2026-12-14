#!/usr/bin/env bash
# psono-ssh-agent — manages an ssh-agent with keys loaded from Psono

set -uo pipefail

CONFIG="${PSONO_AGENT_CONFIG:-$HOME/.config/psono-agent/config.json}"

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') [$1] $2"; }

expand_path() { echo "${1/#\~/$HOME}"; }

SOCKET_PATH=$(expand_path "$(jq -r '.socket_path' "$CONFIG")")
CACHE_DIR="$HOME/.cache/psono-agent"
REFRESH_INTERVAL=$(jq -r '.refresh_interval // 300' "$CONFIG")

mkdir -p "$CACHE_DIR"
chmod 700 "$CACHE_DIR"

# Remove stale socket
rm -f "$SOCKET_PATH"

# Start ssh-agent; eval captures SSH_AGENT_PID
eval "$(ssh-agent -a "$SOCKET_PATH")" >/dev/null
log INFO "ssh-agent started (pid $SSH_AGENT_PID) on $SOCKET_PATH"

cleanup() {
    log INFO "Shutting down..."
    kill "$SSH_AGENT_PID" 2>/dev/null || true
    rm -f "$SOCKET_PATH"
    exit 0
}
trap cleanup SIGTERM SIGINT

# SIGHUP triggers immediate reload (used by ssh wrapper on cache miss)
RELOAD_REQUESTED=0
request_reload() { RELOAD_REQUESTED=1; }
trap request_reload SIGHUP

# Fallback: fetch private key via API, ensure trailing newline, load with ssh-add
ssh_add_fallback() {
    local cfg="$1" sid="$2"
    local tmpkey
    tmpkey=$(mktemp "$CACHE_DIR/.tmpkey.XXXXXX")
    trap "rm -f '$tmpkey'" RETURN

    psonoci -c "$cfg" secret get "$sid" ssh_key_private > "$tmpkey" 2>/dev/null || return 1
    # Ensure trailing newline (psonoci may omit it, causing ssh-add to fail)
    [[ -s "$tmpkey" ]] || return 1
    [[ "$(tail -c1 "$tmpkey" | xxd -p)" == "0a" ]] || printf '\n' >> "$tmpkey"
    chmod 600 "$tmpkey"
    SSH_AUTH_SOCK="$SOCKET_PATH" ssh-add "$tmpkey" >/dev/null 2>&1
}

# Lists an account's secrets on stdout. The server rate-limits (HTTP 429) and one
# refused secret fails the whole listing, so retry with a growing pause.
# If `api-key secrets` fails due to an unsupported secret type in psonoci,
# fall back to `api-key info` + per-secret `secret get <id> json`, skipping
# only secrets that fail with "unsupported secret type".
fetch_secrets() {
    local name="$1" cfg="$2" delay out err errfile
    errfile=$(mktemp "$CACHE_DIR/.err.XXXXXX")
    trap "rm -f '$errfile'" RETURN

    # PSONO_AGENT_RETRY_DELAYS: seconds before each retry (tests shorten it).
    for delay in 0 ${PSONO_AGENT_RETRY_DELAYS:-5 15}; do
        [[ "$delay" != "0" ]] && sleep "$delay"
        if out=$(psonoci -c "$cfg" api-key secrets 2>"$errfile"); then
            echo "$out"
            return 0
        fi
        if grep -qi "unsupported secret type" "$errfile" 2>/dev/null; then
            log WARNING "api-key secrets hit unsupported secret type for '$name'; falling back to per-secret fetch" >&2
            local info acc='{}' sid item
            info=$(psonoci -c "$cfg" api-key info 2>/dev/null) || return 1
            while IFS= read -r sid; do
                [[ -z "$sid" ]] && continue
                if item=$(psonoci -c "$cfg" secret get "$sid" json 2>"$errfile") && [[ -n "$item" ]]; then
                    acc=$(jq -n --argjson acc "$acc" --arg id "$sid" --argjson item "$item" \
                        '$acc + {($id): $item}')
                elif grep -qi "unsupported secret type" "$errfile" 2>/dev/null; then
                    log WARNING "Skipped unsupported secret $sid in '$name'" >&2
                else
                    return 1
                fi
            done < <(echo "$info" | jq -r '.api_key_secrets[]? // empty')
            echo "$acc"
            return 0
        fi
    done
    return 1
}

load_keys() {
    local count=0 kept=0 full_sync=1
    local num_accounts
    local cache_obj='{}' prev_cache='{}' loaded_blobs
    num_accounts=$(jq '.accounts | length' "$CONFIG")

    # Last good cache: an account whose listing fails keeps its entries from here,
    # so a refused refresh never empties the wrapper's lookup table.
    if [[ -s "$CACHE_DIR/secrets.json" ]]; then
        prev_cache=$(jq -c 'if type == "object" then . else {} end' "$CACHE_DIR/secrets.json" 2>/dev/null) \
            || prev_cache='{}'
        [[ -z "$prev_cache" ]] && prev_cache='{}'
    fi

    # Key blobs the agent already holds; those keys need no request at all.
    loaded_blobs=$(SSH_AUTH_SOCK="$SOCKET_PATH" ssh-add -L 2>/dev/null | awk '{print $2}')

    for i in $(seq 0 $((num_accounts - 1))); do
        local name psono_cfg secrets secret_ids
        name=$(jq -r ".accounts[$i].name" "$CONFIG")
        psono_cfg=$(expand_path "$(jq -r ".accounts[$i].psono_config" "$CONFIG")")

        if ! secrets=$(fetch_secrets "$name" "$psono_cfg"); then
            log ERROR "Failed to fetch secrets for '$name'; keeping its cached entries"
            full_sync=0
            cache_obj=$(echo "$prev_cache" | jq --arg cfg "$psono_cfg" --argjson existing "$cache_obj" '
                $existing + with_entries(select(.value.psono_config == $cfg))
            ')
            continue
        fi

        # api-key secrets returns secret_type="SSHKey"; secret get json returns type="ssh_key"
        secrets=$(echo "$secrets" | jq 'with_entries(select(.value.secret_type == "SSHKey" or .value.type == "ssh_key"))')

        # Build cache: title → { notes, secret_id, psono_config }
        cache_obj=$(echo "$secrets" | jq --arg cfg "$psono_cfg" --argjson existing "$cache_obj" '
            reduce to_entries[] as $e ($existing;
                .[$e.value.title] = {
                    notes: ($e.value.notes // ""),
                    secret_id: $e.key,
                    psono_config: $cfg
                }
            )
        ')

        while IFS= read -r secret_id; do
            local title pubkey blob
            title=$(echo "$secrets" | jq -r ".\"$secret_id\".title // \"${secret_id:0:8}\"")
            # The listing carries the public key: no extra request to read it.
            # In per-secret fallback mode, `secret get <id> json` omits ssh_key,
            # so fetch ssh_key_public once here.
            pubkey=$(echo "$secrets" | jq -r ".\"$secret_id\".ssh_key.key_public // \"\"")
            if [[ -z "$pubkey" ]]; then
                pubkey=$(psonoci -c "$psono_cfg" secret get "$secret_id" ssh_key_public 2>/dev/null || true)
            fi
            blob=$(awk 'NR==1 {print $2}' <<< "$pubkey")

            if [[ -n "$blob" ]] && grep -qxF -- "$blob" <<< "$loaded_blobs"; then
                # Same key as the one in Psono is already in the agent.
                kept=$((kept + 1))
            elif psonoci -c "$psono_cfg" ssh add "$secret_id" \
                --ssh-auth-sock-path "$SOCKET_PATH" >/dev/null 2>&1; then
                log INFO "Loaded [$name] $title"
                count=$((count + 1))
            elif ssh_add_fallback "$psono_cfg" "$secret_id"; then
                log INFO "Loaded [$name] $title (fallback)"
                count=$((count + 1))
            else
                log ERROR "Failed to load [$name] $title"
                full_sync=0
                continue
            fi

            # The key may have been replaced in Psono between the listing and the
            # add: publish the listed public key only when the agent holds it.
            # Read the list fully before matching: under pipefail, `grep -q` in the
            # same pipeline quits early and the pipeline then reports a failure.
            loaded_blobs=$(SSH_AUTH_SOCK="$SOCKET_PATH" ssh-add -L 2>/dev/null | awk '{print $2}')
            # A mismatch is either that race (the next refresh adds the new key) or a
            # secret whose stored public key does not belong to its private key.
            # Either way the host list is still complete; without a .pub file the
            # wrapper offers the agent's keys instead of pinning a wrong one.
            if [[ -n "$blob" ]] && ! grep -qxF -- "$blob" <<< "$loaded_blobs"; then
                log WARNING "Public key stored in Psono does not match the loaded key for [$name] $title"
                rm -f "$CACHE_DIR/$secret_id.pub"
                continue
            fi

            # Cache public key atomically for IdentityFile matching
            if [[ -n "$blob" ]]; then
                local pub="$CACHE_DIR/$secret_id.pub"
                if ( umask 077 && printf '%s\n' "$pubkey" > "$pub.tmp" ) && [[ -s "$pub.tmp" ]]; then
                    mv -f "$pub.tmp" "$pub"
                else
                    rm -f "$pub.tmp"
                fi
            fi
        done < <(echo "$secrets" | jq -r 'keys[]')
    done

    # Write cache atomically (owner-only). A short or failed write (full disk)
    # must not replace the good cache nor count as a complete refresh.
    if ( umask 077 && echo "$cache_obj" > "$CACHE_DIR/secrets.json.tmp" ) \
        && jq -e 'type == "object"' "$CACHE_DIR/secrets.json.tmp" >/dev/null 2>&1 \
        && mv -f "$CACHE_DIR/secrets.json.tmp" "$CACHE_DIR/secrets.json"; then
        :
    else
        log ERROR "Could not write the cache; keeping the previous one"
        rm -f "$CACHE_DIR/secrets.json.tmp"
        full_sync=0
    fi
    ( umask 077 && echo "$SOCKET_PATH" > "$CACHE_DIR/socket_path" )
    # Stamp only a complete refresh: the wrapper trusts a miss in a recently
    # complete cache and skips the API.
    if [[ $full_sync -eq 1 ]]; then
        ( umask 077 && date +%s > "$CACHE_DIR/last_full_sync" )
    fi
    log INFO "Total: $count key(s) loaded, $kept already in agent, cache written (complete: $full_sync)"
}

## Write PID file for ssh wrapper to signal reload
echo $$ > "$CACHE_DIR/daemon.pid"

while true; do
    log INFO "Loading keys from Psono..."
    load_keys
    RELOAD_REQUESTED=0
    # Sleep in short intervals to respond to SIGHUP promptly
    local_elapsed=0
    while [[ $local_elapsed -lt $REFRESH_INTERVAL && $RELOAD_REQUESTED -eq 0 ]]; do
        sleep 1
        local_elapsed=$((local_elapsed + 1))
    done
    if [[ $RELOAD_REQUESTED -eq 1 ]]; then
        log INFO "Reload requested via SIGHUP"
    fi
done
