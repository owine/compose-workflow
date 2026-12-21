#!/usr/bin/env bash
# Unit tests for scripts/linting/validate-image-platforms.sh
#  1. classify_failure / is_definitive_failure, extracted from the script (they
#     are defined mid-script, after argument parsing, so it can't be sourced).
#  2. End-to-end runs against a fake `docker` on PATH that answers
#     `compose ... config --images|--services` and
#     `buildx imagetools inspect --raw <ref>` from fixture files, plus a fake
#     `sleep` that only logs, so retry back-off costs nothing. No real docker.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SUT="$REPO_ROOT/scripts/linting/validate-image-platforms.sh"

TMPROOT=$(mktemp -d -t image-platforms-tests.XXXXXX)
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

echo "== classify_failure / is_definitive_failure =="

FUNCS="$TMPROOT/funcs.sh"
sed -n -e '/^is_definitive_failure() {$/,/^}$/p' -e '/^classify_failure() {$/,/^}$/p' "$SUT" > "$FUNCS"
# shellcheck source=/dev/null
source "$FUNCS"
# shellcheck disable=SC2034  # read by classify_failure (sourced above)
INSPECT_ATTEMPTS=3   # read by classify_failure; the script sets it before defining it
for fn in is_definitive_failure classify_failure; do
  if declare -F "$fn" >/dev/null; then
    record "$fn extracted from the script" true ""
  else
    record "$fn extracted from the script" false "renamed or reshaped? update the sed range above"
  fi
done

AUTH="registry auth rejected — check the registry login step and its 1Password credentials"
NOTFOUND="manifest not found — the pinned digest does not exist in this registry"
UNREACH="registry unreachable after 3 attempts"

# expect_class <name> <expected classify_failure> <expected definitive yes|no> <message>
expect_class() {
  local name="$1" expected="$2" expected_def="$3" msg="$4" got def
  got=$(classify_failure "$msg")
  if is_definitive_failure "$msg"; then def=yes; else def=no; fi
  if [[ "$got" == "$expected" && "$def" == "$expected_def" ]]; then
    record "$name" true ""
  else
    record "$name" false "expected '$expected' definitive=$expected_def, got '$got' definitive=$def"
  fi
}

expect_class "401 Unauthorized" "$AUTH" yes \
  'ERROR: unexpected status from HEAD request to https://ghcr.io/v2/x/manifests/sha256:ab: 401 Unauthorized'
expect_class "403 Forbidden" "$AUTH" yes 'failed to fetch: 403 Forbidden'
expect_class "unauthorized: token" "$AUTH" yes 'ERROR: unauthorized: authentication required'
expect_class "denied: token" "$AUTH" yes 'ERROR: denied: requested access to the resource is denied'
expect_class "auth match is case-insensitive" "$AUTH" yes 'UNAUTHORIZED: who are you'
expect_class "auth wins over not-found when both appear" "$AUTH" yes \
  'denied: requested access to the resource is denied; repository not found'
expect_class "manifest unknown" "$NOTFOUND" yes 'ERROR: manifest unknown: manifest unknown'
expect_class "name unknown" "$NOTFOUND" yes 'ERROR: name unknown: repository name not known to registry'
expect_class "not found" "$NOTFOUND" yes 'ERROR: docker.io/library/nginx@sha256:ab: not found'
expect_class "not-found match is case-insensitive" "$NOTFOUND" yes 'MANIFEST UNKNOWN'
expect_class "timeout is transient" "$UNREACH" no 'dial tcp 1.2.3.4:443: i/o timeout'
expect_class "429 is transient" "$UNREACH" no 'unexpected status: 429 Too Many Requests'
expect_class "5xx is transient" "$UNREACH" no 'unexpected status: 503 Service Unavailable'
expect_class "connection reset is transient" "$UNREACH" no 'read: connection reset by peer'
expect_class "empty message is transient" "$UNREACH" no ''
# 'unauthorized' without the colon or the 401 code is not an auth signal.
expect_class "bare 'unauthorized' word is transient" "$UNREACH" no 'proxy said unauthorized maybe'

