#!/usr/bin/env bash
# scripts/gh-ops.sh — Common GitHub issue operations
#
# Wraps gh issue comment/edit/close so Claude Code can approve a single
# `bash scripts/gh-ops.sh` call instead of per-command approval for
# compound label/comment operations.
#
# Subcommands:
#   comment ISSUE --body-file FILE        Add comment from file
#   comment ISSUE --body "TEXT"           Add comment from string
#   labels  ISSUE [--add L ...] [--rm L ...]  Edit labels
#   close   ISSUE [--comment "TEXT"]      Close with optional comment
#   close   ISSUE [--body-file FILE]      Close with comment from file
#   search  QUERY                         Search open issues, JSON output
#   version                               Print code hash + server meta
#   pr-create --head BRANCH --title T --body-file F [--base B] [--label L ...]  Create PR (--base for a stacked PR)
#   pr-merge  PR_NUM [--squash|--merge|--rebase]  Merge and delete branch
#   pr-close  PR_NUM [--comment "TEXT"]   Close PR with optional comment
#   integrate PR_NUM ISSUE_NUM [--merge|--squash|--rebase]  Merge PR, close issue, pull main
#   delegate  ISSUE_NUM [--label L ...]   Label bot, audit comment, prune stale refs
#   fetch-issues N1,N2,N3 [--out FILE]   Fetch issue bodies to file (default: $MOBISSH_TMPDIR/fetched-issues.md)
#   release TAG --title T [--notes-file F] [--target SHA] [--prerelease] [ASSET ...]  Create a GitHub release (+ tag) with optional assets
#   release-upload TAG FILE ...                  Attach assets to an existing release
#
# All progress goes to stderr, actionable output to stdout.

set -euo pipefail

# Load repo guard for safe worktree operations
source "$(dirname "$0")/lib/repo-guard.sh"

usage() {
  echo "Usage: scripts/gh-ops.sh <command> [args]" >&2
  echo "Commands: comment, labels, close, reopen, search, version, pr-create, pr-merge, pr-close, integrate, delegate, fetch-issues, release" >&2
  exit 1
}

