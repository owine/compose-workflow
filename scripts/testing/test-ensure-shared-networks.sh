#!/usr/bin/env bash
# Unit tests for scripts/deployment/ensure-shared-networks.sh
# A fake `docker` on PATH answers `network inspect` from a table of networks
# and logs `network create` calls. No real docker.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SUT="$REPO_ROOT/scripts/deployment/ensure-shared-networks.sh"

TMPROOT=$(mktemp -d -t shared-networks-tests.XXXXXX)
trap 'rm -rf "$TMPROOT"' EXIT
export GITHUB_OUTPUT="$TMPROOT/github_output"

# Networks, one per line: <name>|<com.compose-workflow.shared>|<com.docker.compose.project>
export FAKE_NETWORKS="$TMPROOT/networks"
export FAKE_DOCKER_LOG="$TMPROOT/docker.log"
mkdir -p "$TMPROOT/bin"
cat > "$TMPROOT/bin/docker" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "$*" >> "$FAKE_DOCKER_LOG"
[[ "$1" == "network" ]] || { echo "fake docker: unexpected $*" >&2; exit 2; }
case "$2" in
  inspect)
    name="$3"
    # The script must ask for both labels, shared first, '|'-separated.
    [[ "$4" == "--format" && "$5" == *'"com.compose-workflow.shared"'*'|'*'"com.docker.compose.project"'* ]] \
      || { echo "fake docker: unexpected inspect format: ${*:4}" >&2; exit 2; }
    while IFS='|' read -r n shared project; do
      if [[ "$n" == "$name" ]]; then
        echo "$shared|$project"
        exit 0
      fi
    done < "$FAKE_NETWORKS"
    echo "Error response from daemon: network $name not found" >&2
    exit 1
    ;;
  create)
    [[ "${FAKE_CREATE_RC:-0}" == 0 ]] || { echo "Error response from daemon: boom" >&2; exit "$FAKE_CREATE_RC"; }
    # Last argument is the network name.
    echo "${!#}|true|" >> "$FAKE_NETWORKS"
    echo "f00dfeed"
    ;;
  *) echo "fake docker: unexpected $*" >&2; exit 2 ;;
esac
EOF
chmod +x "$TMPROOT/bin/docker"
export PATH="$TMPROOT/bin:$PATH"

PASS=0
FAIL=0
FAILURES=()

