#!/usr/bin/env bash
# Unit tests for scripts/linting/lint-summary.sh
# Fake `yamllint` and `docker` on PATH fail per stack; no real docker.
# Note: no workflow calls lint-summary.sh since compose-lint.yml collapsed its
# matrix into one job (4fc17d7); these tests pin its behaviour until it is
# either wired back in or deleted.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SUT="$REPO_ROOT/scripts/linting/lint-summary.sh"

TMPROOT=$(mktemp -d -t lint-summary-tests.XXXXXX)
trap 'rm -rf "$TMPROOT"' EXIT
export GITHUB_OUTPUT="$TMPROOT/github_output"

# FAKE_YAMLLINT_FAIL / FAKE_COMPOSE_FAIL: space-separated stacks whose
# compose.yaml the fake yamllint / `docker compose config` rejects.
mkdir -p "$TMPROOT/bin"
cat > "$TMPROOT/bin/yamllint" <<'EOF'
#!/usr/bin/env bash
file="${!#}"
stack=$(basename "$(dirname "$file")")
if [[ " ${FAKE_YAMLLINT_FAIL:-} " == *" $stack "* ]]; then
  echo "$file"
  echo "  1:1  error  wrong indentation  (indentation)"
  exit 1
fi
EOF
cat > "$TMPROOT/bin/docker" <<'EOF'
#!/usr/bin/env bash
[[ "$1 $2 $4 $6" == "compose --env-file -f config" ]] || { echo "fake docker: unexpected $*" >&2; exit 2; }
stack=$(basename "$(dirname "$5")")
if [[ " ${FAKE_COMPOSE_FAIL:-} " == *" $stack "* ]]; then
  echo 'WARNING: The "X" variable is not set. Defaulting to a blank string.'
  echo "services.$stack.ports must be a list"
  exit 1
fi
echo "name: $stack"
EOF
chmod +x "$TMPROOT/bin/yamllint" "$TMPROOT/bin/docker"
export PATH="$TMPROOT/bin:$PATH"

WORK="$TMPROOT/repo"
for s in alpha beta gamma; do
  mkdir -p "$WORK/$s"
  # shellcheck disable=SC2016  # ${TAG} is literal compose syntax
  printf 'services:\n  %s:\n    image: example/%s:${TAG}\n' "$s" "$s" > "$WORK/$s/compose.yaml"
done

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

# run <stacks json> <actionlint result> <lint result>: sets RC and OUT.
run() {
  RC=0
  OUT=$(cd "$WORK" && "$SUT" --stacks "$1" --yamllint-config .yamllint \
          --actionlint-result "$2" --lint-result "$3" 2>&1) || RC=$?
}

# expect <name> <expected_rc> <fixed string that must appear|""> [string that must not appear]
expect() {
  local name="$1" expected_rc="$2" want="$3" unwanted="${4:-}"
  if [[ "$RC" != "$expected_rc" ]]; then
    record "$name" false "expected rc=$expected_rc, got rc=$RC"
  elif [[ -n "$want" ]] && ! grep -qF -- "$want" <<<"$OUT"; then
    record "$name" false "missing '$want'"
  elif [[ -n "$unwanted" ]] && grep -qF -- "$unwanted" <<<"$OUT"; then
    record "$name" false "unexpected '$unwanted'"
  else
    record "$name" true ""
  fi
}

ALL='["alpha","beta","gamma"]'

echo "== argument validation =="

RC=0; OUT=$(cd "$WORK" && "$SUT" --bogus x 2>&1) || RC=$?
expect "unknown argument fails" 1 "Unknown argument: --bogus"
for missing in --stacks --yamllint-config --actionlint-result --lint-result; do
  argv=(--stacks "$ALL" --yamllint-config .yamllint --actionlint-result success --lint-result success)
  kept=()
  i=0
  while [[ $i -lt ${#argv[@]} ]]; do
    [[ "${argv[$i]}" == "$missing" ]] || kept+=("${argv[$i]}" "${argv[$((i + 1))]}")
    i=$((i + 2))
  done
  RC=0; OUT=$(cd "$WORK" && "$SUT" "${kept[@]}" 2>&1) || RC=$?
  expect "missing $missing fails" 1 "is not set"
done

echo
echo "== verdicts =="

run "$ALL" success success
expect "all green passes" 0 "FINAL STATUS: ALL VALIDATION CHECKS PASSED" "Failed Stacks Summary"
expect "  (stacks are listed)" 0 "Analyzing stacks: alpha, beta, gamma"
expect "  (each stack passes)" 0 "✅ Stack gamma passed all validations"

run "$ALL" failure success
expect "actionlint failure fails" 1 "• Workflow validation (actionlint)" "• Code quality validation"

run "$ALL" cancelled success
expect "unexpected actionlint result fails" 1 "UNKNOWN - Unexpected actionlint result: cancelled"

run "$ALL" success failure
expect "lint failure fails" 1 "• Code quality validation" "• Workflow validation"

run "$ALL" failure failure
expect "both failing lists both" 1 "• Workflow validation (actionlint)"
expect "  (and code quality)" 1 "• Code quality validation"

# The verdict follows --lint-result, not the re-run below: a stack that now
# lints clean under a failure result still fails, and vice versa.
FAKE_YAMLLINT_FAIL="beta" run "$ALL" success success
expect "verdict follows --lint-result even if a stack re-lints red" 0 "🚨 Stack beta has validation failures"

echo
echo "== per-stack reproduction =="

FAKE_YAMLLINT_FAIL="beta" run "$ALL" success failure
expect "yamllint failure is reproduced" 1 "1:1  error  wrong indentation"
expect "  (with ./ stripped from the path)" 1 "      beta/compose.yaml"
expect "  (and a fix hint)" 1 "Fix locally: yamllint --strict --config-file .yamllint beta/compose.yaml"
expect "  (summary names the stack and check)" 1 "• beta - YAML linting"
expect "  (passing stacks are not in the summary)" 1 "" "• alpha -"

FAKE_COMPOSE_FAIL="gamma" run "$ALL" success failure
expect "compose failure is reproduced" 1 "services.gamma.ports must be a list"
expect "  (not-set warnings are filtered out)" 1 "" "      WARNING: The \"X\" variable"
expect "  (summary names the stack and check)" 1 "• gamma - Docker Compose validation"

FAKE_YAMLLINT_FAIL="alpha" FAKE_COMPOSE_FAIL="alpha" run "$ALL" success failure
expect "both checks failing on one stack are both named" 1 "• alpha - YAML linting"
expect "  (compose too)" 1 "Docker Compose validation"

run '["alpha","missing"]' success success
expect "missing stack file is reported, verdict unchanged" 0 "ERROR: Stack file ./missing/compose.yaml not found"

run '[]' success success
expect "empty stack list with green results passes" 0 "FINAL STATUS: ALL VALIDATION CHECKS PASSED"

echo
echo "Passed: $PASS  Failed: $FAIL"
if [[ $FAIL -gt 0 ]]; then
  printf '  - %s\n' "${FAILURES[@]}"
  exit 1
fi