[ $# -ge 1 ] || usage

CMD="$1"; shift

# Clean worktrees and local branch for a PR before merge
_cleanup_pr_worktree() {
  local pr_num="$1"
  local branch
  branch=$(gh pr view "$pr_num" --json headRefName --jq '.headRefName' 2>/dev/null || true)
  if [ -n "$branch" ]; then
    git worktree list --porcelain | awk -v b="$branch" '/^worktree /{p=$2} /^branch /{if($2=="refs/heads/"b) print p}' | while read -r wt; do
      # SAFETY: never rm -rf the main repo
      if is_main_repo "$wt"; then
        echo "BLOCKED: refusing to delete main repo at $wt" >&2
      else
        safe_rm_worktree "$wt" || true
      fi
    done
    git worktree prune 2>/dev/null || true
    if ! git branch -D "$branch" 2>/dev/null; then
      echo "Skipping local branch deletion — worktree holds it (cleanup deferred to release)" >&2
    fi
    # Full worktree cleanup deferred to release — prune handles the merged branch
  fi
}

case "$CMD" in
  comment)
    [ $# -ge 1 ] || { echo "Error: comment requires ISSUE number" >&2; exit 1; }
    ISSUE="$1"; shift
    BODY=""
    BODY_FILE=""
    while [[ $# -gt 0 ]]; do
      case $1 in
        --body) BODY="$2"; shift 2 ;;
        --body-file) BODY_FILE="$2"; shift 2 ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
      esac
    done
    if [ -n "$BODY_FILE" ]; then
      BODY=$(cat "$BODY_FILE")
    elif [ -z "$BODY" ] && [ ! -t 0 ]; then
      BODY=$(cat)
    fi
    [ -n "$BODY" ] || { echo "Error: provide --body, --body-file, or pipe stdin" >&2; exit 1; }
    echo "Commenting on #${ISSUE}" >&2
    gh issue comment "$ISSUE" --body "$BODY"
    ;;

  labels)
    [ $# -ge 1 ] || { echo "Error: labels requires ISSUE number" >&2; exit 1; }
    ISSUE="$1"; shift
    ADD_LABELS=()
    RM_LABELS=()
    while [[ $# -gt 0 ]]; do
      case $1 in
        --add) ADD_LABELS+=("$2"); shift 2 ;;
        --rm|--remove) RM_LABELS+=("$2"); shift 2 ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
      esac
    done
    ARGS=()
    for l in "${ADD_LABELS[@]+"${ADD_LABELS[@]}"}"; do
      ARGS+=(--add-label "$l")
    done
    for l in "${RM_LABELS[@]+"${RM_LABELS[@]}"}"; do
      ARGS+=(--remove-label "$l")
    done
    [ ${#ARGS[@]} -gt 0 ] || { echo "Error: provide --add or --rm labels" >&2; exit 1; }
    echo "Labels #${ISSUE}: +[${ADD_LABELS[*]+"${ADD_LABELS[*]}"}] -[${RM_LABELS[*]+"${RM_LABELS[*]}"}]" >&2
    gh issue edit "$ISSUE" "${ARGS[@]}" 2>/dev/null || true
    ;;

  close)
    [ $# -ge 1 ] || { echo "Error: close requires ISSUE number" >&2; exit 1; }
    ISSUE="$1"; shift
    BODY=""
    BODY_FILE=""
    while [[ $# -gt 0 ]]; do
      case $1 in
        --comment|--body) BODY="$2"; shift 2 ;;
        --body-file) BODY_FILE="$2"; shift 2 ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
      esac
    done
    if [ -n "$BODY_FILE" ]; then
      BODY=$(cat "$BODY_FILE")
    fi
    echo "Closing #${ISSUE}" >&2
    if [ -n "$BODY" ]; then
      gh issue close "$ISSUE" --comment "$BODY"
    else
      gh issue close "$ISSUE"
    fi
    ;;

  reopen)
    [ $# -ge 1 ] || { echo "Error: reopen requires ISSUE number" >&2; exit 1; }
    ISSUE="$1"; shift
    BODY=""
    BODY_FILE=""
    while [[ $# -gt 0 ]]; do
      case $1 in
        --comment|--body) BODY="$2"; shift 2 ;;
        --body-file) BODY_FILE="$2"; shift 2 ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
      esac
    done
    if [ -n "$BODY_FILE" ]; then
      BODY=$(cat "$BODY_FILE")
    fi
    echo "Reopening #${ISSUE}" >&2
    if [ -n "$BODY" ]; then
      gh issue reopen "$ISSUE" --comment "$BODY"
    else
      gh issue reopen "$ISSUE"
    fi
    ;;

  search)
    [ $# -ge 1 ] || { echo "Error: search requires QUERY" >&2; exit 1; }
    gh issue list --search "$1" --state open --json number,title --limit "${2:-5}"
    ;;

  comments)
    # Print an issue's comments (author, timestamp, body) — fetch-issues only
    # returns the body, so design comments need this. Read-only.
    [ $# -ge 1 ] || { echo "Error: comments requires ISSUE_NUM" >&2; exit 1; }
    gh issue view "$1" --json comments \
      --jq '.comments[] | "### \(.author.login) @ \(.createdAt)\n\n\(.body)\n"'
    ;;

  version)
    CODE_HASH=$(git rev-parse --short HEAD 2>/dev/null || echo "unknown")
    PORT="${MOBISSH_PORT:-8081}"
    SERVER_META=$(curl -sf --max-time 3 "http://localhost:${PORT}/" 2>/dev/null \
      | grep -oP 'app-version"\s*content="\K[^"]+' || echo "server not running")
    echo "Code: ${CODE_HASH} | Server: ${SERVER_META}"
    ;;

  pr-create)
    HEAD=""
    BASE=""
    TITLE=""
    BODY=""
    BODY_FILE=""
    PR_LABELS=()
    while [[ $# -gt 0 ]]; do
      case $1 in
        --head) HEAD="$2"; shift 2 ;;
        --base) BASE="$2"; shift 2 ;;
        --title) TITLE="$2"; shift 2 ;;
        --body) BODY="$2"; shift 2 ;;
        --body-file) BODY_FILE="$2"; shift 2 ;;
        --label) PR_LABELS+=("$2"); shift 2 ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
      esac
    done
    [ -n "$HEAD" ] || { echo "Error: --head required" >&2; exit 1; }
    [ -n "$TITLE" ] || { echo "Error: --title required" >&2; exit 1; }
    if [ -n "$BODY_FILE" ]; then
      BODY=$(cat "$BODY_FILE")
    elif [ -z "$BODY" ]; then
      BODY="Bot PR for ${HEAD}"
    fi
    ARGS=(--head "$HEAD" --title "$TITLE" --body "$BODY")
    if [ -n "$BASE" ]; then ARGS+=(--base "$BASE"); fi
    for l in "${PR_LABELS[@]+"${PR_LABELS[@]}"}"; do
      ARGS+=(--label "$l")
    done
    echo "Creating PR: ${TITLE}" >&2
    gh pr create "${ARGS[@]}"
    ;;

  pr-merge)
    [ $# -ge 1 ] || { echo "Error: pr-merge requires PR number" >&2; exit 1; }
    PR_NUM="$1"; shift
    STRATEGY="--squash"
    while [[ $# -gt 0 ]]; do
      case $1 in
        --squash|--merge|--rebase) STRATEGY="$1"; shift ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
      esac
    done
    echo "Merging PR #${PR_NUM} (${STRATEGY#--})" >&2
    _cleanup_pr_worktree "$PR_NUM"
    gh pr merge "$PR_NUM" "$STRATEGY" --delete-branch
    ;;

  pr-edit)
    # Update a PR's body (and/or title): pr-edit PR_NUM --body-file FILE [--title T]
    [ $# -ge 1 ] || { echo "Error: pr-edit requires PR number" >&2; exit 1; }
    PR_NUM="$1"; shift
    BODY_FILE=""
    TITLE=""
    while [[ $# -gt 0 ]]; do
      case $1 in
        --body-file) BODY_FILE="$2"; shift 2 ;;
        --title) TITLE="$2"; shift 2 ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
      esac
    done
    ARGS=()
    [ -n "$BODY_FILE" ] && ARGS+=(--body-file "$BODY_FILE")
    [ -n "$TITLE" ] && ARGS+=(--title "$TITLE")
    [ ${#ARGS[@]} -ge 1 ] || { echo "Error: pr-edit needs --body-file and/or --title" >&2; exit 1; }
    echo "Editing PR #${PR_NUM}" >&2
    gh pr edit "$PR_NUM" "${ARGS[@]}"
    ;;

  pr-close)
    [ $# -ge 1 ] || { echo "Error: pr-close requires PR number" >&2; exit 1; }
    PR_NUM="$1"; shift
    BODY=""
    while [[ $# -gt 0 ]]; do
      case $1 in
        --comment|--body) BODY="$2"; shift 2 ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
      esac
    done
    echo "Closing PR #${PR_NUM}" >&2
    if [ -n "$BODY" ]; then
      gh pr close "$PR_NUM" --comment "$BODY"
    else
      gh pr close "$PR_NUM"
    fi
    ;;

  integrate)
    # Full post-gate workflow: merge PR, close issue, pull main, prune refs
    [ $# -ge 2 ] || { echo "Error: integrate requires PR_NUM ISSUE_NUM" >&2; exit 1; }
    PR_NUM="$1"; shift
    ISSUE_NUM="$1"; shift
    STRATEGY="--merge"
    INTEGRATION_VERIFIED=0
    while [[ $# -gt 0 ]]; do
      case $1 in
        --squash|--merge|--rebase) STRATEGY="$1"; shift ;;
        --integration-verified) INTEGRATION_VERIFIED=1; shift ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
      esac
    done

    # Step 0a (#589): integration-sensitive changes (session state machine /
    # connect / reconnect / SFTP / IPC) MUST be gated by the on-emulator
    # integration suite — the fast gate EXCLUDES it, so these ship green-but-
    # broken (the #539/#546/#547 class). Refuse the merge unless the suite was
    # actually run (--integration-verified). UI-only/docs/test PRs pass through.
    if [ "$INTEGRATION_VERIFIED" -ne 1 ]; then
      if gh pr view "$PR_NUM" --json files --jq '.files[].path' 2>/dev/null \
           | "$(dirname "$0")/integration-required.sh" --stdin; then
        echo "BLOCKED (#589): PR #${PR_NUM} changes integration-sensitive code" >&2
        echo "  (session/connect/reconnect/SFTP/IPC). The fast gate does NOT cover it." >&2
        echo "  Run the on-emulator suite, then re-integrate with the verified flag:" >&2
        echo "    scripts/native-fast-gate.sh, then scripts/integration-chunked.sh (AGENTS.md device tier)" >&2
        echo "    scripts/gh-ops.sh integrate ${PR_NUM} ${ISSUE_NUM} --integration-verified" >&2
        exit 1
      fi
    fi

    # Step 0: Ensure PR branch is up-to-date with main before merging.
    # Uses a temporary local branch to avoid conflicting with worktrees
    # that may still hold the PR branch (#235).
    echo "==> Checking PR #${PR_NUM} is up-to-date with main" >&2
    PR_BRANCH=$(gh pr view "$PR_NUM" --json headRefName --jq '.headRefName' 2>/dev/null || true)
    if [ -n "$PR_BRANCH" ]; then
      git fetch origin main "$PR_BRANCH" 2>/dev/null || true
      BEHIND=$(git rev-list --count "origin/${PR_BRANCH}..origin/main" 2>/dev/null || echo "0")
      if [ "$BEHIND" -gt 0 ]; then
        echo "==> Branch is ${BEHIND} commit(s) behind main — merging main into PR branch" >&2
        # Use a temp branch to avoid conflicts with worktrees holding PR_BRANCH
        TEMP_BRANCH="_integrate-merge-${PR_NUM}"
        git branch -D "$TEMP_BRANCH" 2>/dev/null || true
        git checkout -b "$TEMP_BRANCH" "origin/${PR_BRANCH}"
        if ! git merge origin/main --no-edit 2>/dev/null; then
          echo "Error: merge of main into ${PR_BRANCH} failed — resolve conflicts first" >&2
          git checkout main 2>/dev/null || true
          git branch -D "$TEMP_BRANCH" 2>/dev/null || true
          exit 1
        fi
        git push origin "${TEMP_BRANCH}:${PR_BRANCH}" 2>/dev/null
        git checkout main 2>/dev/null || true
        git branch -D "$TEMP_BRANCH" 2>/dev/null || true
      else
        echo "==> Branch is up-to-date with main" >&2
      fi
    fi

    # Step 1: Merge PR — worktree cleanup deferred to release (#235).
    # After the merge-main-into-PR push above, GitHub asynchronously recomputes
    # mergeability (mergeStateStatus → UNKNOWN); a merge attempt in that window
    # fails "Pull Request is not mergeable" — the transient that needed a manual
    # retry on nearly every behind-main integrate (#598). Poll mergeStateStatus
    # and retry with backoff so the transient resolves itself.
    echo "==> Merging PR #${PR_NUM} (${STRATEGY#--})" >&2
    MERGE_OK=0
    MERGE_ERR=""
    for attempt in 1 2 3 4 5 6 7 8; do
      MERGE_STATE=$(gh pr view "$PR_NUM" --json mergeStateStatus \
        --jq '.mergeStateStatus' 2>/dev/null || echo "UNKNOWN")
      if [ "$MERGE_STATE" = "UNKNOWN" ]; then
        echo "   mergeability still computing (attempt ${attempt}/8) — wait 3s" >&2
        sleep 3
        continue
      fi
      if MERGE_ERR=$(gh pr merge "$PR_NUM" "$STRATEGY" --delete-branch 2>&1); then
        MERGE_OK=1
        break
      fi
      case "$MERGE_ERR" in
        *"used by worktree"*)
          echo "Skipping local branch deletion — worktree holds it (cleanup deferred to release)" >&2
          MERGE_OK=1
          break
          ;;
        *"not mergeable"*|*"not in a mergeable state"*|*"Base branch was modified"*)
          echo "   transient not-mergeable (attempt ${attempt}/8) — wait 3s + retry" >&2
          sleep 3
          ;;
        *)
          echo "$MERGE_ERR" >&2
          exit 1
          ;;
      esac
    done
    if [ "$MERGE_OK" -ne 1 ]; then
      echo "Error: PR #${PR_NUM} did not become mergeable after retries — last: ${MERGE_ERR}" >&2
      exit 1
    fi

    # Step 2: Close issue — only when the PR body closes it (Closes/Fixes/
    # Resolves #N). A "Refs #N" PR used to close umbrellas still in progress
    # (#1135, #1259, #1277); see scripts/lib/pr-closes.sh.
    source "$(dirname "$0")/lib/pr-closes.sh"
    PR_BODY=$(gh pr view "$PR_NUM" --json body --jq '.body' 2>/dev/null || true)
    if pr_closes_issue "$PR_BODY" "$ISSUE_NUM"; then
      echo "==> Closing issue #${ISSUE_NUM}" >&2
      gh issue close "$ISSUE_NUM" --comment "Fixed in PR #${PR_NUM}" 2>/dev/null || true
    else
      echo "==> Leaving issue #${ISSUE_NUM} open (PR #${PR_NUM} does not say Closes/Fixes #${ISSUE_NUM})" >&2
    fi

    # Step 3: Remove bot label
    gh issue edit "$ISSUE_NUM" --remove-label bot 2>/dev/null || true

    # Step 4: Pull main and prune (guard CWD first)
    guard_cwd
    ensure_repo_root
    echo "==> Pulling main" >&2
    git checkout main 2>/dev/null || true
    if ! git pull --ff-only 2>/dev/null; then echo "warning: ff-only pull failed, local main may be stale" >&2; fi
    git remote prune origin 2>/dev/null || true

    # Step 5: the merged branch's worktree stays (#235) but its native/build +
    # .dart_tool (up to ~9G) are now regenerable garbage — reclaim them here
    # instead of at release, when the disk is already full (2026-09-13).
    "$(dirname "$0")/disk-reclaim.sh" --quiet || echo "warning: disk-reclaim failed (non-fatal)" >&2

    echo "+ Integrated: PR #${PR_NUM} -> issue #${ISSUE_NUM} closed" >&2
    ;;

  delegate)
    # Pre-develop setup: label bot, add audit comment, prune stale refs
    [ $# -ge 1 ] || { echo "Error: delegate requires ISSUE_NUM" >&2; exit 1; }
    ISSUE_NUM="$1"; shift
    EXTRA_LABELS=()
    while [[ $# -gt 0 ]]; do
      case $1 in
        --label) EXTRA_LABELS+=("$2"); shift 2 ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
      esac
    done

    # Apply bot label (swap from divergence if present)
    echo "==> Labeling issue #${ISSUE_NUM}" >&2
    LABEL_ARGS=(--add-label bot --remove-label divergence)
    for l in "${EXTRA_LABELS[@]+"${EXTRA_LABELS[@]}"}"; do
      LABEL_ARGS+=(--add-label "$l")
    done
    gh issue edit "$ISSUE_NUM" "${LABEL_ARGS[@]}" 2>/dev/null || true

    # Audit trail comment
    echo "==> Adding audit comment" >&2
    gh issue comment "$ISSUE_NUM" --body "Delegated to local develop agent. Branch: bot/issue-${ISSUE_NUM}"

    # Clean stale refs
    git remote prune origin 2>/dev/null || true

    echo "+ Delegated: issue #${ISSUE_NUM} (bot label applied)" >&2
    ;;

  fetch-issues)
    # Fetch issue titles and bodies to a single readable file
    [ $# -ge 1 ] || { echo "Error: fetch-issues requires comma-separated issue numbers" >&2; exit 1; }
    ISSUE_NUMS="$1"; shift
    MOBISSH_TMPDIR="${MOBISSH_TMPDIR:-/tmp/mobissh}"
    mkdir -p "$MOBISSH_TMPDIR"
    OUT="${MOBISSH_TMPDIR}/fetched-issues.md"
    while [[ $# -gt 0 ]]; do
      case $1 in
        --out) OUT="$2"; shift 2 ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
      esac
    done
    : > "$OUT"
    IFS=',' read -ra NUMS <<< "$ISSUE_NUMS"
    for n in "${NUMS[@]}"; do
      n="${n// /}"
      echo "Fetching #${n}" >&2
      echo "## Issue #${n}" >> "$OUT"
      gh issue view "$n" --json title,body,labels --jq '"**\(.title)**\n\nLabels: \([.labels[].name] | join(", "))\n\n\(.body // "(no body)")"' >> "$OUT"
      echo -e "\n---\n" >> "$OUT"
    done
    echo "Wrote ${#NUMS[@]} issues to ${OUT}" >&2
    ;;

  release)
    # Create a GitHub release (and its tag) with optional asset uploads.
    [ $# -ge 1 ] || { echo "Error: release requires TAG" >&2; exit 1; }
    TAG="$1"; shift
    TITLE=""
    NOTES_FILE=""
    TARGET=""
    PRERELEASE=false
    ASSETS=()
    while [[ $# -gt 0 ]]; do
      case $1 in
        --title) TITLE="$2"; shift 2 ;;
        --notes-file) NOTES_FILE="$2"; shift 2 ;;
        --target) TARGET="$2"; shift 2 ;;
        # rc tags are GitHub prereleases (docs/VERSIONING.md step 2)
        --prerelease) PRERELEASE=true; shift ;;
        *) ASSETS+=("$1"); shift ;;
      esac
    done
    [ -n "$TITLE" ] || TITLE="$TAG"
    REL_ARGS=("$TAG" --title "$TITLE")
    if [ -n "$NOTES_FILE" ]; then
      [ -f "$NOTES_FILE" ] || { echo "Error: notes file not found: $NOTES_FILE" >&2; exit 1; }
      REL_ARGS+=(--notes-file "$NOTES_FILE")
    else
      REL_ARGS+=(--generate-notes)
    fi
    # GitHub rejects an abbreviated sha as target_commitish (HTTP 422): expand it.
    if [ -n "$TARGET" ]; then
      FULL_TARGET="$(git rev-parse --verify --quiet "${TARGET}^{commit}")" || FULL_TARGET="$TARGET"
      REL_ARGS+=(--target "$FULL_TARGET")
    fi
    $PRERELEASE && REL_ARGS+=(--prerelease)
    echo "Creating release ${TAG} (${TITLE})$($PRERELEASE && echo ' as prerelease')" >&2
    gh release create "${REL_ARGS[@]}" "${ASSETS[@]+"${ASSETS[@]}"}"
    ;;

  release-upload)
    # Attach assets to an existing release (e.g. the macOS zip built after the tag).
    [ $# -ge 2 ] || { echo "Error: release-upload requires TAG FILE..." >&2; exit 1; }
    TAG="$1"; shift
    echo "Uploading $# asset(s) to release ${TAG}" >&2
    gh release upload "$TAG" "$@"
    ;;

  *)
    echo "Unknown command: $CMD" >&2
    usage
    ;;
esac
