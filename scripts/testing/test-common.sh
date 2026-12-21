#!/usr/bin/env bash
# Unit tests for scripts/deployment/lib/common.sh and scripts/linting/lib/common.sh
# Each lib is sourced in a subshell (they define the same function names), so
# one lib's definitions never leak into the other's cases. No docker.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
DEPLOY_LIB="$REPO_ROOT/scripts/deployment/lib/common.sh"
LINT_LIB="$REPO_ROOT/scripts/linting/lib/common.sh"

TMPROOT=$(mktemp -d -t common-tests.XXXXXX)
trap 'rm -rf "$TMPROOT"' EXIT
export GITHUB_OUTPUT="$TMPROOT/github_output"

PASS=0
FAIL=0
FAILURES=()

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

# call <lib> <function> <args...>: runs the function in a subshell that sourced
# <lib>; sets RC, OUT (stdout) and ERR (stderr).
call() {
  local lib="$1"
  shift
  RC=0
  OUT=$(
    exec 2>"$TMPROOT/stderr"
    # shellcheck disable=SC1090
    source "$lib"
    "$@"
  ) || RC=$?
  ERR=$(cat "$TMPROOT/stderr")
}

# expect_case <name> <expected_rc> -- <lib> <function> <args...>
# Also asserts that nothing reaches stdout: the log helpers write to stderr so
# that callers capturing output via $(...) never see them.
expect_case() {
  local name="$1" expected_rc="$2"
  shift 3
  call "$@"
  if [[ "$RC" == "$expected_rc" && -z "$OUT" ]]; then
    record "$name" true ""
  else
    record "$name" false "expected rc=$expected_rc and empty stdout, got rc=$RC stdout='$OUT'"
  fi
}

# defines <lib> <function>: 0 if sourcing <lib> defines <function>.
defines() {
  # shellcheck disable=SC1090
  (source "$1"; declare -F "$2" >/dev/null)
}

SHA40="0123456789abcdef0123456789abcdef01234567"

