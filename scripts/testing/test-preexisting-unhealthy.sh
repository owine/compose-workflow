#!/usr/bin/env bash
# Unit tests for scripts/deployment/preexisting-unhealthy.sh
# Pure input/output tests: snapshot fixtures in temp files, no docker.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SUT="$REPO_ROOT/scripts/deployment/preexisting-unhealthy.sh"

TMPROOT=$(mktemp -d -t preexisting-tests.XXXXXX)
trap 'rm -rf "$TMPROOT"' EXIT

PASS=0
FAIL=0
FAILURES=()

# c <service> <id> <state> <health> [exit_code] -> one compose-ps JSON line
c() {
  jq -cn --arg s "$1" --arg id "$2" --arg st "$3" --arg h "$4" --argjson ec "${5:-0}" \
    '{Service: $s, Name: $s, ID: $id, State: $st, Health: $h, ExitCode: $ec}'
}

# snap <line>... -> path of an NDJSON snapshot file
snap() {
  local f
  f=$(mktemp -p "$TMPROOT")
  [[ $# -gt 0 ]] && printf '%s\n' "$@" > "$f"
  echo "$f"
}

# check <name> <expected> <expected_rc> <jq filter> -- <argv...>
# Runs the script, applies <jq filter> to its stdout and compares with
# <expected>; also asserts the exit code.
check() {
  local name="$1" expected="$2" expected_rc="$3" filter="$4"
  shift 5
  local out actual rc=0
  out=$("$SUT" "$@" 2>/dev/null) || rc=$?
  actual=$(jq -c "$filter" <<<"${out:-null}" 2>/dev/null || echo "<unparseable>")
  if [[ "$actual" == "$expected" && "$rc" == "$expected_rc" ]]; then
    PASS=$((PASS + 1))
    echo "  ✅ $name"
  else
    FAIL=$((FAIL + 1))
    FAILURES+=("$name: expected '$expected' rc=$expected_rc, got '$actual' rc=$rc")
    echo "  ❌ $name: expected '$expected' rc=$expected_rc, got '$actual' rc=$rc"
  fi
}

verdict() { check "$1" "\"$2\"" 0 '.verdict' -- classify --before "$3" --after "$4"; }

echo "== classify =="

# The #1970 shape: traefik recreated (new ID) and healthy, cloudflared still
# starting, robots unhealthy before and after with the same ID.
B=$(snap "$(c traefik t1 running healthy)" "$(c robots r1 running unhealthy)" "$(c cfd c1 running healthy)")
A=$(snap "$(c traefik t2 running healthy)" "$(c robots r1 running unhealthy)" "$(c cfd c1 running starting)")
verdict "untouched unhealthy sidecar is pre-existing" preexisting "$B" "$A"
check "exempt lists the sidecar's id" '["r1"]' 0 '[.exempt[].id]' -- classify --before "$B" --after "$A"

A=$(snap "$(c traefik t2 running unhealthy)" "$(c robots r1 running unhealthy)")
verdict "recreated container also failing" fail "$B" "$A"
check "fail verdict exempts nothing" '[]' 0 '.exempt' -- classify --before "$B" --after "$A"

A=$(snap "$(c traefik t1 running healthy)" "$(c robots r2 running unhealthy)")
verdict "recreated sidecar failing (new id) is the deploy's" fail "$B" "$A"

B2=$(snap "$(c robots r1 running healthy)")
A=$(snap "$(c robots r1 running unhealthy)")
verdict "healthy before, unhealthy after, same id" fail "$B2" "$A"

B2=$(snap "$(c robots r1 running starting)")
verdict "only starting before is not pre-existing" fail "$B2" "$A"

B2=$(snap "$(c job j1 exited "" 1)")
A=$(snap "$(c job j1 exited "" 1)")
verdict "exited non-zero before and after, same id" preexisting "$B2" "$A"

B2=$(snap "$(c app a1 restarting "")")
A=$(snap "$(c app a1 restarting "")")
verdict "crash-looping before and after, same id" preexisting "$B2" "$A"

# A dependent left in `created` because its service_healthy dependency was the
# broken sidecar: the stack genuinely cannot start, so it must fail.
B2=$(snap "$(c robots r1 running unhealthy)")
A=$(snap "$(c robots r1 running unhealthy)" "$(c web w1 created "")")
verdict "dependent stuck in created fails the stack" fail "$B2" "$A"

A=$(snap "$(c robots r1 running healthy)")
verdict "nothing failing after: unexplained failure" fail "$B" "$A"

verdict "empty baseline (new stack)" fail "$(snap)" "$(snap "$(c robots r1 running unhealthy)")"

# Snapshot as a single JSON array instead of NDJSON.
ARR=$(mktemp -p "$TMPROOT"); jq -cs '.' "$B" > "$ARR"
verdict "array-form snapshot accepted" preexisting "$ARR" "$(snap "$(c robots r1 running unhealthy)")"

BAD=$(mktemp -p "$TMPROOT"); echo '{not json' > "$BAD"
verdict "malformed before -> fail" fail "$BAD" "$A"
verdict "missing file -> fail" fail "$TMPROOT/nope" "$A"
check "non-object entries -> fail" '"fail"' 0 '.verdict' -- classify --before "$(snap '"x"')" --after "$A"

echo "== readiness =="

ready() { check "$1" "\"$2\"" 0 '.state' -- readiness --snapshot "$3" --exempt-ids "$4"; }

S=$(snap "$(c traefik t2 running healthy)" "$(c robots r1 running unhealthy)" "$(c fetch f1 exited "" 0)" "$(c sock s1 running "")")
ready "all ready apart from the exempt one" ready "$S" '["r1"]'
ready "exempt nothing -> failed" failed "$S" '[]'
ready "malformed exempt list exempts nothing" failed "$S" 'not-json'

S=$(snap "$(c cfd c1 running starting)" "$(c robots r1 running unhealthy)")
ready "still starting -> pending" pending "$S" '["r1"]'
check "pending lists the container" '["cfd"]' 0 '.pending' -- readiness --snapshot "$S" --exempt-ids '["r1"]'

S=$(snap "$(c cfd c1 running starting)" "$(c web w1 exited "" 2)" "$(c robots r1 running unhealthy)")
ready "failing beats pending" failed "$S" '["r1"]'

ready "only exempt containers -> failed (no vacuous pass)" failed "$(snap "$(c robots r1 running unhealthy)")" '["r1"]'
ready "malformed snapshot -> failed" failed "$BAD" '[]'

echo "== invocation errors =="
check "no subcommand" 'null' 1 '.' --
check "unknown subcommand" 'null' 1 '.' -- bogus
check "unknown flag" 'null' 1 '.' -- classify --bogus x
check "classify missing --after" 'null' 1 '.' -- classify --before "$B"
check "flag without value" 'null' 1 '.' -- readiness --snapshot

echo
echo "Passed: $PASS  Failed: $FAIL"
if [[ $FAIL -gt 0 ]]; then
  printf '  - %s\n' "${FAILURES[@]}"
  exit 1
fi
