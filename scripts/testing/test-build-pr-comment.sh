#!/usr/bin/env bash
# Unit tests for scripts/deployment/build-pr-comment.sh
# The script reads env vars and prints markdown: pure input/output, no docker.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SUT="$REPO_ROOT/scripts/deployment/build-pr-comment.sh"

TMPROOT=$(mktemp -d -t build-pr-comment-tests.XXXXXX)
trap 'rm -rf "$TMPROOT"' EXIT
export GITHUB_OUTPUT="$TMPROOT/github_output"

PASS=0
FAIL=0
FAILURES=()

# Every env var the script reads; each run starts from none of them set.
VARS=(REPO_NAME TARGET_REF REPOSITORY RUN_ID RUN_NUMBER COMMIT_SUBJECT OVERALL
      TITLE_SUFFIX DESCRIPTION PIPELINE REMOVED_LINE DISABLED_LINE DEPLOYED_PRS)

# run <VAR=value>... -> stdout in $OUT, exit code in $RC. Unset vars stay unset,
# so a case that omits one exercises the script's `: "${VAR:=}"` defaults.
run() {
  OUT="" RC=0
  OUT=$(
    for v in "${VARS[@]}"; do unset "$v"; done
    for kv in "$@"; do export "${kv?}"; done
    "$SUT" 2>/dev/null
  ) || RC=$?
}

record() {
  local name="$1" ok="$2" detail="$3"
  if [[ "$ok" == "true" ]]; then
    PASS=$((PASS + 1))
    echo "  ✅ $name"
  else
    FAIL=$((FAIL + 1))
    FAILURES+=("$name: $detail")
    echo "  ❌ $name: $detail"
  fi
}

# The commit subject as rendered: the last inline-code span on the Commit line.
subject() {
  # shellcheck disable=SC2016  # literal backticks in the sed pattern
  grep '^\*\*Commit:\*\*' <<<"$OUT" | sed -E 's/.*\) `(.*)`$/\1/'
}

# expect_case <name> <expected> <expected_rc> <actual>
expect_case() {
  local name="$1" expected="$2" expected_rc="$3" actual="$4"
  if [[ "$actual" == "$expected" && "$RC" == "$expected_rc" ]]; then
    record "$name" true ""
  else
    record "$name" false "expected '$expected' rc=$expected_rc, got '$actual' rc=$RC"
  fi
}

# expect_has / expect_lacks <name> <fixed string>: asserts on the whole output.
expect_has() {
  if grep -qF -- "$2" <<<"$OUT" && [[ "$RC" == 0 ]]; then
    record "$1" true ""
  else
    record "$1" false "output (rc=$RC) lacks '$2'"
  fi
}
expect_lacks() {
  if ! grep -qF -- "$2" <<<"$OUT" && [[ "$RC" == 0 ]]; then
    record "$1" true ""
  else
    record "$1" false "output (rc=$RC) contains '$2'"
  fi
}

# expect_quoted <name> <expected>: backtick replacement. The property that
# matters everywhere is that no backtick survives to close the code span early.
# The exact replacement char is bash-version dependent: bash >= 4.3 applies
# quote removal to the `${x//pat/rep}` replacement, so the script's `\'` yields
# `'`, while macOS's bash 3.2 keeps `\'`. The runners use bash 5, so the exact
# match is asserted there and only the property on an older local bash.
SUT_BASH_MAJOR=$(bash -c 'echo "${BASH_VERSINFO[0]}"')
expect_quoted() {
  local name="$1" expected="$2" actual
  actual=$(subject)
  if [[ "$SUT_BASH_MAJOR" -ge 5 ]]; then
    expect_case "$name" "$expected" 0 "$actual"
  elif [[ "$actual" != *'`'* && "$RC" == 0 ]]; then
    record "$name (bash $SUT_BASH_MAJOR: no-backtick check only)" true ""
  else
    record "$name" false "backtick survived: '$actual' rc=$RC"
  fi
}

SHA="0123456789abcdef0123456789abcdef01234567"
A120=$(printf 'a%.0s' $(seq 1 120))

echo "== commit subject sanitizing =="

run COMMIT_SUBJECT="fix: plain subject"
expect_case "plain subject passes through" "fix: plain subject" 0 "$(subject)"

run COMMIT_SUBJECT=$'fix: first line\nsecond line\nthird'
expect_case "cut at first newline" "fix: first line" 0 "$(subject)"
expect_lacks "body after newline is dropped" "second line"

