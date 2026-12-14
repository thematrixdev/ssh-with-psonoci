#!/usr/bin/env bash
# Behaviour tests for the rate-limit handling, run against a stub `psonoci`.
# Usage: tests/run.sh   (exit 0 = all passed)
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
FAILS=0
DAEMON_PID=""

cleanup() {
    [[ -n "$DAEMON_PID" ]] && kill "$DAEMON_PID" 2>/dev/null
    sleep 0.3
    rm -rf "$T"
}
trap cleanup EXIT

check() {
    local desc="$1"
    shift
    if "$@"; then
        echo "ok   - $desc"
        return
    fi
    echo "FAIL - $desc"
    FAILS=$((FAILS + 1))
}

export HOME="$T/home"
BIN="$T/bin"
STATE="$T/state"
CACHE="$HOME/.cache/psono-agent"
mkdir -p "$HOME/.config/psono-agent" "$HOME/.ssh" "$BIN" "$STATE/keys"
export PATH="$BIN:$PATH"
export STUB_STATE="$STATE"
export PSONO_AGENT_RETRY_DELAYS="0.2 0.2"

# Two accounts, one SSH key each, plus one non-SSH secret in account a.
for id in id-a id-b; do
    ssh-keygen -q -t ed25519 -N '' -C "$id" -f "$STATE/keys/$id"
done
listing() {
    local id="$1" title="$2"
    jq -n --arg id "$id" --arg t "$title" --arg pub "$(cat "$STATE/keys/$id.pub")" \
        '{($id): {title: $t, notes: "User tester", secret_type: "SSHKey", ssh_key: {key_public: $pub}},
          "web-1": {title: "a website", notes: "", secret_type: "Website"}}'
}
listing id-a host-a > "$STATE/a.json"
listing id-b host-b > "$STATE/b.json"
touch "$HOME/.config/a.toml" "$HOME/.config/b.toml"

cat > "$HOME/.config/psono-agent/config.json" <<JSON
{"accounts": [{"name": "a", "psono_config": "$HOME/.config/a.toml"},
              {"name": "b", "psono_config": "$HOME/.config/b.toml"}],
 "socket_path": "$HOME/.ssh/agent.sock", "refresh_interval": 2}
JSON

# Stub psonoci: logs every call; `api-key secrets` fails for an account while
# $STUB_STATE/fail-<account> exists (what a 429 on one secret looks like).
cat > "$BIN/psonoci" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$STUB_STATE/calls.log"
acct=$(basename "$2" .toml)
shift 2
case "$1 $2" in
    "api-key secrets")
        if [[ -e "$STUB_STATE/unsupported-$acct" ]]; then
            echo "unsupported secret type" >&2
            exit 1
        fi
        [[ -e "$STUB_STATE/fail-$acct" ]] && exit 1
        # fail-once-<account>: refuse a single call, then answer again
        if [[ -e "$STUB_STATE/fail-once-$acct" ]]; then
            rm -f "$STUB_STATE/fail-once-$acct"
            exit 1
        fi
        cat "$STUB_STATE/$acct.json"
        ;;
    "api-key info")
        jq '{api_key_secrets: (keys + ["bad-secret"])}' "$STUB_STATE/$acct.json"
        ;;
    "secret get")
        sid="$3" field="$4"
        if [[ "$sid" == "bad-secret" ]]; then
            echo "unsupported secret type" >&2
            exit 1
        fi
        if [[ "$field" == "json" ]]; then
            jq --arg id "$sid" '.[$id] | del(.secret_type, .ssh_key) + {type: (if .secret_type == "SSHKey" then "ssh_key" else "website" end)}' "$STUB_STATE/$acct.json"
        elif [[ "$field" == "ssh_key_public" ]]; then
            cat "$STUB_STATE/keys/$sid.pub"
        else
            exit 1
        fi
        ;;
    "ssh add")
        SSH_AUTH_SOCK="$5" ssh-add "$STUB_STATE/keys/$3" 2>/dev/null
        ;;
    *)
        exit 1
        ;;
