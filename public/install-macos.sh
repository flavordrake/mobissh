#!/bin/sh
# MobiSSH macOS installer: curl -fsSL https://mobissh.tailbe5094.ts.net/install-macos.sh | sh
#
# The app is ad-hoc signed (no Developer ID). Gatekeeper only assesses files that
# carry the com.apple.quarantine xattr, which browsers set and curl does not, so
# installing via curl avoids the "Open Anyway" dance. This script downloads over
# HTTPS, verifies the sha256 the server's manifest publishes, and installs. No sudo,
# no telemetry, nothing is sent but the three GET requests.
set -eu

BASE_URL="${MOBISSH_BASE_URL:-https://mobissh.tailbe5094.ts.net}"
BUNDLE_ID="com.flavordrake.mobissh"
APP_NAME="mobissh.app"

die() { echo "install-macos: $*" >&2; exit 1; }

[ "$(uname -s)" = "Darwin" ] || die "this installer is for macOS only"

# Install root. MOBISSH_INSTALL_DIR exists for tests only; real runs use /Applications,
# falling back to ~/Applications when it is not writable (never sudo).
if [ -n "${MOBISSH_INSTALL_DIR:-}" ]; then
  ROOT="$MOBISSH_INSTALL_DIR"
elif [ -w /Applications ]; then
  ROOT=/Applications
else
  ROOT="$HOME/Applications"
fi
mkdir -p "$ROOT"
[ -w "$ROOT" ] || die "$ROOT is not writable"

sha256_of() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | cut -d' ' -f1
  else sha256sum "$1" | cut -d' ' -f1; fi
}

# The manifest is pretty-printed JSON, one key per line (scripts/publish-native-macos.sh).
field() { sed -n "s/^ *\"$1\": *\"\\([^\"]*\\)\".*/\\1/p" "$MANIFEST" | head -n 1; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/mobissh-install.XXXXXX")"
STAGE=""
trap 'rm -rf "$WORK" ${STAGE:+"$STAGE"}' EXIT

MANIFEST="$WORK/macos-latest.json"
echo "Fetching manifest from $BASE_URL"
curl -fsSL "$BASE_URL/macos-latest.json" -o "$MANIFEST"
ZIP_NAME="$(field stamped)"
WANT_SHA="$(field sha256)"
VERSION="$(field version)"
[ -n "$ZIP_NAME" ] || die "manifest names no zip"
[ -n "$WANT_SHA" ] || die "manifest has no sha256; refusing to install"

echo "Downloading $ZIP_NAME"
curl -fSL "$BASE_URL/$ZIP_NAME" -o "$WORK/app.zip"
GOT_SHA="$(sha256_of "$WORK/app.zip")"
[ "$GOT_SHA" = "$WANT_SHA" ] || die "sha256 mismatch (got $GOT_SHA, expected $WANT_SHA); nothing installed"

STAGE="$(mktemp -d "$ROOT/.mobissh-install.XXXXXX")"
unzip -q "$WORK/app.zip" -d "$STAGE"
NEW="$STAGE/$APP_NAME"
[ -d "$NEW" ] || die "zip does not contain $APP_NAME"
GOT_ID="$(defaults read "$NEW/Contents/Info" CFBundleIdentifier)"
[ "$GOT_ID" = "$BUNDLE_ID" ] || die "unexpected bundle id '$GOT_ID'; nothing installed"

if pgrep -x mobissh >/dev/null 2>&1; then
  echo "MobiSSH is running and must quit before it is replaced."
  ANSWER=""
  if [ -r /dev/tty ]; then
    printf "Quit it now? [y/N] " >/dev/tty
    read -r ANSWER </dev/tty || ANSWER=""
  fi
  case "$ANSWER" in
    y|Y) osascript -e "tell application id \"$BUNDLE_ID\" to quit" || die "could not quit MobiSSH; quit it and re-run"
         sleep 2 ;;
    *) die "quit MobiSSH and re-run this command" ;;
  esac
fi

DEST="$ROOT/$APP_NAME"
rm -rf "$DEST"
mv "$NEW" "$DEST"
# Defensive: curl sets no quarantine flag, but clear it on the installed app only.
xattr -dr com.apple.quarantine "$DEST"

echo "Installed MobiSSH ${VERSION:-unknown} at $DEST"
