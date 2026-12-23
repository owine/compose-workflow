#!/usr/bin/env bash
# Script Name: holds.sh
# Purpose: Keep a rolled-back stack on its last good version until its files
#          change on the deployed branch.
#
# A per-stack rollback moves one stack directory back but leaves HEAD at the
# commit that contains the bad version. Without a hold, the next deploy of any
# other stack retries the bad version, and because the failing stack is not
# part of that deploy's change set the rollback goes whole-tree: it undoes the
# unrelated update and resets to a commit that still contains the bad version.
#
# State: <live>/.git/compose-holds.json, {"<stack>": {"good": sha, "bad": sha}}
#   good  commit whose copy of the stack directory last ran healthy
#   bad   commit whose copy of it failed
# It lives in .git so `git reset --hard` cannot remove it and it never makes
# the tree dirty.
#
# A hold is ACTIVE at a commit when that commit's copy of the stack directory
# is identical to the bad one (same git tree). Unrelated commits keep it
# active; any change inside the stack directory releases it.
#
# Usage (every command needs --live <repo>):
#   holds.sh apply     --target <sha> [--force true|false]
#       Run with the live tree already reset to <sha>. Restores held stacks to
#       their good version. --force true releases every hold for this run.
#       Prints/emits held_stacks=[{stack,good,bad}].
#   holds.sh last-good --stack <name> --previous <sha>
#       Commit to roll <name> back to: <sha>, unless <sha> itself contains the
#       held bad version, then the hold's good commit.
#   holds.sh restore   --stack <name> --good <sha>
#       Make the stack directory match <sha>, deleting tracked files it lacks.
#   holds.sh record    --stack <name> --good <sha> --bad <sha>
#   holds.sh settle    --held <json> --failed <json>
#       After a deploy: drop holds that were neither held during it nor failed.
#       <held> is apply's output, <failed> an array of names. Anything
#       malformed or empty changes nothing.
#   holds.sh list
#       Emits held_stacks for the holds active at HEAD.
#
# An unreadable state file or an unknown commit resolves to "no hold", which is
# the behaviour without this script. It never fails a deploy for that.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

CMD="${1:-}"
[[ $# -gt 0 ]] && shift

LIVE="" TARGET="" FORCE="false" STACK="" PREVIOUS="" GOOD="" BAD="" HELD="" FAILED=""
while [[ $# -gt 0 ]]; do
  [[ $# -ge 2 ]] || { log_error "Missing value for $1"; exit 1; }
  case $1 in
    --live)     LIVE=$2 ;;
    --target)   TARGET=$2 ;;
    --force)    FORCE=$2 ;;
    --stack)    STACK=$2 ;;
    --previous) PREVIOUS=$2 ;;
    --good)     GOOD=$2 ;;
    --bad)      BAD=$2 ;;
    --held)     HELD=$2 ;;
    --failed)   FAILED=$2 ;;
    *) log_error "Unknown argument: $1"; exit 1 ;;
  esac
  shift 2
done

require_var LIVE || exit 1
GIT_DIR_PATH=$(git -C "$LIVE" rev-parse --absolute-git-dir)
STATE="$GIT_DIR_PATH/compose-holds.json"

valid_stack() { [[ "$1" =~ ^[a-zA-Z0-9._-]+$ && "$1" != "." && "$1" != ".." ]]; }

need_stack() {
  require_var STACK || exit 1
  valid_stack "$STACK" || { log_error "Invalid stack name: $STACK"; exit 1; }
}

# Prints the state, or {} when it is missing or not in the expected shape.
read_state() {
  [[ -f "$STATE" ]] || { echo '{}'; return; }
  if ! jq -ce 'if type == "object" and all(.[];
        type == "object" and (.good | type) == "string" and (.bad | type) == "string")
      then . else error("bad shape") end' "$STATE" 2>/dev/null; then
    echo "::warning::$STATE is unreadable; ignoring all holds" >&2
    echo '{}'
  fi
}

# Atomic, so an interrupted run cannot leave half a file. Group-writable like
# the rest of the shared live tree.
write_state() {
  local tmp
  tmp=$(mktemp "$STATE.XXXXXX")
  printf '%s\n' "$1" > "$tmp"
  chmod 664 "$tmp"
  mv -f "$tmp" "$STATE"
}

# Tree id of a stack directory at a commit; empty when it isn't there.
stack_tree() { git -C "$LIVE" rev-parse --verify --quiet "$1:$2" 2>/dev/null || true; }

