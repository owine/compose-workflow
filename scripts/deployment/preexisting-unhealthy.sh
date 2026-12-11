#!/usr/bin/env bash
# Script Name: preexisting-unhealthy.sh
# Purpose: Tell a stack deploy failure the deploy caused apart from one caused
#          only by containers that were already broken before it ran and that
#          it never recreated.
#
# `docker compose up --wait` waits on every service in the project and stops
# at the first unhealthy one. A sidecar that went unhealthy hours earlier (say
# after a dockerd restart), whose config the commit never touched, fails the
# stack exactly like a bad image bump does, and the rollback that follows
# cannot fix it: reverting the commit does not change that container.
#
# Usage:
#   preexisting-unhealthy.sh classify  --before <file> --after <file>
#   preexisting-unhealthy.sh readiness --snapshot <file> [--exempt-ids <json>]
#
# Snapshot files hold `docker compose ps -a --format json` output: one JSON
# object per line, or a single JSON array. Fields used: ID, Name, Service,
# State, Health, ExitCode.
#
# classify prints one JSON object on stdout:
#   {"verdict":"preexisting"|"fail","exempt":[{service,name,id}],"failing":[...]}
# "preexisting" only when there is at least one failing container after the
# deploy and EVERY one of them
#   - has the same container ID as in --before (the deploy did not recreate
#     it), and
#   - was already failing in --before.
# Anything else, including no failing container at all (the failure is then
# unexplained), is "fail". Doubt always resolves to "fail", never the reverse.
#
# readiness prints {"state":"ready"|"pending"|"failed","failing":[names],"pending":[names]}
# for the containers in --snapshot whose ID is not in --exempt-ids (a JSON array
# of IDs):
#   ready    every one is healthy, running without a healthcheck, or exited 0
#            (a finished one-shot)
#   failed   any of them is failing
#   pending  otherwise (still starting)
# An empty non-exempt set is "failed": a stack must not pass vacuously.
#
# "Failing" matches the deploy job's dump_failed_stack and the health-check:
#   Health == "unhealthy"
#   or (State == "exited" and ExitCode != 0)
#   or (Health == "" and State not in {running, exited})   e.g. created, restarting, dead
#
# Invocation errors (unknown subcommand or flag) exit 1: the caller is wired up
# wrong. Malformed data (unreadable file, bad JSON) is not an invocation error:
# classify degrades to "fail" and readiness to "failed", rc 0, so a stack is
# never let through because its snapshot could not be read.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

# jq prelude shared by both subcommands.
# shellcheck disable=SC2016  # jq program, not shell expansion
JQ_DEFS='
  def failing:
    (.Health // "") == "unhealthy"
    or (.State == "exited" and ((.ExitCode // 0) != 0))
    or ((.Health // "") == "" and .State != "running" and .State != "exited");
  def ready:
    (.Health // "") == "healthy"
    or ((.Health // "") == "" and .State == "running")
    or (.State == "exited" and ((.ExitCode // 0) == 0));
  def brief: {service: .Service, name: .Name, id: .ID};
'

# load_snapshot <file> -> JSON array on stdout; returns 1 if unreadable/malformed.
# Accepts NDJSON (compose ps --format json) or a single array; empty -> [].
load_snapshot() {
  local file="$1"
  [[ -r "$file" ]] || return 1
  jq -cs '[.[] | if type == "array" then .[] else . end]
          | if all(.[]; type == "object") then . else error("non-object entry") end' \
    "$file" 2>/dev/null
}

usage_error() {
  log_error "$1"
  log_error "usage: $0 classify --before <file> --after <file>"
  log_error "       $0 readiness --snapshot <file> [--exempt-ids <json>]"
  exit 1
}

cmd_classify() {
  local before_file="" after_file=""
  while [[ $# -gt 0 ]]; do
    case $1 in
      --before) [[ $# -ge 2 ]] || usage_error "--before needs a value"; before_file=$2; shift 2 ;;
      --after)  [[ $# -ge 2 ]] || usage_error "--after needs a value";  after_file=$2;  shift 2 ;;
      *) usage_error "Unknown argument: $1" ;;
    esac
  done
  [[ -n "$before_file" && -n "$after_file" ]] || usage_error "classify needs --before and --after"

  local before after
  if ! before=$(load_snapshot "$before_file") || ! after=$(load_snapshot "$after_file"); then
    log_warning "preexisting-unhealthy: unreadable snapshot; treating the failure as caused by this deploy"
    jq -cn '{verdict: "fail", exempt: [], failing: []}'
    return 0
  fi

  jq -cn --argjson before "$before" --argjson after "$after" "$JQ_DEFS"'
    ($before | map(select(failing) | .ID) | map(select(. != null and . != ""))) as $broken_before
    | ($after | map(select(failing))) as $failing
    | ($failing | map(select(.ID as $id | $broken_before | index($id)))) as $pre
    | {
        verdict: (if ($failing | length) > 0 and ($pre | length) == ($failing | length)
                  then "preexisting" else "fail" end),
        exempt: (if ($failing | length) > 0 and ($pre | length) == ($failing | length)
                 then ($pre | map(brief)) else [] end),
        failing: ($failing | map(brief))
      }'
}

cmd_readiness() {
  local snap_file="" exempt="[]"
  while [[ $# -gt 0 ]]; do
    case $1 in
      --snapshot)   [[ $# -ge 2 ]] || usage_error "--snapshot needs a value";   snap_file=$2; shift 2 ;;
      --exempt-ids) [[ $# -ge 2 ]] || usage_error "--exempt-ids needs a value"; exempt=$2;    shift 2 ;;
      *) usage_error "Unknown argument: $1" ;;
    esac
  done
  [[ -n "$snap_file" ]] || usage_error "readiness needs --snapshot"

  local snap
  if ! snap=$(load_snapshot "$snap_file"); then
    log_warning "preexisting-unhealthy: unreadable snapshot; reporting failed"
    jq -cn '{state: "failed", failing: [], pending: []}'
    return 0
  fi
  # A malformed exempt list exempts nothing (strictest reading).
  if ! jq -e 'type == "array" and all(.[]; type == "string")' <<<"$exempt" >/dev/null 2>&1; then
    log_warning "preexisting-unhealthy: malformed --exempt-ids; exempting nothing"
    exempt="[]"
  fi

  jq -cn --argjson snap "$snap" --argjson exempt "$exempt" "$JQ_DEFS"'
    ($snap | map(select(.ID as $id | ($exempt | index($id)) | not))) as $rest
    | ($rest | map(select(failing) | .Name)) as $failing
    | ($rest | map(select((failing | not) and (ready | not)) | .Name)) as $pending
    | {
        state: (if ($rest | length) == 0 then "failed"
                elif ($failing | length) > 0 then "failed"
                elif ($pending | length) > 0 then "pending"
                else "ready" end),
        failing: $failing,
        pending: $pending
      }'
}

[[ $# -ge 1 ]] || usage_error "missing subcommand"
sub=$1; shift
case $sub in
  classify)  cmd_classify "$@" ;;
  readiness) cmd_readiness "$@" ;;
  *) usage_error "Unknown subcommand: $sub" ;;
esac
