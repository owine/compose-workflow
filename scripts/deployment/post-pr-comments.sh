#!/usr/bin/env bash
# Script Name: post-pr-comments.sh
# Purpose: Post (or update) the deploy result on every PR a deploy contained.
#
# A deploy targets the tip of the branch, so when PRs merge seconds apart one
# run deploys several of them and the runs queued behind it find nothing to do.
# Looking up only the target commit's PR would leave the others without a
# result. This covers every commit after PREVIOUS_SHA up to TARGET_REF.
#
# Usage: post-pr-comments.sh   (needs GH_TOKEN; all input from the environment)
#   GH_REPO       owner/repo
#   TARGET_REF    deployed commit
#   PREVIOUS_SHA  commit deployed before it; when empty, unknown to GitHub or
#                 equal to TARGET_REF, only TARGET_REF is looked up
#   REPO_NAME     used in the marker that identifies an existing comment
#   everything build-pr-comment.sh reads
#
# A failed lookup is a warning. A comment that can't be posted doesn't stop the
# others, but the script then exits 1.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

require_var GH_REPO || exit 1
require_var TARGET_REF || exit 1
require_var REPO_NAME || exit 1
PREVIOUS_SHA="${PREVIOUS_SHA:-}"

# Bounds the API calls when a host catches up after a long gap. The newest
# commits are the ones kept.
MAX_COMMITS=50

commits=""
if [[ -n "$PREVIOUS_SHA" && "$PREVIOUS_SHA" != "$TARGET_REF" ]]; then
  if ! commits=$(gh api --paginate "repos/$GH_REPO/compare/$PREVIOUS_SHA...$TARGET_REF?per_page=100" \
      --jq '.commits[].sha'); then
    echo "::warning::Could not list commits since ${PREVIOUS_SHA:0:7}; commenting on the target commit's PR only"
    commits=""
  fi
fi
[[ -n "$commits" ]] || commits="$TARGET_REF"

total=$(wc -l <<<"$commits" | tr -d ' ')
if (( total > MAX_COMMITS )); then
  echo "::warning::$total commits deployed; commenting only on PRs of the newest $MAX_COMMITS"
  commits=$(tail -n "$MAX_COMMITS" <<<"$commits")
fi

prs=""
while IFS= read -r sha; do
  if ! pr=$(gh api "repos/$GH_REPO/commits/$sha/pulls" \
      --jq '[.[] | select(.merged_at != null)] | .[0].number // empty'); then
    echo "::warning::Failed to look up the PR for ${sha:0:7}; skipping it"
    continue
  fi
  [[ -n "$pr" ]] || continue
  grep -qx "$pr" <<<"$prs" || prs+="${prs:+$'\n'}$pr"
done <<<"$commits"

if [[ -z "$prs" ]]; then
  echo "ℹ️ No merged PR in this deploy; skipping comments"
  exit 0
fi

DEPLOYED_PRS=""
if [[ "$prs" == *$'\n'* ]]; then
  DEPLOYED_PRS="#${prs//$'\n'/, #}"
fi
export DEPLOYED_PRS
body=$("$SCRIPT_DIR/build-pr-comment.sh")
marker="<!-- compose-deploy-result:$REPO_NAME -->"

failed=0
while IFS= read -r pr; do
  if ! existing=$(gh api "repos/$GH_REPO/issues/$pr/comments?per_page=100" \
      --jq "[.[] | select(.body | startswith(\"$marker\"))] | .[0].id // empty"); then
    echo "::warning::Failed to list comments on PR #$pr; posting a new one"
    existing=""
  fi
  if [[ -n "$existing" ]]; then
    echo "🔄 Updating comment $existing on PR #$pr"
    args=(-X PATCH "repos/$GH_REPO/issues/comments/$existing")
  else
    echo "📝 Posting comment to PR #$pr"
    args=(-X POST "repos/$GH_REPO/issues/$pr/comments")
  fi
  if ! gh api "${args[@]}" -f body="$body" >/dev/null; then
    echo "::error::Failed to comment on PR #$pr"
    failed=1
  fi
done <<<"$prs"
exit "$failed"
