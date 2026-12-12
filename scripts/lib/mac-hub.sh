#!/usr/bin/env bash
# scripts/lib/mac-hub.sh - hub-capability access to the fleet Mac, sourced by
# scripts/ios-check.sh and scripts/testflight.sh (#1317).
#
# The Mac is reached ONLY through the hub capability: one `hub acquire` token per remote
# call, the token leading the remote command (a forced command inspects the command
# string), and for rsync via --rsync-path="RELAYGENT_CAPTOKEN=<tok> rsync".
# The caller sets: MAC_HANDLE MAC_OFFER MAC_SSH MAC_REPO REPO_ROOT HUB_BIN EVENTS and
# defines err().

# Acquire a token, retrying ONCE. A rejection is recorded (UTC + hub path) and never
# worked around: token problems are a known fleet issue (homelab#53). The token goes to
# stdout only; it is never logged or written to a file. stdin is closed so a piped
# secret meant for the remote command is never consumed here.
acquire() {
  local attempt tok
  for attempt in 1 2; do
    if tok="$("$HUB_BIN" acquire "$MAC_HANDLE" "$MAC_OFFER" 2>>"$EVENTS" </dev/null)" && [[ -n "$tok" ]]; then
      printf '%s' "$tok"
      return 0
    fi
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) acquire attempt ${attempt} failed (hub: ${HUB_BIN:-not found})" >> "$EVENTS"
  done
  return 70
}

# Run one remote command with its own token. $1 = remote command, $2 = log file (optional).
# The caller's stdin reaches the remote command.
mac() {
  local tok rc=0
  if ! tok="$(acquire)"; then
    err "hub acquire failed twice at $(date -u +%Y-%m-%dT%H:%M:%SZ) (hub: ${HUB_BIN:-not found}); see ${EVENTS}. Stopping."
    return 70
  fi
  if [[ -n "${2:-}" ]]; then
    ssh -o BatchMode=yes -o ConnectTimeout=20 -o ServerAliveInterval=15 -o ServerAliveCountMax=40 "$MAC_SSH" "RELAYGENT_CAPTOKEN=${tok} $1" 2>&1 | tee "$2" || rc=${PIPESTATUS[0]}
  else
    ssh -o BatchMode=yes -o ConnectTimeout=20 -o ServerAliveInterval=15 -o ServerAliveCountMax=40 "$MAC_SSH" "RELAYGENT_CAPTOKEN=${tok} $1" || rc=$?
  fi
  return "$rc"
}

# A DENY from the Mac is a token event too: record it with the time.
note_denies() {
  if grep -qE 'DENY|cap_bad_sig|cap_expired' "$1" 2>/dev/null; then
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) remote rejected the token (see $(basename "$1")); hub: ${HUB_BIN:-not found}" >> "$EVENTS"
  fi
}

# mkdir + rsync the tree to ${MAC_REPO}. $1 = log file. Returns non-zero on failure.
# Excludes keep the Mac's own build output (Pods, DerivedData, .dart_tool) across runs
# (no --delete-excluded), and keep fd-dev-only state off the Mac.
mac_sync() {
  local tok
  if ! mac "mkdir -p ${MAC_REPO}" "$1"; then
    note_denies "$1"
    return 1
  fi
  if ! tok="$(acquire)"; then
    err "hub acquire failed twice for rsync ($(date -u +%Y-%m-%dT%H:%M:%SZ), hub: ${HUB_BIN})"
    return 1
  fi
  if ! rsync -a --delete -e "ssh -o BatchMode=yes" --rsync-path="RELAYGENT_CAPTOKEN=${tok} rsync" \
    --exclude .git/ --exclude .claude/ --exclude .traces/ --exclude test-history/ --exclude test-results/ \
    --exclude node_modules/ --exclude native-dist/ --exclude 'public/*.apk' \
    --exclude native/build/ --exclude native/.dart_tool/ --exclude native/ios/Pods/ \
    --exclude native/android/.gradle/ --exclude native/android/build/ \
    "${REPO_ROOT}/" "${MAC_SSH}:${MAC_REPO}/" >> "$1" 2>&1; then
    note_denies "$1"
    return 1
  fi
  return 0
}
