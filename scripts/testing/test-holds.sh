#!/usr/bin/env bash
# Unit tests for scripts/deployment/holds.sh
# Uses throwaway git repos; no docker.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
HOLDS="$REPO_ROOT/scripts/deployment/holds.sh"

TMPROOT=$(mktemp -d -t holds-tests.XXXXXX)
trap 'rm -rf "$TMPROOT"' EXIT
unset GITHUB_OUTPUT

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

R=""
new_repo() {
  R=$(mktemp -d "$TMPROOT/repo.XXXXXX")
  git -C "$R" init -q
  git -C "$R" config user.email t@example.com
  git -C "$R" config user.name t
  git -C "$R" config commit.gpgsign false
}
put() { mkdir -p "$R/$(dirname "$1")"; printf '%s\n' "$2" > "$R/$1"; }
commit() { git -C "$R" add -A; git -C "$R" commit -qm "$1"; git -C "$R" rev-parse HEAD; }
h() { local c=$1; shift; "$HOLDS" "$c" --live "$R" "$@" 2>/dev/null; }
reset_to() { git -C "$R" reset -q --hard "$1"; }
names() { jq -r 'map(.stack) | join(",")'; }
state() { jq -c . "$R/.git/compose-holds.json" 2>/dev/null || echo none; }
# V1 good a, V2 bad a, V3 = V2 + unrelated change to b; a held at V1.
scenario() {
  new_repo
  put a/compose.yaml a1; put b/compose.yaml b1; V1=$(commit v1)
  put a/compose.yaml a2; put a/compose.override.yaml extra; V2=$(commit v2)
  put b/compose.yaml b2; V3=$(commit v3)
  h record --stack a --good "$V1" --bad "$V2"
}

echo "== holds =="

new_repo; put a/compose.yaml a1; V1=$(commit v1)
check "no state file: nothing held" "[]" "$(h apply --target "$V1")"
check "no state file: settle is a no-op" "none" "$(h settle --held '[]' --failed '[]'; state)"
check "no state file: last-good is the previous SHA" "$V1" "$(h last-good --stack a --previous "$V1")"

scenario; reset_to "$V3"
check "unrelated merge keeps the hold" "a" "$(h apply --target "$V3" | names)"
check "held stack has the good file" "a1" "$(cat "$R/a/compose.yaml")"
check "file added by the bad version is gone" "no" "$([[ -e "$R/a/compose.override.yaml" ]] && echo yes || echo no)"
check "unrelated stack is at the target" "b2" "$(cat "$R/b/compose.yaml")"
check "HEAD is still the target" "$V3" "$(git -C "$R" rev-parse HEAD)"
check "list reports the active hold" "a" "$(h list | names)"
h settle --held "$(h list)" --failed '[]'
check "settle keeps a stack that is still held" "$V1" "$(state | jq -r .a.good)"

put a/compose.yaml a3; rm -f "$R/a/compose.override.yaml"; V4=$(commit v4)
check "a change to the stack releases it" "[]" "$(h apply --target "$V4")"
check "released stack has the new file" "a3" "$(cat "$R/a/compose.yaml")"
check "failed release rolls back to the last good version" "$V1" "$(h last-good --stack a --previous "$V3")"
h record --stack a --good "$V1" --bad "$V4"
check "second failure is held against the new version" "a" "$(h apply --target "$V4" | names)"
check "and restores the original good file" "a1" "$(cat "$R/a/compose.yaml")"

scenario; reset_to "$V3"
put a/compose.yaml a3; V4=$(commit v4)
h apply --target "$V4" >/dev/null
h settle --held '[]' --failed '["a"]'
check "settle keeps a stack that failed" "$V1" "$(state | jq -r .a.good)"
h settle --held '' --failed '[]'
check "settle ignores empty input" "$V1" "$(state | jq -r .a.good)"
h settle --held '[]' --failed '[1]'
check "settle ignores malformed input" "$V1" "$(state | jq -r .a.good)"
check "last-good ignores a hold the previous SHA moved past" "$V4" "$(h last-good --stack a --previous "$V4")"
h settle --held '[]' --failed '[]'
check "settle drops a recovered stack" "{}" "$(state)"

scenario; reset_to "$V3"
check "force releases every hold" "[]" "$(h apply --target "$V3" --force true)"
check "forced stack has the target file" "a2" "$(cat "$R/a/compose.yaml")"
check "failed forced retry goes back on hold" "a" "$(h apply --target "$V3" | names)"

scenario; reset_to "$V3"
git -C "$R" rm -rq a; V4=$(commit rm-a)
check "removed stack is not resurrected" "[]" "$(h apply --target "$V4")"
check "removed stack stays gone" "no" "$([[ -e "$R/a" ]] && echo yes || echo no)"

scenario; reset_to "$V3"
put a/.disabled ''; V4=$(commit disable-a)
check "disabling a stack releases it" "[]" "$(h apply --target "$V4")"

scenario; reset_to "$V3"
echo '{broken' > "$R/.git/compose-holds.json"
rc=0; out=$(h apply --target "$V3") || rc=$?
check "corrupt state holds nothing" "[] rc=0" "$out rc=$rc"
h record --stack a --good "$V1" --bad "$V2"
check "corrupt state is replaced by the next record" "a" "$(h apply --target "$V3" | names)"

scenario; reset_to "$V3"
gone=$(printf '0%.0s' {1..40})
h record --stack a --good "$gone" --bad "$V2"
rc=0; out=$(h apply --target "$V3") || rc=$?
check "unknown good commit deploys the target" "[] rc=0 a2" "$out rc=$rc $(cat "$R/a/compose.yaml")"
check "unknown good commit: last-good is the previous SHA" "$V3" "$(h last-good --stack a --previous "$V3")"

scenario; reset_to "$V3"
rc=0; h restore --stack a --good "$gone" || rc=$?
check "restore from an unknown commit fails and deletes nothing" "rc=1 a2" "rc=$rc $(cat "$R/a/compose.yaml")"
rc=0; h restore --stack ../b --good "$V1" || rc=$?
check "invalid stack name is rejected" "1" "$rc"
h record --stack b --good "$V1" --bad "$V2"
check "identical content is not held" "null" "$(state | jq -c .b)"

scenario; reset_to "$V3"
GITHUB_OUTPUT="$TMPROOT/out" h apply --target "$V3" >/dev/null
check "apply writes held_stacks for the workflow" "a" "$(sed -n 's/^held_stacks=//p' "$TMPROOT/out" | names)"
check "state file does not appear in git status" "0" "$(git -C "$R" status --porcelain | grep -c compose-holds || true)"

echo ""
echo "Passed: $PASS, Failed: $FAIL"
if (( FAIL > 0 )); then
  printf '  - %s\n' "${FAILURES[@]}"
  exit 1
fi
