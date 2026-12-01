# ssh-with-psonoci

SSH key management backed by Psono. Private keys stay in Psono, never on disk.

## Architecture

Three components:

1. **`psono-ssh-agent.sh`** — systemd daemon that runs a real `ssh-agent` loaded with all Psono SSH keys. Refreshes keys on a configurable interval (`refresh_interval`). Writes a local cache (`~/.cache/psono-agent/`) of secrets metadata and public keys for fast wrapper lookups.

2. **`ssh`** (wrapper) — intercepts `ssh` invocations, matches host alias against Psono secret `title` (via local cache, falling back to API), parses `notes` as ssh_config directives (`HostName`, `Port`, `User`, `ProxyCommand`, etc.). Uses the persistent daemon agent with single-key restriction (`IdentitiesOnly`); falls back to a temp agent if the daemon is not running. Falls through to `/usr/bin/ssh` if no match.

3. **`psono-autofill`** — browser credential filler. Searches Psono secrets by keyword, retrieves username/password/TOTP internally, and injects them into browser form fields via `playwright-cli`. Credentials never appear in stdout, stderr, or AI conversation context. Also provides a safe `get` subcommand that only allows non-sensitive fields (username, url, title).

## Key Files

| File | Purpose |
|------|---------|
| `psono-ssh-agent.sh` | Background daemon (→ `~/.local/bin/`) |
| `ssh` | SSH wrapper (→ `~/.local/bin/`) |
| `scp` | SCP wrapper, delegates to ssh wrapper via `-S` (→ `~/.local/bin/`) |
| `psono-autofill` | Browser credential filler (→ `~/.local/bin/`) |
| `config.json` | Account list + agent settings (→ `~/.config/psono-agent/`) |
| `psono-ssh-agent.service` | Systemd unit (→ `~/.config/systemd/user/`) |
| `ssh-completion.bash` | Bash completion for ssh wrapper (→ `~/.local/share/bash-completion/completions/ssh`) |
| `setup.sh` | Interactive first-time setup |
| `psonoci.toml.example` | Template for psonoci credentials |

## Conventions

- Shell: bash (no Python dependencies)
- JSON parsing: `jq`
- Psono CLI: `psonoci` (v0.5+)
- Psono secret `title` = SSH Host alias; `notes` = ssh_config directives (one per line, `Key Value` format)
- Notes lines without a space are silently skipped (backward compat)
- Credential files (`~/.config/psonoci/*.toml`) must be chmod 600 and must never be committed
- Psono rate-limits (HTTP 429) and `psonoci api-key secrets` costs one request per secret, so API calls are budgeted: the daemon retries a refused listing, keeps a failed account's cached entries, takes public keys from the listing, and skips keys already in the agent; the wrapper skips the API on a miss while `~/.cache/psono-agent/last_full_sync` (written only by a complete refresh) is younger than `cache_fresh_seconds`

## Common Tasks

- **Add a host**: Create an SSH Key secret in Psono with `title` = host alias, `notes` = ssh_config directives
- **Deploy changes**: Copy scripts to `~/.local/bin/`, service to `~/.config/systemd/user/`, then `systemctl --user restart psono-ssh-agent`
- **Test**: `tests/run.sh` (stub `psonoci`, temp `HOME`; covers the rate-limit handling), then `ssh <host-alias>` or `SSH_AUTH_SOCK=~/.ssh/psono-agent.sock ssh-add -l`
- **Push**: `GIT_SSH_COMMAND="/usr/bin/ssh -i ~/.ssh/keys/github.com" git push` (until github.com key is in Psono)