echo
echo "== end-to-end =="

# Fake docker. Fixtures live in $FAKE_DIR:
#   images            stdout of `compose config --images` (FAKE_CONFIG_RC = its rc)
#   services          stdout of `compose config --services`
#   <hex>.out / .rc   `imagetools inspect --raw <ref@sha256:hex>` stdout / rc
#   <hex>.<n>.out/.rc the same for attempt n only (overrides the above)
# Calls are logged to $FAKE_DIR/docker.log, sleeps to $FAKE_DIR/sleep.log.
export FAKE_DIR="$TMPROOT/fake"
mkdir -p "$TMPROOT/bin"
cat > "$TMPROOT/bin/docker" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "$*" >> "$FAKE_DIR/docker.log"
if [[ "$1" == "compose" ]]; then
  case "${*: -1}" in
    --images)   cat "$FAKE_DIR/images" 2>/dev/null || true
                [[ "${FAKE_CONFIG_RC:-0}" == 0 ]] || { echo "service \"x\" has neither an image nor a build context" >&2; exit "$FAKE_CONFIG_RC"; } ;;
    --services) cat "$FAKE_DIR/services" 2>/dev/null || true ;;
    *) echo "fake docker: unexpected $*" >&2; exit 2 ;;
  esac
  exit 0
fi
[[ "$1 $2 $3 $4" == "buildx imagetools inspect --raw" ]] || { echo "fake docker: unexpected $*" >&2; exit 2; }
hex="${5##*@sha256:}"
n=$(( $(grep -c "^buildx imagetools inspect --raw $5\$" "$FAKE_DIR/docker.log") ))
base="$FAKE_DIR/$hex"
[[ -f "$base.$n.rc" || -f "$base.$n.out" ]] && base="$base.$n"
cat "$base.out" 2>/dev/null || true
exit "$(cat "$base.rc" 2>/dev/null || echo 0)"
EOF
cat > "$TMPROOT/bin/sleep" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_DIR/sleep.log"
EOF
chmod +x "$TMPROOT/bin/docker" "$TMPROOT/bin/sleep"
export PATH="$TMPROOT/bin:$PATH"

# The script reads ./<stack>/compose.yaml relative to its cwd.
WORK="$TMPROOT/repo"
mkdir -p "$WORK/app"
# shellcheck disable=SC2016  # ${APP_IMAGE} is literal compose syntax
printf 'services:\n  app:\n    image: ${APP_IMAGE}\n' > "$WORK/app/compose.yaml"

H1=$(printf '1%.0s' $(seq 1 64))
H2=$(printf '2%.0s' $(seq 1 64))
REF1="docker.io/library/app:1.0@sha256:$H1"
REF2="ghcr.io/owine/side:2.0@sha256:$H2"

