#!/usr/bin/env bash
# Tests for scripts/linting/validate-renovate.sh
#  1. Script logic against a fake `npx` on PATH: config discovery, the exact
#     validator invocation (no filename argument), exit-code propagation.
#  2. Fixtures against the REAL validator (`npx renovate@latest`, as the script
#     runs it): configs that must pass and configs that must fail. Needs node,
#     npx and the npm registry; set SKIP_RENOVATE_VALIDATOR=1 to skip this part
#     offline (CI never sets it).
# No docker either way.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SUT="$REPO_ROOT/scripts/linting/validate-renovate.sh"

TMPROOT=$(mktemp -d -t validate-renovate-tests.XXXXXX)
trap 'rm -rf "$TMPROOT"' EXIT
export GITHUB_OUTPUT="$TMPROOT/github_output"
# The validator honours these; keep the caller's environment out of the runs.
unset RENOVATE_CONFIG_FILE RENOVATE_CONFIG RENOVATE_TOKEN || true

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

# repo <name> <path> <content>: writes <content> to <path> inside a fresh fixture repo.
repo() {
  local dir="$TMPROOT/repos/$1"
  mkdir -p "$dir/$(dirname "$2")"
  printf '%s\n' "$3" > "$dir/$2"
}

# run_in <repo name|dir> <path-prefix>: runs the script from that repo root with
# <path-prefix> prepended to PATH; sets RC and OUT.
run_in() {
  local dir="$1" prefix="$2"
  [[ -d "$dir" ]] || dir="$TMPROOT/repos/$dir"
  RC=0
  OUT=$(cd "$dir" && PATH="$prefix${prefix:+:}$PATH" "$SUT" 2>&1) || RC=$?
}

echo "== script logic (fake npx) =="

FAKE_BIN="$TMPROOT/fakebin"
export FAKE_NPX_LOG="$TMPROOT/npx.log"
mkdir -p "$FAKE_BIN"
cat > "$FAKE_BIN/npx" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_NPX_LOG"
exit "${FAKE_NPX_RC:-0}"
EOF
chmod +x "$FAKE_BIN/npx"

# expect_fake <name> <expected_rc> <expected npx argv|<none>> <expected text> -- <repo>
expect_fake() {
  local name="$1" expected_rc="$2" expected_argv="$3" expected_text="$4" argv
  : > "$FAKE_NPX_LOG"
  run_in "$6" "$FAKE_BIN"
  argv=$(cat "$FAKE_NPX_LOG")
  [[ -n "$argv" ]] || argv="<none>"
  if [[ "$RC" == "$expected_rc" && "$argv" == "$expected_argv" ]] && grep -qF -- "$expected_text" <<<"$OUT"; then
    record "$name" true ""
  else
    record "$name" false "expected rc=$expected_rc npx='$expected_argv' text='$expected_text', got rc=$RC npx='$argv'"
  fi
}

ARGV="--yes --package renovate@latest -- renovate-config-validator --strict"

mkdir -p "$TMPROOT/repos/empty"
expect_fake "no config is skipped, validator not run" 0 "<none>" \
  "No Renovate config found in default locations" -- empty

repo pkgjson package.json '{"name":"x","renovate":{"extends":["config:recommended"]}}'
expect_fake "package.json renovate key is not a default location" 0 "<none>" "skipping validation" -- pkgjson

repo nested sub/renovate.json '{}'
expect_fake "config below a default location is not found" 0 "<none>" "skipping validation" -- nested

i=0
for loc in renovate.json renovate.json5 .github/renovate.json .github/renovate.json5 \
           .gitlab/renovate.json .gitlab/renovate.json5 .renovaterc .renovaterc.json .renovaterc.json5; do
  i=$((i + 1))
  repo "loc$i" "$loc" '{}'
  expect_fake "finds $loc and runs the validator with no filename" 0 "$ARGV" "📄 Config: $loc" -- "loc$i"
done

repo order1 .github/renovate.json '{}'
repo order1 renovate.json '{}'
expect_fake "reports the first location in resolution order" 0 "$ARGV" "📄 Config: renovate.json" -- order1

FAKE_NPX_RC=1 expect_fake "validator failure fails the script" 1 "$ARGV" "FAILED - Renovate config has issues" -- loc1
FAKE_NPX_RC=2 expect_fake "any non-zero validator rc fails the script" 1 "$ARGV" "renovate-config-validator --strict" -- loc1
expect_fake "validator success passes the script" 0 "$ARGV" "PASSED - Renovate config is valid" -- loc1

echo
echo "== fixtures (real renovate-config-validator) =="

if [[ "${SKIP_RENOVATE_VALIDATOR:-}" == "1" ]]; then
  echo "  ↷ SKIP_RENOVATE_VALIDATOR=1: fixture checks skipped"
elif ! command -v npx >/dev/null 2>&1; then
  record "npx available for fixture checks" false "install node/npx, or set SKIP_RENOVATE_VALIDATOR=1 to skip"
else
  # expect_fixture <name> <expected_rc> <repo>
  expect_fixture() {
    run_in "$3" ""
    if [[ "$RC" == "$2" ]]; then
      record "$1" true ""
    else
      record "$1" false "expected rc=$2, got rc=$RC; output tail: $(tail -n 15 <<<"$OUT" | tr '\n' '|')"
    fi
  }

  # Must pass.
  # shellcheck disable=SC2016  # "$schema" is a literal JSON key
  repo ok-github .github/renovate.json \
    '{"$schema": "https://docs.renovatebot.com/renovate-schema.json", "extends": ["config:recommended"]}'
  expect_fixture "valid .github/renovate.json" 0 ok-github

  repo ok-json5 renovate.json5 "{
  // JSON5: comments, unquoted keys, single quotes, trailing commas
  extends: ['config:recommended'],
  packageRules: [
    {matchUpdateTypes: ['minor', 'patch'], groupName: 'all non-major', automerge: true},
  ],
}"
  expect_fixture "valid renovate.json5 with JSON5 syntax" 0 ok-json5

  repo ok-rc .renovaterc '{"extends": ["config:recommended"], "timezone": "America/Chicago", "schedule": ["on monday"]}'
  expect_fixture "valid .renovaterc" 0 ok-rc

  # Must fail.
  repo bad-syntax renovate.json '{"extends": ["config:recommended"'
  expect_fixture "unparseable JSON fails" 1 bad-syntax

  repo bad-option .github/renovate.json '{"notARealOption": true}'
  expect_fixture "unknown option fails" 1 bad-option

  repo bad-type renovate.json '{"prHourlyLimit": "lots"}'
  expect_fixture "wrong value type fails" 1 bad-type

  repo bad-regex renovate.json '{"packageRules": [{"matchPackageNames": ["/[/"], "enabled": false}]}'
  expect_fixture "invalid regex fails" 1 bad-regex

  # --strict also fails a config that only needs migration.
  repo bad-migrate renovate.json '{"extends": ["config:base"]}'
  expect_fixture "config needing migration fails under --strict" 1 bad-migrate
fi

echo
echo "Passed: $PASS  Failed: $FAIL"
if [[ $FAIL -gt 0 ]]; then
  printf '  - %s\n' "${FAILURES[@]}"
  exit 1
fi
