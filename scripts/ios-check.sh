#!/usr/bin/env bash
# scripts/ios-check.sh — iOS simulator check on the fleet Mac, driven from fd-dev (#1317, I0).
#
# Modelled on onetap-ios's ios-check.sh and scripts/mac-build-via-hub.sh. The Mac
# (matts-macbook-air, the only Xcode host) is reached ONLY through the hub capability:
# one `hub acquire` token per remote call, the token leading the remote command (a
# forced command inspects the command string), and for rsync via
# --rsync-path="RELAYGENT_CAPTOKEN=<tok> rsync". The Mac is shared: a token is taken
# only around an Xcode/remote step, and fd-dev-side work (the fixture bridge) never
# holds one. The session never moves to the Mac.
#
# Steps: sync the tree -> flutter build ios --simulator (debug, unsigned) ->
#        sim-ctl.sh ensure + the simulator integration test (mac-connect-test.sh --target ios).
# Results: test-history/ios-check/<timestamp>/ (git-ignored): summary.txt, sync.log,
#          build.log, test.log, token-events.log. Exit 0 only if every step passed.
#
# Usage: scripts/ios-check.sh [--build-only]
#   --build-only   stop after the simulator build (skip the fixture bridge + test)
# Env: MAC_HANDLE MAC_OFFER MAC_SSH MAC_BREW_BIN, MAC_REPO (default: a sibling of the
#      macOS build's checkout, so rsync never dirties the tree `git pull` runs in),
#      IOS_CHECK_OUT (results dir), IOS_CHECK_TEST (default connect_smoke_test.dart)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MAC_HANDLE="${MAC_HANDLE:-host@matts-macbook-air}"
MAC_OFFER="${MAC_OFFER:-mac-build}"
MAC_SSH="${MAC_SSH:-mf@matts-macbook-air.tailbe5094.ts.net}"
MAC_REPO="${MAC_REPO:-/Users/mf/code/mobissh-ios-check}"
MAC_BREW_BIN="${MAC_BREW_BIN:-/opt/homebrew/bin}"
IOS_CHECK_TEST="${IOS_CHECK_TEST:-integration_test/connect_smoke_test.dart}"
HUB_BIN="$(command -v hub || true)"

BUILD_ONLY=0
[[ "${1:-}" == "--build-only" ]] && BUILD_ONLY=1

STAMP="$(date +%Y%m%dT%H%M%S%z)"
OUT="${IOS_CHECK_OUT:-${REPO_ROOT}/test-history/ios-check/${STAMP}}"
mkdir -p "$OUT"
EVENTS="${OUT}/token-events.log"
SUMMARY="${OUT}/summary.txt"
: > "$EVENTS"
: > "$SUMMARY"

log() { echo "> [ios-check] $*"; }
err() { echo "! [ios-check] $*" >&2; }
note() { echo "$*" | tee -a "$SUMMARY"; }

# Acquire a token, retrying ONCE. A rejection is recorded (UTC + hub path) and never
# worked around: token problems are a known fleet issue (homelab#53). The token goes to
# stdout only; it is never logged or written to a file.
acquire() {
  local attempt tok
  for attempt in 1 2; do
    if tok="$("$HUB_BIN" acquire "$MAC_HANDLE" "$MAC_OFFER" 2>>"$EVENTS")" && [[ -n "$tok" ]]; then
      printf '%s' "$tok"
      return 0
    fi
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) acquire attempt ${attempt} failed (hub: ${HUB_BIN:-not found})" >> "$EVENTS"
  done
  return 70
}

# Run one remote command with its own token. $1 = remote command, $2 = log file (optional).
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

fail() {
  note "FAIL: $1"
  note "results: ${OUT}"
  exit 1
}

if [[ -z "$HUB_BIN" ]]; then
  fail "hub not on PATH"
fi

# Mac PATH: a non-interactive ssh has no Homebrew bin (flutter, cocoapods, socat).
REMOTE_ENV="export PATH=${MAC_BREW_BIN}:\$PATH; export LANG=en_US.UTF-8; cd ${MAC_REPO}"

log "sync -> ${MAC_SSH}:${MAC_REPO}"
if ! mac "mkdir -p ${MAC_REPO}" "${OUT}/sync.log"; then
  note_denies "${OUT}/sync.log"
  fail "mkdir on the Mac (token or ssh)"
fi
if ! tok="$(acquire)"; then
  fail "hub acquire failed twice for rsync ($(date -u +%Y-%m-%dT%H:%M:%SZ), hub: ${HUB_BIN})"
fi
# Excludes keep the Mac's own build output (Pods, DerivedData, .dart_tool) across runs
# (no --delete-excluded), and keep fd-dev-only state off the Mac.
if ! rsync -a --delete -e "ssh -o BatchMode=yes" --rsync-path="RELAYGENT_CAPTOKEN=${tok} rsync" \
  --exclude .git/ --exclude .claude/ --exclude .traces/ --exclude test-history/ --exclude test-results/ \
  --exclude node_modules/ --exclude native-dist/ --exclude 'public/*.apk' \
  --exclude native/build/ --exclude native/.dart_tool/ --exclude native/ios/Pods/ \
  --exclude native/android/.gradle/ --exclude native/android/build/ \
  "${REPO_ROOT}/" "${MAC_SSH}:${MAC_REPO}/" >> "${OUT}/sync.log" 2>&1; then
  unset tok
  note_denies "${OUT}/sync.log"
  fail "rsync (see sync.log)"
fi
unset tok

log "flutter build ios --simulator (debug, unsigned)"
BUILD_CMD="bash -c '${REMOTE_ENV}; cd native && flutter pub get && flutter build ios --simulator --debug'"
if ! mac "$BUILD_CMD" "${OUT}/build.log"; then
  note_denies "${OUT}/build.log"
  fail "flutter build ios --simulator (see build.log)"
fi
note "PASS: flutter build ios --simulator"

if [[ "$BUILD_ONLY" -eq 1 ]]; then
  note "SKIP: simulator test (--build-only)"
  note "PASS: ios-check (build only)"
  note "results: ${OUT}"
  exit 0
fi

# The fixture bridge is fd-dev-side work: no token held while it starts.
log "starting the fd-dev test-sshd tailnet bridge"
if ! "${REPO_ROOT}/scripts/testsshd-tailnet-bridge.sh" start >> "${OUT}/test.log" 2>&1; then
  fail "testsshd-tailnet-bridge.sh start (see test.log)"
fi

log "simulator ensure + ${IOS_CHECK_TEST}"
TEST_CMD="bash -c '${REMOTE_ENV}; scripts/mac/sim-ctl.sh ensure && scripts/mac/mac-connect-test.sh ${IOS_CHECK_TEST} --target ios'"
if ! mac "$TEST_CMD" "${OUT}/test-remote.log"; then
  note_denies "${OUT}/test-remote.log"
  fail "simulator test ${IOS_CHECK_TEST} (see test-remote.log)"
fi
note "PASS: simulator test ${IOS_CHECK_TEST}"
note "PASS: ios-check"
note "results: ${OUT}"