esac
STUB
chmod +x "$BIN/psonoci"

calls() { grep -c -- "$1" "$STATE/calls.log" 2>/dev/null || true; }
cached() { jq -e --arg h "$1" 'has($h)' "$CACHE/secrets.json" >/dev/null 2>&1; }
cycles() { grep -c "cache written" "$T/daemon.log" 2>/dev/null || true; }
wait_cycles() {
    local want="$1" i
    for i in $(seq 1 600); do
        [[ "$(cycles)" -ge "$want" ]] && return 0
        sleep 0.1
    done
    return 1
}

# --- daemon ---------------------------------------------------------------
bash "$ROOT/psono-ssh-agent.sh" > "$T/daemon.log" 2>&1 &
DAEMON_PID=$!
check "first refresh completes" wait_cycles 1
check "both hosts are cached" bash -c "jq -e 'has(\"host-a\") and has(\"host-b\")' '$CACHE/secrets.json' >/dev/null"
check "complete refresh is stamped" test -s "$CACHE/last_full_sync"
check "public key comes from the listing, with no extra request" \
    bash -c "cmp -s '$CACHE/id-a.pub' '$STATE/keys/id-a.pub' && [[ \$(grep -c 'secret get' '$STATE/calls.log') -eq 0 ]]"
check "each key was added once" test "$(calls 'ssh add')" -eq 2

n=$(cycles)
check "second refresh completes" wait_cycles $((n + 1))
check "keys already in the agent are not added again" test "$(calls 'ssh add')" -eq 2

# Account b gets refused: its hosts must stay, and the refresh is not complete.
stamp_before=$(cat "$CACHE/last_full_sync")
touch "$STATE/fail-b"
sleep 1.1
n=$(cycles)
check "refresh with a refused account finishes" wait_cycles $((n + 2))
check "refused account keeps its cached host" cached host-b
check "healthy account is still cached" cached host-a
check "incomplete refresh is reported" grep -q "complete: 0" "$T/daemon.log"
stamp_fail=$(cat "$CACHE/last_full_sync")
sleep 1.1
n=$(cycles)
wait_cycles $((n + 1))
check "stamp does not advance while an account is refused" test "$(cat "$CACHE/last_full_sync")" = "$stamp_fail"

rm -f "$STATE/fail-b"
n=$(cycles)
wait_cycles $((n + 2))
check "stamp advances again after recovery" test "$(cat "$CACHE/last_full_sync")" -gt "$stamp_before"

# One refused call inside a refresh: the retry must recover in the same
# refresh, so no failure is logged. Without a retry this logs an error.
errors_before=$(grep -c "Failed to fetch secrets" "$T/daemon.log")
touch "$STATE/fail-once-b"
n=$(cycles)
wait_cycles $((n + 2))
check "the single refusal was consumed" test ! -e "$STATE/fail-once-b"
check "a refused listing is retried within the same refresh" \
    test "$(grep -c "Failed to fetch secrets" "$T/daemon.log")" -eq "$errors_before"

# Listed public key that is not the loaded key (key replaced between the
# listing and the add, or a secret storing the wrong public key): it must not
# be published, or the wrapper would pin a key the agent does not hold. The
# host list is still complete, so the refresh still counts.
ssh-keygen -q -t ed25519 -N '' -C id-c -f "$STATE/keys/id-c"
ssh-keygen -q -t ed25519 -N '' -C other -f "$STATE/keys/other"
jq --arg pub "$(cat "$STATE/keys/other.pub")" \
    '. + {"id-c": {title: "host-c", notes: "", secret_type: "SSHKey", ssh_key: {key_public: $pub}}}' \
    "$STATE/a.json" > "$STATE/a.json.new" && mv "$STATE/a.json.new" "$STATE/a.json"