same_stack() {
  local a b
  a=$(stack_tree "$1" "$3")
  b=$(stack_tree "$2" "$3")
  [[ -n "$a" && "$a" == "$b" ]]
}

# `git restore` deletes tracked files the source lacks; `git checkout -- path`
# would leave them, e.g. a compose.override.yaml the bad version added. The
# existence check matters: with no such directory, restore would delete it all.
restore_stack() {
  [[ -n "$(stack_tree "$2" "$1")" ]] || return 1
  git -C "$LIVE" restore --source="$2" --staged --worktree -- "$1/"
}

emit_held() {
  set_github_output held_stacks "$1"
  printf '%s\n' "$1"
}

# Holds active at commit $1, as [{stack,good,bad}].
active_at() {
  local ref=$1 state stack good bad out='[]'
  state=$(read_state)
  while IFS=$'\t' read -r stack good bad; do
    [[ -n "$stack" ]] || continue
    valid_stack "$stack" || continue
    same_stack "$ref" "$bad" "$stack" || continue
    out=$(jq -c --arg s "$stack" --arg g "$good" --arg b "$bad" \
      '. + [{stack: $s, good: $g, bad: $b}]' <<<"$out")
  done < <(jq -r 'to_entries[] | [.key, .value.good, .value.bad] | @tsv' <<<"$state")
  printf '%s\n' "$out"
}

case "$CMD" in
  apply)
    require_var TARGET || exit 1
    if [[ "$FORCE" == "true" ]]; then
      log_info "Forced deploy: retrying held stacks at the target version"
      emit_held '[]'
      exit 0
    fi
    held='[]'
    while IFS=$'\t' read -r stack good; do
      [[ -n "$stack" ]] || continue
      if restore_stack "$stack" "$good" >&2; then
        echo "::warning::$stack is held at ${good:0:7} after an earlier rollback; change it on the deployed branch to release it, or run with force-deploy to retry" >&2
        held=$(jq -c --arg s "$stack" '. + [$s]' <<<"$held")
      else
        echo "::warning::cannot restore held stack $stack to ${good:0:7}; deploying the target version" >&2
      fi
    done < <(active_at "$TARGET" | jq -r '.[] | [.stack, .good] | @tsv')
    emit_held "$(active_at "$TARGET" | jq -c --argjson h "$held" 'map(select(.stack as $s | $h | index($s)))')"
    ;;
  last-good)
    need_stack
    require_var PREVIOUS || exit 1
    good=$(active_at "$PREVIOUS" | jq -r --arg s "$STACK" '.[] | select(.stack == $s) | .good')
    if [[ -n "$good" && -n "$(stack_tree "$good" "$STACK")" ]]; then
      printf '%s\n' "$good"
    else
      printf '%s\n' "$PREVIOUS"
    fi
    ;;
  restore)
    need_stack
    require_var GOOD || exit 1
    restore_stack "$STACK" "$GOOD"
    ;;
  record)
    need_stack
    validate_sha "$GOOD" || exit 1
    validate_sha "$BAD" || exit 1
    # Identical content means the stack failed for some other reason than its
    # files; a hold would only hide that.
    if same_stack "$GOOD" "$BAD" "$STACK"; then
      log_warning "$STACK is identical at ${GOOD:0:7} and ${BAD:0:7}; not holding it"
      exit 0
    fi
    write_state "$(read_state | jq -c --arg s "$STACK" --arg g "$GOOD" --arg b "$BAD" '.[$s] = {good: $g, bad: $b}')"
    log_info "Holding $STACK at ${GOOD:0:7}"
    ;;
  settle)
    [[ -f "$STATE" ]] || exit 0
    if ! keep=$(jq -cne --argjson h "${HELD:-null}" --argjson f "${FAILED:-null}" \
        'if ($h | type) == "array" and ($f | type) == "array" and all($h[]; type == "object") and all($f[]; type == "string")
         then ($h | map(.stack)) + $f else error("bad input") end' 2>/dev/null); then
      echo "::warning::holds.sh settle: malformed input; leaving holds unchanged" >&2
      exit 0
    fi
    write_state "$(read_state | jq -c --argjson k "$keep" 'with_entries(select(.key as $s | $k | index($s)))')"
    ;;
  list)
    emit_held "$(active_at HEAD)"
    ;;
  *)
    log_error "Usage: holds.sh apply|last-good|restore|record|settle|list --live <repo> ..."
    exit 1
    ;;
esac
