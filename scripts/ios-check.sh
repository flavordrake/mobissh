#!/usr/bin/env bash
# scripts/ios-check.sh — iOS simulator check on the fleet Mac, driven from fd-dev (#1317, I0).
#
# Modelled on onetap-ios's ios-check.sh and scripts/mac-build-via-hub.sh. The Mac
# (matts-macbook-air, the only Xcode host) is reached ONLY through the hub capability:
# scripts/mac-ssh.sh, mobissh's own account, a fresh `hub acquire` token per SSH
# connection as the first stdin line (rsync uses the same transport, see
# scripts/lib/mac-hub.sh). The Mac is shared: a token is taken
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
MAC_SSH="${MAC_SSH:-hubbuild-mobissh@matts-macbook-air.tailbe5094.ts.net}"
MAC_REPO="${MAC_REPO:-/Users/hubbuild-mobissh/code/mobissh-ios-check}"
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

# shellcheck source=lib/mac-hub.sh
source "${REPO_ROOT}/scripts/lib/mac-hub.sh"

fail() {
  note "FAIL: $1"
  note "results: ${OUT}"
  exit 1
}

if [[ -z "$HUB_BIN" ]]; then
  fail "hub not on PATH"
fi

# Mac PATH: Homebrew (cocoapods, socat) is APPENDED so the account's own flutter wins;
# prepending it picked up another user's flutter checkout (git "dubious ownership").
REMOTE_ENV="export PATH=\$PATH:${MAC_BREW_BIN}; export LANG=en_US.UTF-8; cd ${MAC_REPO}"

log "sync -> ${MAC_SSH}:${MAC_REPO}"
if ! mac_sync "${OUT}/sync.log"; then
  fail "sync to the Mac (see sync.log)"
fi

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