for lib in "$DEPLOY_LIB" "$LINT_LIB"; do
  tag="${lib#"$REPO_ROOT"/scripts/}"
  echo "== $tag =="

  # --- validate_stack_name (both libs) ---
  for good in termix my-stack stack_2 A 0 a-b_c-9; do
    expect_case "validate_stack_name accepts '$good'" 0 -- "$lib" validate_stack_name "$good"
  done
  # The regex allows a leading dash ("-", "--help"). Harmless for today's
  # callers, which only use the name inside a ./<stack>/compose.yaml path;
  # pinned so tightening it is a deliberate, visible change.
  for odd in "-" "--help"; do
    expect_case "validate_stack_name accepts leading-dash '$odd' (current contract)" 0 -- "$lib" validate_stack_name "$odd"
  done
  # shellcheck disable=SC2016  # '$(id)' is a literal injection attempt
  for bad in "" "a b" "a/b" "../etc" "a.b" "stack!" '$(id)' 'a;b' " lead" "trail " $'stack\n' $'a\nb'; do
    printable=$(printf '%q' "$bad")
    expect_case "validate_stack_name rejects $printable" 1 -- "$lib" validate_stack_name "$bad"
  done
  call "$lib" validate_stack_name "bad name"
  record "validate_stack_name logs the bad value to stderr" \
    "$([[ "$ERR" == *"Invalid stack name: bad name"* ]] && echo true || echo false)" "stderr='$ERR'"

  # --- require_var (both libs) ---
  SOME_SET_VAR="value" expect_case "require_var accepts a non-empty var" 0 -- "$lib" require_var SOME_SET_VAR
  SOME_EMPTY_VAR="" expect_case "require_var rejects an empty var" 1 -- "$lib" require_var SOME_EMPTY_VAR
  expect_case "require_var rejects an unset var" 1 -- "$lib" require_var SURELY_UNSET_VAR_XYZ
  record "require_var names the missing var" \
    "$([[ "$ERR" == *"SURELY_UNSET_VAR_XYZ"* ]] && echo true || echo false)" "stderr='$ERR'"

  # --- set_github_output (both libs) ---
  : > "$GITHUB_OUTPUT"
  expect_case "set_github_output writes nothing to stdout" 0 -- "$lib" set_github_output stacks '["a","b"]'
  record "set_github_output appends key=value to GITHUB_OUTPUT" \
    "$([[ "$(cat "$GITHUB_OUTPUT")" == 'stacks=["a","b"]' ]] && echo true || echo false)" \
    "GITHUB_OUTPUT='$(cat "$GITHUB_OUTPUT")'"
  GITHUB_OUTPUT="" expect_case "set_github_output is a no-op without GITHUB_OUTPUT" 0 -- "$lib" set_github_output k v

  # --- format_list (both libs) ---
  call "$lib" format_list "a b c"
  record "format_list joins with ', '" \
    "$([[ "$OUT" == "a, b, c" ]] && echo true || echo false)" "got '$OUT'"
  call "$lib" format_list " a b"
  record "format_list drops a leading separator" \
    "$([[ "$OUT" == "a, b" ]] && echo true || echo false)" "got '$OUT'"

  # --- validate_sha / validate_op_reference (deployment lib only) ---
  if [[ "$lib" == "$LINT_LIB" ]]; then
    for fn in validate_sha validate_op_reference; do
      if defines "$lib" "$fn"; then
        record "$fn not in linting lib" false "linting lib now defines $fn: add cases for it here"
      else
        record "$fn not in linting lib (deployment-only)" true ""
      fi
    done
    echo
    continue
  fi

  expect_case "validate_sha accepts 40 lowercase hex" 0 -- "$lib" validate_sha "$SHA40"
  expect_case "validate_sha accepts 40 uppercase hex" 0 -- "$lib" validate_sha "$(tr 'a-f' 'A-F' <<<"$SHA40")"
  expect_case "validate_sha rejects 39 chars" 1 -- "$lib" validate_sha "${SHA40:0:39}"
  expect_case "validate_sha rejects 41 chars" 1 -- "$lib" validate_sha "${SHA40}0"
  expect_case "validate_sha rejects a short sha" 1 -- "$lib" validate_sha "${SHA40:0:7}"
  expect_case "validate_sha rejects non-hex" 1 -- "$lib" validate_sha "${SHA40:0:39}g"
  expect_case "validate_sha rejects empty" 1 -- "$lib" validate_sha ""
  expect_case "validate_sha rejects a ref name" 1 -- "$lib" validate_sha "main"
  expect_case "validate_sha rejects a trailing newline" 1 -- "$lib" validate_sha "$SHA40"$'\n'
  expect_case "validate_sha rejects surrounding spaces" 1 -- "$lib" validate_sha " $SHA40"
  expect_case "validate_sha rejects a sha256 digest" 1 -- "$lib" validate_sha "sha256:$SHA40"

  expect_case "validate_op_reference accepts op://vault/item/field" 0 -- \
    "$lib" validate_op_reference "op://Docker/discord-github-notifications/user_id"
  expect_case "validate_op_reference accepts spaces after the prefix" 0 -- \
    "$lib" validate_op_reference "op://Private/Cloudflare WAF API Token/credential"
  # Prefix check only, by design: the op CLI rejects a malformed path itself.
  expect_case "validate_op_reference accepts the bare prefix" 0 -- "$lib" validate_op_reference "op://"
  expect_case "validate_op_reference rejects empty" 1 -- "$lib" validate_op_reference ""
  expect_case "validate_op_reference rejects a plain URL" 1 -- \
    "$lib" validate_op_reference "https://discord.com/api/webhooks/1/x"
  expect_case "validate_op_reference is case-sensitive" 1 -- "$lib" validate_op_reference "OP://Docker/x/y"
  expect_case "validate_op_reference rejects a leading space" 1 -- "$lib" validate_op_reference " op://Docker/x/y"
  expect_case "validate_op_reference rejects a mid-string prefix" 1 -- "$lib" validate_op_reference "xop://Docker/x/y"
  expect_case "validate_op_reference rejects op:/ (one slash)" 1 -- "$lib" validate_op_reference "op:/Docker/x/y"
  echo
done

echo "Passed: $PASS  Failed: $FAIL"
if [[ $FAIL -gt 0 ]]; then
  printf '  - %s\n' "${FAILURES[@]}"
  exit 1
fi
