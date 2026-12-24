#!/usr/bin/env bash
# Unit tests for scripts/deployment/post-pr-comments.sh
# `gh` is a stub that serves fixtures and records writes; no network.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SUT="$REPO_ROOT/scripts/deployment/post-pr-comments.sh"

TMPROOT=$(mktemp -d -t post-pr-comments-tests.XXXXXX)
trap 'rm -rf "$TMPROOT"' EXIT
mkdir -p "$TMPROOT/bin"
export FIX="$TMPROOT/fix"

# Fixture file name = API path with / and ? replaced by _. A missing fixture is
# an API error. Writes are logged as "<method> <path>", the last body is kept.
cat > "$TMPROOT/bin/gh" <<'STUB'
#!/usr/bin/env bash
shift
method=GET path="" jq_expr=. body=""
while [[ $# -gt 0 ]]; do
  case $1 in
    -X) method=$2; shift 2 ;;
    -f) body=${2#body=}; shift 2 ;;
    --jq) jq_expr=$2; shift 2 ;;
    --paginate) shift ;;
    *) path=$1; shift ;;
  esac
done
if [[ $method != GET ]]; then
  [[ -e "$FIX/fail-write" ]] && grep -qFf "$FIX/fail-write" <<<"$path" && exit 1
  echo "$method $path" >> "$FIX/writes"
  printf '%s' "$body" > "$FIX/body"
  exit 0
fi
file="$FIX/$(tr '/?' '__' <<<"$path")"
[[ -f "$file" ]] || exit 1
jq -r "$jq_expr" "$file"
STUB
chmod +x "$TMPROOT/bin/gh"

PASS=0
FAIL=0
FAILURES=()
check() { # <name> <expected> <actual>
  if [[ "$2" == "$3" ]]; then
    PASS=$((PASS + 1)); echo "  ✅ $1"
  else
    FAIL=$((FAIL + 1)); FAILURES+=("$1: expected '$2', got '$3'")
    echo "  ❌ $1: expected '$2', got '$3'"
  fi
}

fresh() { rm -rf "$FIX"; mkdir -p "$FIX"; : > "$FIX/writes"; }
compare() { # <prev> <target> <sha>...
  local f="$FIX/repos_o_r_compare_$1...$2_per_page=100"
  shift 2
  jq -n '{commits: [$ARGS.positional[] | {sha: .}]}' --args "$@" > "$f"
}
pulls() { printf '%s' "$2" > "$FIX/repos_o_r_commits_$1_pulls"; }        # <sha> <json>
comments() { printf '%s' "$2" > "$FIX/repos_o_r_issues_$1_comments_per_page=100"; }
merged() { pulls "$1" "[{\"number\": $2, \"merged_at\": \"x\"}]"; comments "$2" '[]'; }
run() { # <previous> <target>
  RC=0
  PATH="$TMPROOT/bin:$PATH" GH_REPO=o/r REPO_NAME=r PREVIOUS_SHA="$1" TARGET_REF="$2" \
    REPOSITORY=o/r RUN_ID=1 RUN_NUMBER=7 OVERALL=success TITLE_SUFFIX=Deployed "$SUT" >/dev/null 2>&1 || RC=$?
}
writes() { sed 's|repos/o/r/issues/||' "$FIX/writes" | paste -sd'|' -; }

echo "== post-pr-comments =="

fresh; compare p t a t; merged a 1629; merged t 1630; run p t
check "two PRs in one deploy both get a comment" "POST 1629/comments|POST 1630/comments rc=0" "$(writes) rc=$RC"
check "comment names the PRs deployed together" "1" "$(grep -cF '**Deployed together:** #1629, #1630' "$FIX/body")"

fresh; compare p t t; merged t 5; run p t
check "single PR" "POST 5/comments rc=0" "$(writes) rc=$RC"
check "single PR has no deployed-together line" "0" "$(grep -c 'Deployed together' "$FIX/body" || true)"

fresh; compare p t a b t; merged a 5; merged b 5; merged t 6; run p t
check "several commits of one PR get one comment" "POST 5/comments|POST 6/comments" "$(writes)"

fresh; compare p t a t; pulls a '[]'; merged t 6; run p t
check "direct push in the range is skipped" "POST 6/comments rc=0" "$(writes) rc=$RC"

fresh; compare p t t; pulls t '[{"number": 9, "merged_at": null}]'; run p t
check "unmerged PR is not commented on" " rc=0" "$(writes) rc=$RC"

fresh; compare p t a t; merged a 5; merged t 6
comments 5 '[{"id": 1, "body": "hi"}, {"id": 44, "body": "<!-- compose-deploy-result:r --> old"}]'; run p t
check "existing comment is updated" "PATCH comments/44|POST 6/comments" "$(writes)"

fresh; merged t 6; run t t
check "same commit redeployed uses the target" "POST 6/comments rc=0" "$(writes) rc=$RC"
fresh; merged t 6; run "" t
check "no previous SHA uses the target" "POST 6/comments rc=0" "$(writes) rc=$RC"
fresh; merged t 6; run gone t
check "failed compare falls back to the target" "POST 6/comments rc=0" "$(writes) rc=$RC"

fresh; compare p t a t; merged t 6; run p t
check "one failed PR lookup doesn't stop the rest" "POST 6/comments rc=0" "$(writes) rc=$RC"

fresh; compare p t a t; merged a 5; merged t 6; echo 'issues/5/comments' > "$FIX/fail-write"; run p t
check "one failed post doesn't stop the rest, but fails the run" "POST 6/comments rc=1" "$(writes) rc=$RC"

fresh; many=(); for i in {1..60}; do many+=("c$i"); merged "c$i" "$((100 + i))"; done
compare p t "${many[@]}"; run p t
check "a long range is capped to the newest commits" "50 POST 111/comments" \
  "$(wc -l < "$FIX/writes" | tr -d ' ') $(writes | cut -d'|' -f1)"

echo ""
echo "Passed: $PASS, Failed: $FAIL"
if (( FAIL > 0 )); then
  printf '  - %s\n' "${FAILURES[@]}"
  exit 1
fi
