#!/usr/bin/env bash
# scripts/mac-ssh.sh - ssh to mobissh's own account on the fleet Mac through the hub
# capability (homelab ingress, 2026-12-19). Usage, as ssh: scripts/mac-ssh.sh HOST CMD...
# and as rsync's transport: rsync -e scripts/mac-ssh.sh ... "${MAC_SSH}:path".
#
# Contract (the Mac-side shim): a FRESH token per SSH connection, sent as the FIRST
# stdin line (exactly token + one newline), then the caller's stdin unchanged (binary
# safe, so rsync's protocol and a piped .p8 follow it). The token never goes in argv,
# a file or a log. The account and key are fixed to this project; the old shared mf
# login was retired, so there is no fallback.
#
# Env: MAC_KEY MAC_HANDLE MAC_OFFER HUB_BIN HUB_NAME EVENTS (token-event log, optional).
set -euo pipefail
set +x

MAC_KEY="${MAC_KEY:-$HOME/.ssh/hubbuild-mobissh_ed25519}"
MAC_HANDLE="${MAC_HANDLE:-host@matts-macbook-air}"
MAC_OFFER="${MAC_OFFER:-mac-build}"
HUB_BIN="${HUB_BIN:-hub}"
HUB_NAME="${HUB_NAME:-mobissh}"
EVENTS="${EVENTS:-/dev/null}"

[[ $# -ge 1 ]] || { echo "usage: scripts/mac-ssh.sh HOST [CMD...]" >&2; exit 2; }

# One retry; a rejection is recorded with the time and never worked around. stdin is
# closed so the caller's stream is not consumed here.
tok=""
for attempt in 1 2; do
  if tok="$("$HUB_BIN" acquire --name "$HUB_NAME" "$MAC_HANDLE" "$MAC_OFFER" 2>>"$EVENTS" </dev/null)" && [[ -n "$tok" ]]; then
    break
  fi
  tok=""
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) acquire attempt ${attempt} failed (hub: ${HUB_BIN})" >> "$EVENTS"
done
if [[ -z "$tok" ]]; then
  echo "! [mac-ssh] hub acquire failed twice at $(date -u +%Y-%m-%dT%H:%M:%SZ); see ${EVENTS}" >&2
  exit 70
fi
if [[ "$tok" == *$'\n'* || "$tok" == *$'\r'* ]]; then
  echo "! [mac-ssh] token has a line break; refusing" >&2
  exit 70
fi

# Token line, then the caller's stdin byte for byte. The feeder is a separate process
# so it can be stopped when ssh exits: a remote command that reads nothing must not
# leave cat blocked on a terminal.
exec 4< <(printf '%s\n' "$tok"; exec cat)
feeder=$!
unset tok
rc=0
ssh -i "$MAC_KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=20 \
  -o ServerAliveInterval=15 -o ServerAliveCountMax=40 "$@" <&4 || rc=$?
exec 4<&-
if ! kill "$feeder" 2>/dev/null; then :; fi  # already exited at EOF: fine
exit "$rc"
