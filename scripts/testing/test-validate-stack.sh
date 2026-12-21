#!/usr/bin/env bash
# Unit tests for scripts/linting/validate-stack.sh (and lib/env-helpers.sh's
# create_temp_env, whose placeholder file the fake docker captures).
# Fake `yamllint` and `docker` on PATH; no real docker.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SUT="$REPO_ROOT/scripts/linting/validate-stack.sh"

TMPROOT=$(mktemp -d -t validate-stack-tests.XXXXXX)
trap 'rm -rf "$TMPROOT"' EXIT
export GITHUB_OUTPUT="$TMPROOT/github_output"

# Fakes, driven by env vars:
#   FAKE_YAMLLINT_RC   yamllint exit code (prints a lint error when non-zero)
#   FAKE_COMPOSE_RC    `compose config` exit code
#   FAKE_COMPOSE_OUT   file whose content `compose config` prints (stdout+stderr)
# Both log their argv to $FAKE_DIR/calls; compose copies its --env-file to
# $FAKE_DIR/env (the script deletes the temp file afterwards).
export FAKE_DIR="$TMPROOT/fake"
mkdir -p "$TMPROOT/bin" "$FAKE_DIR"
cat > "$TMPROOT/bin/yamllint" <<'EOF'
#!/usr/bin/env bash
echo "yamllint $*" >> "$FAKE_DIR/calls"
if [[ "${FAKE_YAMLLINT_RC:-0}" != 0 ]]; then
  echo "${!#}"
  echo "  3:1       error    trailing spaces  (trailing-spaces)"
  exit "$FAKE_YAMLLINT_RC"
fi
EOF
cat > "$TMPROOT/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >> "$FAKE_DIR/calls"
[[ "$1 $2" == "compose --env-file" && "$4" == "-f" && "$6" == "config" ]] \
  || { echo "fake docker: unexpected $*" >&2; exit 2; }
cp "$3" "$FAKE_DIR/env"
[[ -n "${FAKE_COMPOSE_OUT:-}" ]] && cat "$FAKE_COMPOSE_OUT"
exit "${FAKE_COMPOSE_RC:-0}"
EOF
chmod +x "$TMPROOT/bin/yamllint" "$TMPROOT/bin/docker"
export PATH="$TMPROOT/bin:$PATH"

WORK="$TMPROOT/repo"
mkdir -p "$WORK/app"
cat > "$WORK/app/compose.yaml" <<'EOF'
services:
  app:
    image: example/app:${APP_TAG}
    environment:
      TZ: ${TZ}
      PUID: ${PUID}
      PGID: ${PGID}
      DATA_PATH: ${APPDATA_PATH}
      CONF: ${CONFIG_DIR}
      DOMAIN: ${DOMAIN}
      PORT: ${WEB_PORT}
      DB_PASS: ${DB_PASSWORD}
      API: ${API_KEY}
      TOK: ${GH_TOKEN}
      HOST_IP: ${SERVER_HOST_IP}
      IP: ${IP}
      URL: ${APP_URL}
      DB_HOST: ${DB_HOST}
      MAIL: ${RECIPIENT_EMAIL}
      AGAIN: ${TZ}
EOF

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

# run <argv...>: runs the script from the fixture repo; sets RC and OUT.
run() {
  : > "$FAKE_DIR/calls"
  rm -f "$FAKE_DIR/env"
  RC=0
  OUT=$(cd "$WORK" && "$SUT" "$@" 2>&1) || RC=$?
}

# expect_rc <name> <expected_rc>
expect_rc() {
  if [[ "$RC" == "$2" ]]; then record "$1" true ""; else record "$1" false "expected rc=$2, got rc=$RC"; fi
}

# expect_count <name> <fixed string> <expected count>: lines of output containing it.
expect_count() {
  local n
  n=$(grep -cF -- "$2" <<<"$OUT" || true)
  if [[ "$n" == "$3" ]]; then record "$1" true ""; else record "$1" false "'$2' on $n line(s), expected $3"; fi
}

# expect_line <name> <file> <exact line>
expect_line() {
  if grep -qxF -- "$3" "$2" 2>/dev/null; then record "$1" true ""; else record "$1" false "no line '$3' in $(basename "$2")"; fi
}

ARGS=(--stack app --yamllint-config .yamllint)

echo "== argument validation =="

run --bogus
expect_rc "unknown argument fails" 1
run --stack app
expect_rc "missing --yamllint-config fails" 1
run --yamllint-config .yamllint
expect_rc "missing --stack fails" 1
run --stack "../app" --yamllint-config .yamllint
expect_rc "invalid stack name fails" 1
expect_count "  (nothing was linted)" "yamllint" 0

echo
echo "== both checks pass =="

run "${ARGS[@]}"
expect_rc "clean stack passes" 0
expect_count "overall pass banner" "ALL VALIDATION CHECKS PASSED" 1
expect_line "yamllint runs strict with the given config" "$FAKE_DIR/calls" \
  "yamllint --strict --config-file .yamllint ./app/compose.yaml"
if grep -q '^docker compose --env-file .* -f ./app/compose.yaml config$' "$FAKE_DIR/calls"; then
  record "compose config runs with a temp env file" true ""
else
  record "compose config runs with a temp env file" false "calls: $(paste -sd ';' "$FAKE_DIR/calls")"
fi

