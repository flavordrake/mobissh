#!/usr/bin/env bash
# scripts/testflight.sh - archive + export + upload MobiSSH to TestFlight from the fleet Mac (#1317, I2).
#
# Mac access follows scripts/lib/mac-hub.sh (hub capability, one token per remote call).
# Steps: preflight App Store Connect auth (read-only API call, BEFORE any Mac work) ->
#        sync the tree -> flutter build ios --release --no-codesign + xcodebuild archive
#        (CODE_SIGNING_ALLOWED=NO) -> scripts/mac/build-libghostty-vt-ios.sh install on the archived app
#        (App Store validity of ghostty.framework, #1317) -> xcodebuild -exportArchive (destination upload,
#        automatic signing via the API key).
# Version: native/pubspec.yaml `x.y.z[-STAGE]+B` -> CFBundleShortVersionString x.y.z,
#          CFBundleVersion B (the global, strictly increasing build ordinal).
# Key handling: the three APPSTORE_CONNECT_* values come from `hub secret --name mobissh-asc
#   --format json` piped to scripts/asc.py on stdin. They never touch env, argv, logs or
#   disk on fd-dev. For xcodebuild the .p8 is piped over ssh into a umask-077 dir on the
#   Mac, removed by `trap EXIT`; xcodebuild reads it only via -authenticationKeyPath.
# Results: test-history/testflight/<timestamp>/ (git-ignored): summary.txt, preflight.err,
#   sync.log, archive.log, export.log, token-events.log.
#
# Usage: scripts/testflight.sh [--dry-run]
#   --dry-run   print the steps; contact nothing (no hub, ssh, rsync or API call)
# Env: MAC_HANDLE MAC_OFFER MAC_SSH MAC_BREW_BIN, MAC_REPO (same checkout as ios-check.sh),
#      TESTFLIGHT_OUT (results dir), ASC_TOOL (default scripts/asc.py),
#      TESTFLIGHT_PUBSPEC (default native/pubspec.yaml)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MAC_HANDLE="${MAC_HANDLE:-host@matts-macbook-air}"
MAC_OFFER="${MAC_OFFER:-mac-build}"
MAC_SSH="${MAC_SSH:-hubbuild-mobissh@matts-macbook-air.tailbe5094.ts.net}"
MAC_REPO="${MAC_REPO:-/Users/hubbuild-mobissh/code/mobissh-ios-check}"
MAC_BREW_BIN="${MAC_BREW_BIN:-/opt/homebrew/bin}"
ASC_TOOL="${ASC_TOOL:-${REPO_ROOT}/scripts/asc.py}"
PUBSPEC="${TESTFLIGHT_PUBSPEC:-${REPO_ROOT}/native/pubspec.yaml}"
HUB_BIN="$(command -v hub || true)"
BUNDLE_ID="dev.flavordrake.mobissh"

DRY_RUN=0
[[ "${1:-}" == "--dry-run" ]] && DRY_RUN=1

STAMP="$(date +%Y%m%dT%H%M%S%z)"
OUT="${TESTFLIGHT_OUT:-${REPO_ROOT}/test-history/testflight/${STAMP}}"
mkdir -p "$OUT"
EVENTS="${OUT}/token-events.log"
SUMMARY="${OUT}/summary.txt"
: > "$EVENTS"
: > "$SUMMARY"

log() { echo "> [testflight] $*"; }
err() { echo "! [testflight] $*" >&2; }
note() { echo "$*" | tee -a "$SUMMARY"; }
fail() {
  note "FAIL: $1"
  note "results: ${OUT}"
  exit 1
}

# shellcheck source=lib/mac-hub.sh
source "${REPO_ROOT}/scripts/lib/mac-hub.sh"

VERSION_LINE="$(sed -n 's/^version:[[:space:]]*//p' "$PUBSPEC" | head -n1)"
if [[ ! "$VERSION_LINE" =~ ^([0-9]+\.[0-9]+\.[0-9]+)(-[0-9A-Za-z.]+)?\+([0-9]+)$ ]]; then
  fail "cannot parse version '${VERSION_LINE}' in ${PUBSPEC} (want x.y.z[-STAGE]+B)"
