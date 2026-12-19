#!/usr/bin/env bash
# scripts/mac-build-via-hub.sh — build the macOS app on the fleet Mac via the hub
# capability path, then pull the artifact back to fd-dev for publishing.
#
# Supersedes the bus-DIRECTIVE dance in dispatch-mac-build.sh: the Mac now
# publishes a `build` offer and answers `hub acquire` with a host-signed token,
# and it accepts inbound ssh — so fd-dev can drive the build directly and PULL
# the result instead of the Mac pushing it.
#
#   1. hub find   — confirm the offer is up (the Mac is a laptop: health=static,
#                   so `up` does NOT prove it is awake)
#   2. token      — scripts/mac-ssh.sh: a fresh token per connection as the first
#                   stdin line, mobissh's own account (hubbuild-mobissh). Minted by
#                   the Mac's broker, so it IS the liveness check `find` cannot give.
#   3. ssh        — clone/pull + flutter build macos + ditto to a staged zip
#   4. rsync      — pull the zip back to fd-dev's ~/mobissh-native-dist
#
# Publishing stays on fd-dev (scripts/publish-native-macos.sh) — the Mac has no
# access to native-dist/ or native.html.
#
# PATH NOTE: a non-interactive ssh gets a minimal PATH and Homebrew's bin is not
# on it, so `flutter` is "not found" despite being installed. We prepend it
# explicitly rather than depending on the Mac's shell rc.
#
# Usage: [MAC_REF=<tag|sha>] scripts/mac-build-via-hub.sh [--no-pull]
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MOBISSH_LOGDIR="${MOBISSH_LOGDIR:-/tmp/mobissh/logs}"
MOBISSH_TMPDIR="${MOBISSH_TMPDIR:-/tmp/mobissh}"
mkdir -p "$MOBISSH_LOGDIR" "$MOBISSH_TMPDIR"
LOGFILE="${MOBISSH_LOGDIR}/mac-build-via-hub.log"
exec > >(tee -a "$LOGFILE") 2>&1

MAC_HANDLE="${MAC_HANDLE:-host@matts-macbook-air}"
MAC_OFFER="${MAC_OFFER:-mac-build}"
MAC_SSH="${MAC_SSH:-hubbuild-mobissh@matts-macbook-air.tailbe5094.ts.net}"
MAC_REPO="${MAC_REPO:-/Users/hubbuild-mobissh/code/mobissh}"
MAC_BREW_BIN="${MAC_BREW_BIN:-/opt/homebrew/bin}"
MAC_STAGE="${MAC_STAGE:-/Users/hubbuild-mobissh/mobissh-native-dist}"
LOCAL_STAGE="${LOCAL_STAGE:-$HOME/mobissh-native-dist}"
MAC_SSH_BIN="${REPO_ROOT}/scripts/mac-ssh.sh"
export MAC_HANDLE MAC_OFFER
export EVENTS="${MOBISSH_LOGDIR}/mac-build-token-events.log"

PULL=1
[[ "${1:-}" == "--no-pull" ]] && PULL=0

log() { echo "> [mac-build] $*"; }
err() { echo "! [mac-build] $*" >&2; }

# 1. Offer present?
log "checking the mac-build offer"
if ! hub find kind=build | grep -q "$MAC_OFFER"; then
  err "no '${MAC_OFFER}' offer from ${MAC_HANDLE} — check: hub find kind=build"
  exit 1
fi

# 2. Token: scripts/mac-ssh.sh acquires a fresh one per SSH connection and sends it
# as the first stdin line (homelab ingress contract, 2026-12-19), so nothing here
# holds or passes a token. The old shared mf login was retired; there is no fallback.

# 3. Build on the Mac. Single remote script: clone on first use, pull, then build with
# an explicit PATH. Keep it one invocation so a dropped connection can't leave a
# half-build. FDDEV_DEST is empty: the project account has no route to fd-dev, so the
# zip is pulled back in step 4.
log "building on ${MAC_SSH} (repo ${MAC_REPO})"
# MAC_REF=<tag|sha> builds that ref instead of main's head (e.g. a release tag after
# main has moved on); the checkout returns to main afterwards so the next plain
# build's `git pull --ff-only` still works.
if [[ -n "${MAC_REF:-}" ]]; then
  [[ "$MAC_REF" =~ ^[A-Za-z0-9._+/][A-Za-z0-9._+/-]*$ ]] || { err "MAC_REF has unexpected characters: ${MAC_REF}"; exit 1; }
  log "building ref ${MAC_REF}"
  REMOTE_GIT="git checkout main; git pull --ff-only; git fetch --tags origin; git checkout --detach ${MAC_REF}; trap \"git checkout main\" EXIT"
else
  REMOTE_GIT="git pull --ff-only"
fi
REMOTE_SCRIPT="set -euo pipefail; export PATH=\$PATH:${MAC_BREW_BIN}; export STAGE_DIR=${MAC_STAGE} FDDEV_DEST=; [ -d ${MAC_REPO}/.git ] || git clone https://github.com/flavordrake/mobissh ${MAC_REPO}; cd ${MAC_REPO}; ${REMOTE_GIT}; scripts/mac/build-native-macos.sh"

if ! "$MAC_SSH_BIN" "$MAC_SSH" "bash -c '${REMOTE_SCRIPT}'" </dev/null; then
  err "remote build FAILED — see the output above"
  exit 1
fi

if [[ "$PULL" -eq 0 ]]; then
  log "--no-pull: artifact left staged at ${MAC_SSH}:${MAC_STAGE}"
  exit 0
fi

# 4. Pull the newest staged zip back (the one this build just wrote) over the same
# capability transport.
log "pulling the artifact from ${MAC_SSH}:${MAC_STAGE}"
mkdir -p "$LOCAL_STAGE"
NEWEST="$("$MAC_SSH_BIN" "$MAC_SSH" "ls -t ${MAC_STAGE}/mobissh-native-macos-*.zip | head -1" </dev/null)"
if [[ -z "$NEWEST" ]]; then
  err "no staged zip found in ${MAC_STAGE}"
  exit 1
fi
if ! rsync -a -e "$MAC_SSH_BIN" "${MAC_SSH}:${NEWEST}" "$LOCAL_STAGE/"; then
  err "pull of ${NEWEST} failed"
  exit 1
fi
ARTIFACT="${LOCAL_STAGE}/$(basename "$NEWEST")"
log "pulled: ${ARTIFACT}"

echo
log "next: scripts/publish-native-macos.sh --from ${ARTIFACT} --version --stamp --commit --sha256"
log "(the build output above prints the exact --version/--stamp/--commit/--sha256 to use)"