echo
echo "== create_temp_env placeholders (lib/env-helpers.sh) =="

E="$FAKE_DIR/env"
expect_line "TZ -> UTC" "$E" "TZ=UTC"
expect_line "PUID -> 1000" "$E" "PUID=1000"
expect_line "PGID -> 1000" "$E" "PGID=1000"
expect_line "*PATH* -> /tmp/placeholder" "$E" "APPDATA_PATH=/tmp/placeholder"
expect_line "*DIR* -> /tmp/placeholder" "$E" "CONFIG_DIR=/tmp/placeholder"
expect_line "*DOMAIN* -> example.com" "$E" "DOMAIN=example.com"
expect_line "*PORT* -> 8080" "$E" "WEB_PORT=8080"
expect_line "*PASS* -> secret placeholder" "$E" "DB_PASSWORD=placeholder-secret-value"
expect_line "*KEY* -> secret placeholder" "$E" "API_KEY=placeholder-secret-value"
expect_line "*TOKEN* -> secret placeholder" "$E" "GH_TOKEN=placeholder-secret-value"
expect_line "*_IP beats *HOST* -> address" "$E" "SERVER_HOST_IP=127.0.0.1"
expect_line "bare IP -> address" "$E" "IP=127.0.0.1"
expect_line "*URL* -> URL" "$E" "APP_URL=http://localhost:8080"
expect_line "*HOST* -> URL" "$E" "DB_HOST=http://localhost:8080"
expect_line "*IP* inside a word is not an address" "$E" "RECIPIENT_EMAIL=placeholder_value"
expect_line "anything else -> placeholder_value" "$E" "APP_TAG=placeholder_value"
dups=$(cut -d= -f1 "$E" | sort | uniq -d)
if [[ -z "$dups" ]]; then
  record "a var used twice is written once" true ""
else
  record "a var used twice is written once" false "duplicates: $dups"
fi

echo
echo "== failures =="

FAKE_YAMLLINT_RC=1 run "${ARGS[@]}"
expect_rc "yamllint failure fails the stack" 1
expect_count "yamllint is listed as failed" "• YAML linting (yamllint)" 1
expect_count "compose is not listed as failed" "• Docker Compose validation" 0
# The live tee prints ./app/compose.yaml; the summary re-indents it, ./ stripped.
if grep -qxF "    app/compose.yaml" <<<"$OUT" && grep -qxF "./app/compose.yaml" <<<"$OUT"; then
  record "the lint error reaches the summary with ./ stripped" true ""
else
  record "the lint error reaches the summary with ./ stripped" false "no '    app/compose.yaml' summary line"
fi
expect_count "fix hint names the stack file" "yamllint --strict --config-file .yamllint app/compose.yaml" 1

COMPOSE_MIXED="$TMPROOT/compose-mixed.txt"
cat > "$COMPOSE_MIXED" <<'EOF'
WARNING: The "DB_PASS" variable is not set. Defaulting to a blank string.
time="2026-12-21T00:00:00Z" level=warning msg="The \"FOO\" variable is not set. Defaulting to a blank string."
time="2026-12-21T00:00:00Z" level=warning msg="unrelated warning kept"
service "app" refers to undefined volume data: invalid compose project
EOF
FAKE_COMPOSE_RC=1 FAKE_COMPOSE_OUT="$COMPOSE_MIXED" run "${ARGS[@]}"
expect_rc "compose failure fails the stack" 1
expect_count "compose is listed as failed" "• Docker Compose validation (docker compose config)" 1
expect_count "yamllint is not listed as failed" "• YAML linting" 0
# Every line appears once from the live tee; the summary repeats only the kept ones.
expect_count "real error is repeated in the summary" "refers to undefined volume" 2
expect_count "Compose 2.x not-set warning is filtered" 'WARNING: The "DB_PASS" variable is not set' 1
expect_count "Compose 5.x not-set warning is filtered" 'level=warning msg="The \"FOO\" variable is not set' 1
expect_count "other warnings are kept" "unrelated warning kept" 2

COMPOSE_WARN_ONLY="$TMPROOT/compose-warn.txt"
head -n 1 "$COMPOSE_MIXED" > "$COMPOSE_WARN_ONLY"
FAKE_COMPOSE_RC=1 FAKE_COMPOSE_OUT="$COMPOSE_WARN_ONLY" run "${ARGS[@]}"
expect_rc "warning-only compose failure still fails" 1
expect_count "all-filtered output falls back to the raw lines" 'WARNING: The "DB_PASS" variable is not set' 2

FAKE_COMPOSE_RC=1 run "${ARGS[@]}"
expect_rc "silent compose failure fails" 1
expect_count "silent failure gets a generic line" "Configuration errors detected (see full output above)" 1

FAKE_YAMLLINT_RC=1 FAKE_COMPOSE_RC=1 FAKE_COMPOSE_OUT="$COMPOSE_MIXED" run "${ARGS[@]}"
expect_rc "both failing fails" 1
expect_count "both listed: yamllint" "• YAML linting (yamllint)" 1
expect_count "both listed: compose" "• Docker Compose validation (docker compose config)" 1
expect_count "overall failure banner" "OVERALL STATUS: VALIDATION FAILED" 1

echo
echo "Passed: $PASS  Failed: $FAIL"
if [[ $FAIL -gt 0 ]]; then
  printf '  - %s\n' "${FAILURES[@]}"
  exit 1
fi