fi
SHORT_VERSION="${BASH_REMATCH[1]}"
BUILD_NUMBER="${BASH_REMATCH[3]}"

# Mac PATH: Homebrew (cocoapods) is APPENDED so the account's own flutter wins;
# prepending it picked up another user's flutter checkout (git "dubious ownership").
REMOTE_ENV="export PATH=\$PATH:${MAC_BREW_BIN}; export LANG=en_US.UTF-8; cd ${MAC_REPO}/native"
ARCHIVE="build/ios/MobiSSH.xcarchive"
# ghostty.framework (libghostty's Zig-linked prebuilt dylib) is not App Store valid as shipped:
# __text sits inside the first 16KB page ("Mismatched Encryption Extents"), minos 17 vs the app's 16.
# Replace the archived binary with libghostty-vt built from the pinned Ghostty source as a static
# lib and linked by Apple's toolchain (#1317, #1331), before export re-signs it. The script prints
# the otool evidence and the symbol parity check; the plist floor is printed after.
APP="${ARCHIVE}/Products/Applications/Runner.app"
GFW="${APP}/Frameworks/ghostty.framework"
FIX_CMD="bash ../scripts/mac/build-libghostty-vt-ios.sh install ${APP} && plutil -p ${GFW}/Info.plist"
ARCHIVE_CMD="bash -c '${REMOTE_ENV}; flutter pub get && flutter build ios --release --no-codesign --build-name ${SHORT_VERSION} --build-number ${BUILD_NUMBER} && xcodebuild archive -workspace ios/Runner.xcworkspace -scheme Runner -configuration Release -archivePath ${ARCHIVE} CODE_SIGNING_ALLOWED=NO && ${FIX_CMD}'"
# The .p8 arrives on this command's stdin. The team id is not a secret.
# Export runs with Apple's tools first on PATH: Homebrew rsync 3.4 rejects
# openrsync's --extended-attributes and export fails "Copy failed" (onetap-ios,
# fleet iOS protocol 2026-12).
export_cmd() {
  echo "bash -c '${REMOTE_ENV}; umask 077; K=\$(mktemp -d ${MAC_REPO}/.asc-key.XXXXXX); trap \"rm -rf \$K\" EXIT; cat > \$K/AuthKey.p8; sed s/__TEAM_ID__/$1/ ios/ExportOptions.plist > \$K/ExportOptions.plist; PATH=/usr/bin:/bin:/usr/sbin:/sbin:\$PATH xcodebuild -exportArchive -archivePath ${ARCHIVE} -exportOptionsPlist \$K/ExportOptions.plist -exportPath build/ios/export -allowProvisioningUpdates -authenticationKeyPath \$K/AuthKey.p8 -authenticationKeyID $2 -authenticationKeyIssuerID $3'"
}

note "version ${SHORT_VERSION} build ${BUILD_NUMBER} (from ${VERSION_LINE}), bundle ${BUNDLE_ID}"

if [[ "$DRY_RUN" -eq 1 ]]; then
  note "DRY-RUN: nothing is contacted. Steps in order:"
  note "1. preflight: hub secret --name mobissh-asc APPSTORE_CONNECT_* | asc.py preflight (GET /v1/apps?filter[bundleId]=${BUNDLE_ID}; team id from the API)"
  note "2. sync: hub acquire; ssh ${MAC_SSH} mkdir -p ${MAC_REPO}; hub acquire; rsync to ${MAC_SSH}:${MAC_REPO}/"
  note "3. archive: hub acquire; ssh ${MAC_SSH} flutter build ios --release --no-codesign --build-name ${SHORT_VERSION} --build-number ${BUILD_NUMBER}; xcodebuild archive CODE_SIGNING_ALLOWED=NO; scripts/mac/build-libghostty-vt-ios.sh install (Apple-linked libghostty-vt replaces the ghostty.framework binary; symbol parity, otool layout, codesign verify)"
  note "4. export+upload: hub acquire; hub secret | asc.py p8 | ssh ${MAC_SSH} (key to a umask 077 dir, trap EXIT removes it); xcodebuild -exportArchive -allowProvisioningUpdates -authenticationKeyPath"
  note "results: ${OUT}"
  exit 0