# setup <network line>...: reset the network table and the call log.
setup() {
  : > "$FAKE_NETWORKS"
  : > "$FAKE_DOCKER_LOG"
  [[ $# -eq 0 ]] || printf '%s\n' "$@" > "$FAKE_NETWORKS"
}

# expect_case <name> <expected_rc> <expected creates> <expected warnings> -- <argv...>
# <expected creates>: the `network create` argument lists, joined by ';'.
# <expected warnings>: number of ::warning:: lines on stdout.
expect_case() {
  local name="$1" expected_rc="$2" expected_creates="$3" expected_warnings="$4"
  shift 5
  local out rc=0 creates warnings
  out=$("$SUT" "$@" 2>"$TMPROOT/stderr") || rc=$?
  creates=$(grep '^network create ' "$FAKE_DOCKER_LOG" | sed 's/^network create //' | paste -sd ';' - || true)
  warnings=$(grep -c '^::warning::' <<<"$out" || true)
  LAST_OUT="$out"
  LAST_ERR=$(cat "$TMPROOT/stderr")
  if [[ "$rc" == "$expected_rc" && "$creates" == "$expected_creates" && "$warnings" == "$expected_warnings" ]]; then
    PASS=$((PASS + 1))
    echo "  ✅ $name"
  else
    FAIL=$((FAIL + 1))
    FAILURES+=("$name: expected rc=$expected_rc creates='$expected_creates' warnings=$expected_warnings, got rc=$rc creates='$creates' warnings=$warnings")
    echo "  ❌ $name: expected rc=$expected_rc creates='$expected_creates' warnings=$expected_warnings, got rc=$rc creates='$creates' warnings=$warnings"
  fi
}

# expect_text <name> <haystack> <fixed string>
expect_text() {
  if grep -qF -- "$3" <<<"$2"; then
    PASS=$((PASS + 1))
    echo "  ✅ $1"
  else
    FAIL=$((FAIL + 1))
    FAILURES+=("$1: missing '$3'")
    echo "  ❌ $1: missing '$3'"
  fi
}

# expect_no_docker <name>: the last run made no docker calls at all.
expect_no_docker() {
  if [[ ! -s "$FAKE_DOCKER_LOG" ]]; then
    PASS=$((PASS + 1))
    echo "  ✅ $1"
  else
    FAIL=$((FAIL + 1))
    FAILURES+=("$1: docker was called: $(paste -sd ';' "$FAKE_DOCKER_LOG")")
    echo "  ❌ $1: docker was called"
  fi
}

CREATE_PROXY="--driver bridge --label com.compose-workflow.shared=true proxy"
CREATE_BACKUP="--driver bridge --label com.compose-workflow.shared=true backup"

echo "== existing networks =="

setup "proxy|true|"
expect_case "labelled network is reused untouched" 0 "" 0 -- proxy
expect_text "reuse is reported" "$LAST_ERR" "proxy exists"

setup "proxy||"
expect_case "unlabelled network is reused with a warning" 0 "" 1 -- proxy
expect_text "unlabelled warning names the prune risk" "$LAST_OUT" \
  "::warning::shared network proxy predates this script (no com.compose-workflow.shared label)"
expect_text "unlabelled warning gives the fix" "$LAST_OUT" "docker network rm proxy"

setup "proxy|true|dockge"
expect_case "project-owned labelled network warns once" 0 "" 1 -- proxy
expect_text "project warning names the project" "$LAST_OUT" \
  "::warning::shared network proxy is owned by Compose project 'dockge'"

setup "proxy||dockge"
expect_case "project-owned unlabelled network warns twice" 0 "" 2 -- proxy

setup "proxy|false|"
expect_case "label set to a value other than true still warns" 0 "" 1 -- proxy

echo
echo "== missing networks =="

setup
expect_case "missing network is created with the shared label" 0 "$CREATE_PROXY" 0 -- proxy
expect_text "creation is reported" "$LAST_ERR" "created proxy"

setup "proxy|true|"
expect_case "only the missing one of two is created" 0 "$CREATE_BACKUP" 0 -- proxy backup

setup
expect_case "both missing are created in order" 0 "$CREATE_PROXY;$CREATE_BACKUP" 0 -- proxy backup

setup
expect_case "second run is idempotent" 0 "$CREATE_PROXY" 0 -- proxy
: > "$FAKE_DOCKER_LOG"
expect_case "  (rerun creates nothing)" 0 "" 0 -- proxy

setup
FAKE_CREATE_RC=1 expect_case "docker create failure fails the script" 1 "$CREATE_PROXY" 0 -- proxy

setup
expect_case "no arguments is a no-op" 0 "" 0 --
expect_no_docker "  (no docker calls)"

echo
echo "== name validation =="

# shellcheck disable=SC2016  # '$(id)' is a literal injection attempt
for bad in "-proxy" ".proxy" "_proxy" "bad name" "a/b" "../etc" 'x;rm' '$(id)' ""; do
  setup
  expect_case "rejects '$bad'" 1 "" 0 -- "$bad"
  expect_no_docker "  ('$bad' never reaches docker)"
done
expect_text "rejection is logged" "$LAST_ERR" "invalid network name"

for good in "proxy" "a" "my-net_2.0" "9lives"; do
  setup
  expect_case "accepts '$good'" 0 "--driver bridge --label com.compose-workflow.shared=true $good" 0 -- "$good"
done

setup
expect_case "bad name stops the run; earlier names already handled" 1 "$CREATE_PROXY" 0 -- proxy "bad name" backup

echo
echo "Passed: $PASS  Failed: $FAIL"
if [[ $FAIL -gt 0 ]]; then
  printf '  - %s\n' "${FAILURES[@]}"
  exit 1
fi