# index <os/arch[/variant]>... -> OCI image index JSON with those children
index() {
  local p os arch variant entries=()
  for p in "$@"; do
    os="${p%%/*}"; arch="${p#*/}"; variant=""
    if [[ "$arch" == */* ]]; then variant="${arch#*/}"; arch="${arch%%/*}"; fi
    entries+=("$(jq -cn --arg os "$os" --arg a "$arch" --arg v "$variant" \
      '{mediaType: "application/vnd.oci.image.manifest.v1+json", digest: "sha256:00",
        platform: ({os: $os, architecture: $a} + (if $v == "" then {} else {variant: $v} end))}')")
  done
  jq -cn --argjson m "[$(IFS=,; echo "${entries[*]:-}")]" \
    '{mediaType: "application/vnd.oci.image.index.v1+json", schemaVersion: 2, manifests: $m}'
}

# setup [image ref]...: reset fixtures; the refs become `config --images` output.
setup() {
  rm -rf "$FAKE_DIR"
  mkdir -p "$FAKE_DIR"
  : > "$FAKE_DIR/docker.log"
  : > "$FAKE_DIR/sleep.log"
  echo "app" > "$FAKE_DIR/services"
  [[ $# -eq 0 ]] || printf '%s\n' "$@" > "$FAKE_DIR/images"
}

# manifest <hex> <json> [rc] / attempt <hex> <n> <stdout> <rc>
manifest() { printf '%s\n' "$2" > "$FAKE_DIR/$1.out"; echo "${3:-0}" > "$FAKE_DIR/$1.rc"; }
attempt() { printf '%s\n' "$3" > "$FAKE_DIR/$1.$2.out"; echo "$4" > "$FAKE_DIR/$1.$2.rc"; }

# expect_run <name> <expected_rc> <expected inspect calls> <expected sleeps> <expected text|""> -- <argv...>
expect_run() {
  local name="$1" expected_rc="$2" expected_calls="$3" expected_sleeps="$4" expected_text="$5"
  shift 6
  local out rc=0 calls sleeps
  out=$(cd "$WORK" && "$SUT" "$@" 2>&1) || rc=$?
  calls=$(grep -c '^buildx imagetools inspect' "$FAKE_DIR/docker.log" || true)
  sleeps=$(paste -sd ' ' "$FAKE_DIR/sleep.log")
  if [[ "$rc" == "$expected_rc" && "$calls" == "$expected_calls" && "$sleeps" == "$expected_sleeps" ]] \
     && { [[ -z "$expected_text" ]] || grep -qF -- "$expected_text" <<<"$out"; }; then
    record "$name" true ""
  else
    record "$name" false "expected rc=$expected_rc inspects=$expected_calls sleeps='$expected_sleeps' text='$expected_text', got rc=$rc inspects=$calls sleeps='$sleeps'; output: $(tail -n 3 <<<"$out" | tr '\n' '|')"
  fi
}

P=(--stack app --platforms)

# --- argument and input validation (no inspect calls) ---
setup "$REF1"
expect_run "unknown argument" 1 0 "" "Unknown argument: --bogus" -- --bogus x
expect_run "missing --platforms" 1 0 "" "PLATFORMS" -- --stack app
expect_run "missing --stack" 1 0 "" "STACK" -- --platforms linux/amd64
expect_run "invalid stack name" 1 0 "" "Invalid stack name" -- --stack "../app" --platforms linux/amd64
expect_run "platform without arch" 1 0 "" "Invalid platform 'linux'" -- "${P[@]}" linux
expect_run "uppercase platform" 1 0 "" "Invalid platform" -- "${P[@]}" Linux/AMD64
expect_run "one bad platform in a list" 1 0 "" "Invalid platform 'arm64'" -- "${P[@]}" linux/amd64,arm64
expect_run "missing compose file" 1 0 "" "Compose file not found: ./nope/compose.yaml" -- --stack nope --platforms linux/amd64

# --- image list resolution ---
setup "$REF1"
FAKE_CONFIG_RC=1 expect_run "config --images failure fails loudly" 1 0 "" \
  "'docker compose config --images' failed" -- "${P[@]}" linux/amd64

setup
expect_run "services but zero image refs fails" 1 0 "" "declares services but resolved 0 image refs" -- "${P[@]}" linux/amd64

setup
: > "$FAKE_DIR/services"
expect_run "no services and no images passes" 0 0 "" "no services declared" -- "${P[@]}" linux/amd64

setup "docker.io/library/app:1.0"
expect_run "tag-only ref is skipped, never inspected" 0 0 "" "Skipping (no digest pin)" -- "${P[@]}" linux/amd64

setup "$REF1" "$REF1"
manifest "$H1" "$(index linux/amd64)"
expect_run "duplicate refs are inspected once" 0 1 "" "1 verified, 0 skipped" -- "${P[@]}" linux/amd64

# --- platform matching ---
setup "$REF1"
manifest "$H1" "$(index linux/amd64 linux/arm64/v8 linux/arm/v7)"
expect_run "all requested platforms present" 0 1 "" "PASSED (1 verified, 0 skipped)" -- "${P[@]}" linux/amd64,linux/arm64/v8,linux/arm/v7

setup "$REF1"
manifest "$H1" "$(index linux/amd64)"
expect_run "missing platform fails" 1 1 "" "linux/arm64/v8 NOT FOUND in manifest list" -- "${P[@]}" linux/arm64/v8

setup "$REF1"
manifest "$H1" "$(index linux/amd64 linux/arm64)"
expect_run "variantless entry satisfies a variant request" 0 1 "" "✓ linux/arm64/v8" -- "${P[@]}" linux/arm64/v8

setup "$REF1"
manifest "$H1" "$(index linux/arm/v6)"
expect_run "different variant does not satisfy" 1 1 "" "linux/arm/v7 NOT FOUND" -- "${P[@]}" linux/arm/v7

setup "$REF1"
manifest "$H1" "$(index linux/arm64/v8)"
expect_run "variant entry satisfies a variantless request" 0 1 "" "✓ linux/arm64" -- "${P[@]}" linux/arm64

setup "$REF1"
manifest "$H1" "$(index windows/amd64)"
expect_run "os must match too" 1 1 "" "linux/amd64 NOT FOUND" -- "${P[@]}" linux/amd64

setup "$REF1"
manifest "$H1" "$(index)"
expect_run "empty children array is the publish race" 1 1 "" "children array is EMPTY" -- "${P[@]}" linux/amd64

setup "$REF1"
manifest "$H1" '{"mediaType":"application/vnd.oci.image.manifest.v1+json","schemaVersion":2,"config":{}}'
expect_run "single-manifest image is skipped" 0 1 "" "Single-manifest image" -- "${P[@]}" linux/amd64

setup "$REF1" "$REF2"
manifest "$H1" "$(index linux/arm64)"
manifest "$H2" "$(index linux/amd64)"
expect_run "one bad image of two fails the stack, both checked" 1 2 "" "FAILED (2 checked, 0 skipped)" -- "${P[@]}" linux/arm64

# --- inspect failures: classification and retry wiring ---
setup "$REF1"
manifest "$H1" "ERROR: unauthorized: authentication required" 1
expect_run "auth failure is not retried" 1 1 "" "Unable to inspect: $AUTH" -- "${P[@]}" linux/amd64

setup "$REF1"
manifest "$H1" "ERROR: manifest unknown" 1
expect_run "missing manifest is not retried" 1 1 "" "Unable to inspect: $NOTFOUND" -- "${P[@]}" linux/amd64

setup "$REF1"
manifest "$H1" "dial tcp: i/o timeout" 1
expect_run "transient failure retries 3x with 5s,10s back-off" 1 3 "5 10" "Unable to inspect: $UNREACH" -- "${P[@]}" linux/amd64

setup "$REF1"
manifest "$H1" "$(index linux/amd64)"
attempt "$H1" 1 "unexpected status: 429 Too Many Requests" 1
expect_run "transient then success passes" 0 2 "5" "✓ linux/amd64" -- "${P[@]}" linux/amd64

setup "$REF1"
attempt "$H1" 1 "unexpected status: 503 Service Unavailable" 1
attempt "$H1" 2 "ERROR: manifest unknown" 1
expect_run "transient then definitive stops retrying" 1 2 "5" "Unable to inspect: $NOTFOUND" -- "${P[@]}" linux/amd64

echo
echo "Passed: $PASS  Failed: $FAIL"
if [[ $FAIL -gt 0 ]]; then
  printf '  - %s\n' "${FAILURES[@]}"
  exit 1
fi