stamp_rot=$(cat "$CACHE/last_full_sync")
sleep 1.1
n=$(cycles)
wait_cycles $((n + 2))
check "mismatched public key is not published" test ! -s "$CACHE/id-c.pub"
check "mismatch is reported" grep -q "does not match the loaded key" "$T/daemon.log"
check "host with a mismatched key is still cached" cached host-c
check "refresh with a mismatched key still counts as complete" test "$(cat "$CACHE/last_full_sync")" -gt "$stamp_rot"
jq 'del(."id-c")' "$STATE/a.json" > "$STATE/a.json.new" && mv "$STATE/a.json.new" "$STATE/a.json"

# Account b has an unsupported secret type: api-key secrets fails immediately,
# daemon falls back to per-secret fetch, skips bad-secret, caches host-b, and
# still completes the sync without retrying api-key secrets.
touch "$STATE/unsupported-b"
rm -f "$CACHE/id-b.pub"
stamp_unsup=$(cat "$CACHE/last_full_sync")
sleep 1.1
n=$(cycles)
wait_cycles $((n + 2))
check "unsupported secret type falls back and keeps host cached" cached host-b
check "unsupported secret type publishes public key" cmp -s "$CACHE/id-b.pub" "$STATE/keys/id-b.pub"
check "unsupported secret is logged as skipped" grep -q "Skipped unsupported secret bad-secret" "$T/daemon.log"
check "refresh with skipped unsupported secret still counts as complete" test "$(cat "$CACHE/last_full_sync")" -gt "$stamp_unsup"
rm -f "$STATE/unsupported-b"

# Cache cannot be written (target directory read-only): the good cache stays
# and the refresh is not complete.
n=$(cycles)
wait_cycles $((n + 2))
good_cache=$(cat "$CACHE/secrets.json")
stamp_ro=$(cat "$CACHE/last_full_sync")
chmod 500 "$CACHE"
sleep 1.1
n=$(cycles)
wait_cycles $((n + 2))
chmod 700 "$CACHE"
check "unwritable cache keeps the previous content" test "$(cat "$CACHE/secrets.json")" = "$good_cache"
check "unwritable cache is not a complete refresh" test "$(cat "$CACHE/last_full_sync")" = "$stamp_ro"
kill "$DAEMON_PID" 2>/dev/null
wait "$DAEMON_PID" 2>/dev/null
DAEMON_PID=""

# --- wrapper --------------------------------------------------------------
: > "$STATE/calls.log"
date +%s > "$CACHE/last_full_sync"
bash "$ROOT/ssh" -G unknown-host >/dev/null 2>&1
check "miss in a complete, recent cache makes no API call" test "$(calls 'api-key')" -eq 0

echo $(( $(date +%s) - 7200 )) > "$CACHE/last_full_sync"
bash "$ROOT/ssh" -G unknown-host >/dev/null 2>&1
check "miss in an old cache falls back to the API" test "$(calls 'api-key')" -ge 1

: > "$STATE/calls.log"
rm -f "$CACHE/last_full_sync"
bash "$ROOT/ssh" -G unknown-host >/dev/null 2>&1
check "miss with no completed refresh falls back to the API" test "$(calls 'api-key')" -ge 1

: > "$STATE/calls.log"
out=$(bash "$ROOT/ssh" -G host-a 2>/dev/null | grep -i '^user ')
check "cached host uses its notes without an API call" \
    bash -c "[[ '$out' == 'user tester' && \$(grep -c 'api-key' '$STATE/calls.log') -eq 0 ]]"

: > "$STATE/calls.log"
rm -f "$CACHE/last_full_sync" "$CACHE/secrets.json"
touch "$STATE/unsupported-b"
out=$(bash "$ROOT/ssh" -G host-b 2>/dev/null | grep -i '^user ')
rm -f "$STATE/unsupported-b"
check "wrapper falls back to per-secret fetch on unsupported secret type" \
    bash -c "[[ '$out' == 'user tester' ]]"

echo
[[ $FAILS -eq 0 ]] && echo "all passed" || echo "$FAILS failed"
exit $FAILS
