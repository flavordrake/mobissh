#!/usr/bin/env bash
# scripts/text-editor-1301-setup.sh — seed /home/testuser/edit_1301/ on
# test-sshd for the text_editor_1301 emulator test (#1301: the generic text
# viewer can now edit and save).
#
#   data.json   '{"name": "café ✓ 日本語 🎉", "n": [1, 2, 3]}\n'  (LF, multibyte)
#   server.conf "# server 1301\r\nlisten 8080;\r\nname café;\r\n"   (CRLF)
#
# The test recomputes both strings in Dart and compares every server byte
# against content it knows independently. Honours SSHD_HOST (the runner pins
# it). Runs as the test's declared Setup (scripts/lib/integration-fixtures.sh).
set -euo pipefail

MOBISSH_TMPDIR="${MOBISSH_TMPDIR:-/tmp/mobissh}"
WORK="${MOBISSH_TMPDIR}/text-editor-1301"
rm -rf "$WORK"
mkdir -p "$WORK/stage"
LOGFILE="${WORK}/setup.log"
exec > >(tee -a "$LOGFILE") 2>&1

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
KEY="${WORK}/testuser_key"
cp "${REPO_ROOT}/docker/test-sshd/testuser_id_ed25519" "$KEY"
chmod 600 "$KEY"
HOST="${SSHD_HOST:-test-sshd}"

printf '{"name": "caf\xc3\xa9 \xe2\x9c\x93 \xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e \xf0\x9f\x8e\x89", "n": [1, 2, 3]}\n' >"$WORK/stage/data.json"
printf '# server 1301\r\nlisten 8080;\r\nname caf\xc3\xa9;\r\n' >"$WORK/stage/server.conf"

echo "> local checksums"
(cd "$WORK/stage" && sha256sum ./*)

echo "> seeding /home/testuser/edit_1301 on ${HOST}"
tar -C "$WORK/stage" -cf - . | ssh -i "$KEY" -o StrictHostKeyChecking=no \
  -o UserKnownHostsFile=/dev/null "testuser@${HOST}" '
rm -rf /home/testuser/edit_1301
mkdir -p /home/testuser/edit_1301
tar -C /home/testuser/edit_1301 -xf -
cd /home/testuser/edit_1301
echo "remote checksums:"
sha256sum ./*
'
echo "+ edit_1301 seeded on ${HOST}"