fi

if [[ -z "$HUB_BIN" ]]; then
  fail "hub not on PATH"
fi

secrets() { "$HUB_BIN" secret --name mobissh-asc --format json APPSTORE_CONNECT_KEY_ID APPSTORE_CONNECT_ISSUER_ID APPSTORE_CONNECT_KEY_P8; }

log "preflight: App Store Connect auth and app record"
rc=0
secrets | "$ASC_TOOL" preflight > "${OUT}/preflight.txt" 2> "${OUT}/preflight.err" || rc=$?
case "$rc" in
  0) ;;
  3) fail "App Store Connect rejected the API key (401/403). Owner action: create a Team key with the Admin role in App Store Connect (Users and Access, Integrations) and store its id, issuer id and .p8 in the vault as APPSTORE_CONNECT_KEY_ID, APPSTORE_CONNECT_ISSUER_ID, APPSTORE_CONNECT_KEY_P8 for mobissh. Not retrying." ;;
  4) fail "no App Store Connect app record for ${BUNDLE_ID}. Owner action: create the app in App Store Connect with bundle id ${BUNDLE_ID}. Nothing was built." ;;
  *) fail "preflight failed (exit ${rc}): $(cat "${OUT}/preflight.err")" ;;
esac
KEY_ID="$(sed -n 's/^key_id=//p' "${OUT}/preflight.txt")"
ISSUER_ID="$(sed -n 's/^issuer_id=//p' "${OUT}/preflight.txt")"
TEAM_ID="$(sed -n 's/^team_id=//p' "${OUT}/preflight.txt")"
if [[ -z "$KEY_ID" || -z "$ISSUER_ID" || -z "$TEAM_ID" ]]; then
  fail "preflight output incomplete (key_id, issuer_id, team_id needed)"
fi
# These are interpolated into the remote bash -c string and a sed expression: shape-check first.
[[ "$TEAM_ID" =~ ^[A-Z0-9]{1,20}$ ]] || fail "TEAM_ID from preflight has an unexpected shape (want [A-Z0-9]{1,20})"
[[ "$KEY_ID" =~ ^[A-Z0-9]{1,20}$ ]] || fail "KEY_ID from preflight has an unexpected shape (want [A-Z0-9]{1,20})"
shopt -s nocasematch
[[ "$ISSUER_ID" =~ ^[0-9a-f-]{36}$ ]] || { shopt -u nocasematch; fail "ISSUER_ID from preflight has an unexpected shape (want a UUID)"; }
shopt -u nocasematch
note "PASS: preflight (team ${TEAM_ID})"

log "sync -> ${MAC_SSH}:${MAC_REPO}"
if ! mac_sync "${OUT}/sync.log"; then
  fail "sync to the Mac (see sync.log)"
fi

log "archive ${SHORT_VERSION} (${BUILD_NUMBER})"
if ! mac "$ARCHIVE_CMD" "${OUT}/archive.log"; then
  note_denies "${OUT}/archive.log"
  fail "archive (see archive.log)"
fi
note "PASS: archive"

log "export + upload to TestFlight"
rc=0
secrets | "$ASC_TOOL" p8 | mac "$(export_cmd "$TEAM_ID" "$KEY_ID" "$ISSUER_ID")" "${OUT}/export.log" || rc=$?
if [[ "$rc" -ne 0 ]]; then
  note_denies "${OUT}/export.log"
  fail "export/upload (see export.log)"
fi
note "PASS: export + upload: ${SHORT_VERSION} (${BUILD_NUMBER}) sent to App Store Connect; processing finishes there before it shows in TestFlight"
note "results: ${OUT}"
