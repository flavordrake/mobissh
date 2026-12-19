#!/usr/bin/env bash
# scripts/lib/mac-hub.sh - hub-capability access to the fleet Mac, sourced by
# scripts/ios-check.sh and scripts/testflight.sh (#1317).
#
# Every connection goes through scripts/mac-ssh.sh: mobissh's own Mac account
# (hubbuild-mobissh), a fresh `hub acquire` token per SSH connection sent as the first
# stdin line, never in argv (homelab ingress contract, 2026-12-19). rsync uses the same
# script as its transport, so it gets its own token per connection too.
# The caller sets: MAC_SSH MAC_REPO REPO_ROOT HUB_BIN EVENTS and defines err().

MAC_SSH_BIN="${REPO_ROOT}/scripts/mac-ssh.sh"
export HUB_BIN EVENTS MAC_HANDLE MAC_OFFER

# Run one remote command. $1 = remote command, $2 = log file (optional).
# The caller's stdin reaches the remote command after the token line.
mac() {
  local rc=0
  if [[ -n "${2:-}" ]]; then
    "$MAC_SSH_BIN" "$MAC_SSH" "$1" 2>&1 | tee "$2" || rc=${PIPESTATUS[0]}
  else
    "$MAC_SSH_BIN" "$MAC_SSH" "$1" || rc=$?
  fi
  if [[ "$rc" -eq 70 ]]; then
    err "hub acquire failed twice at $(date -u +%Y-%m-%dT%H:%M:%SZ) (hub: ${HUB_BIN:-not found}); see ${EVENTS}. Stopping."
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
  if ! mac "mkdir -p ${MAC_REPO}" "$1"; then
    note_denies "$1"
    return 1
  fi
  if ! rsync -a --delete -e "$MAC_SSH_BIN" \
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
