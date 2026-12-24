# Remote build routing — October 2, 2026

Operator-authorized fleet change: avoid concurrent local Flutter compilation on
fd-dev. The project wrapper dispatches APK builds, analyze, unit/widget tests and
pure Dart analyze/tests through `/home/dev/build-runner/fleet-flutter.sh`.
Existing local setup is preserved for other commands. Device run/drive and
integration suites keep their explicit leased-device path; no emulator migration.
GitHub-hosted CI and already-remote jobs do not recursively dispatch.

Acceptance: unique submission snapshots; shared SSH/Actions admission; no local
fallback; arguments preserved; no signing keys in uploads; failed builds cannot
reuse stale artifacts. MobiSSH release APKs are signed and certificate-verified
locally before returning to existing publishing scripts. Other existing release
signing remains untouched. Tests in homelab `scripts/build-runner/test_*.py` cover
these boundaries; each project still owns application test/release acceptance.

Homelab retains per-wrapper backups under
`/home/dev/build-runner/backup-20261002/wrappers`. Changes remain uncommitted for
project-owner integration. New worktrees from unmodified commits must adopt this
wrapper change before starting heavy work; direct Flutter calls bypass routing.