run COMMIT_SUBJECT=$'fix: first line\rinjected'
expect_case "cut at first CR" "fix: first line" 0 "$(subject)"
expect_lacks "text after CR is dropped" "injected"

run COMMIT_SUBJECT=$'fix: crlf\r\nbody'
expect_case "CRLF line ending is cut cleanly" "fix: crlf" 0 "$(subject)"

run COMMIT_SUBJECT=$'\nonly a body'
expect_case "leading newline leaves an empty subject" "" 0 "$(subject)"

run COMMIT_SUBJECT="$A120"
expect_case "exactly 120 chars is kept whole" "$A120" 0 "$(subject)"

run COMMIT_SUBJECT="${A120}b"
expect_case "121 chars is cut to 120" "$A120" 0 "$(subject)"

run COMMIT_SUBJECT="${A120}bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
expect_case "long subject is cut to 120" "$A120" 0 "$(subject)"

run COMMIT_SUBJECT=$'short line\n'"${A120}tail"
expect_case "newline cut happens before the length cut" "short line" 0 "$(subject)"

# shellcheck disable=SC2016  # literal backticks
run COMMIT_SUBJECT='fix `foo` and ``bar``'
expect_quoted "backticks become single quotes" "fix 'foo' and ''bar''"

run COMMIT_SUBJECT='`'
expect_quoted "lone backtick cannot close the code span" "'"

run COMMIT_SUBJECT="${A120:0:119}\`tail"
expect_quoted "backtick at the 120th char is replaced after the cut" "${A120:0:119}'"

echo
echo "== empty and unset env vars =="

run
expect_case "no env vars at all still exits 0" "" 0 "$(subject)"
expect_has "header with empty repo name" "<!-- compose-deploy-result: -->"
expect_has "unknown OVERALL renders the failure emoji" "deploy: ❌"
expect_lacks "no Pipeline line without PIPELINE" "Pipeline"
expect_lacks "no details block without PIPELINE" "<details>"

run REPO_NAME="" TARGET_REF="" COMMIT_SUBJECT="" OVERALL="" PIPELINE="" DESCRIPTION=""
expect_case "explicitly empty env vars exit 0" "" 0 "$(subject)"
expect_has "empty TARGET_REF gives an empty short sha" '**Commit:** [``](https://github.com//commit/)'

echo
echo "== rendering =="

run REPO_NAME="docker-piwine" REPOSITORY="owine/docker-piwine" TARGET_REF="$SHA" \
    RUN_ID="42" RUN_NUMBER="7" OVERALL="success" TITLE_SUFFIX="Deployment Successful" \
    PIPELINE="✅ lint → ✅ deploy" COMMIT_SUBJECT="chore: bump"
expect_has "marker comment carries the repo name" "<!-- compose-deploy-result:docker-piwine -->"
expect_has "success emoji and title suffix" "## 🚀 docker-piwine deploy: ✅ Deployment Successful"
expect_has "short sha links to the full sha" "[\`0123456\`](https://github.com/owine/docker-piwine/commit/$SHA)"
expect_has "run link" "**Run:** [#7](https://github.com/owine/docker-piwine/actions/runs/42)"
expect_has "success collapses the pipeline" "<details><summary>Pipeline</summary>"
expect_lacks "success has no raw pipeline line" "**Pipeline:**"

run OVERALL="rolled-back" PIPELINE="❌ deploy"
expect_has "rolled-back uses the warning emoji" "deploy: ⚠️"
expect_has "non-success shows the raw pipeline" "**Pipeline:** ❌ deploy"
expect_lacks "non-success has no details block" "<details>"

run OVERALL="failure"
expect_has "failure uses the cross emoji" "deploy: ❌"

run DESCRIPTION="Deployed 3 stacks." REMOVED_LINE="Removed: foo" DISABLED_LINE="Disabled: bar"
expect_has "description is printed" "Deployed 3 stacks."
expect_has "removed line is printed" "Removed: foo"
expect_has "disabled line is printed" "Disabled: bar"

run DESCRIPTION="Deployed 3 stacks."
expect_lacks "removed line absent when unset" "Removed:"
expect_lacks "disabled line absent when unset" "Disabled:"

echo
echo "Passed: $PASS  Failed: $FAIL"
if [[ $FAIL -gt 0 ]]; then
  printf '  - %s\n' "${FAILURES[@]}"
  exit 1
fi
