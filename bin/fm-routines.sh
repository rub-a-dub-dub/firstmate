#!/usr/bin/env bash
# Keep firstmate's recurring work: what is due, what ran, and how it went.
# See --help for the commands. docs/configuration.md "Routines" owns the
# config/routines.json schema; bin/fm_routines.py owns the schedule, the run
# records in state/routines/, and every message's wording.
#
# sweep is the watcher's private entry point, run by bin/fm-watch.sh in each
# check sweep while the list or its run records exist. Without the list it only
# records that the routines are off. With it, it works out what is due or late,
# runs at most one due check script, and queues the resulting wakes. Each queued
# wake is printed as one `check:` line, preceded by one `claimed<TAB><id>` line for each
# check script a routine runs in place of the ordinary sweep. A wake is queued
# before it is recorded as queued, so a crash can only repeat it. A sweep that
# cannot work says so in one wake per distinct error, kept in
# state/routines/sweep-error.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
export FM_HOME

usage() {
  cat <<'EOF'
Usage: fm-routines.sh list
       fm-routines.sh start <id>
       fm-routines.sh finish <id> <YYYY-MM-DD> ok|needs-you|failed   (result on standard input)

list shows each routine, its state, and any mistake in config/routines.json.
start begins the due run and prints what to do. A working routine's DM is
posted for you, and its thread is remembered.
finish records the result of the run due on that date, in plain English the
owner can read. Every wake and start print the command with the date filled in.
A run that already ended takes no other result. The result is posted in the
run's thread; a quiet routine posts only when the result is needs-you or the
owner was already told it was late.
Work that will not be done is recorded as failed, with the reason; that is the
one result a due run takes without start.
Repeating any of them changes nothing and posts nothing.
EOF
}

routines() { python3 -B "$SCRIPT_DIR/fm_routines.py" "$@"; }

load_libraries() {
  # shellcheck source=bin/fm-pr-lib.sh
  . "$SCRIPT_DIR/fm-pr-lib.sh"
  # shellcheck source=bin/fm-check-lib.sh
  . "$SCRIPT_DIR/fm-check-lib.sh"
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$SCRIPT_DIR/fm-timeout-lib.sh"
}

queue_wake() {  # <key> <payload>
  local result=0
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
  fm_wake_queued_carries_locked check "$1" "$2" || fm_wake_append_locked check "$1" "$2" || result=1
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return "$result"
}

sweep_failed() {  # <error>
  local marker="$STATE/routines/sweep-error" line
  line="check: routines-error: $(printf '%s\n' "$1" | sed -n '1p')"
  [ "$(cat "$marker" 2>/dev/null)" != "$line" ] || exit 0
  queue_wake routines-error "$line" || exit 1
  mkdir -p "$STATE/routines" && printf '%s\n' "$line" > "$marker"
  printf '%s\n' "$line"
  exit 0
}

run_due_check() {  # <routine-id> <day> <check-id>
  local output='' status=unavailable
  if fm_custom_check_snapshot_prepare "$STATE" "$3"; then
    output=$(fm_run_timed "${FM_CHECK_TIMEOUT:-30}" bash "$FM_CUSTOM_CHECK_SNAPSHOT" 2>/dev/null </dev/null)
    status=$?
    ! fm_timed_out "$status" || status=timeout
  fi
  fm_custom_check_snapshot_cleanup
  printf '%s' "$output" | routines checked "$1" "$2" "$status"
}

sweep() {
  local plan wakes error key payload id day check keys=()
  if [ ! -e "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/routines.json" ]; then
    [ ! -e "$STATE/routines/runs.json" ] || routines tick
    return
  fi
  load_libraries
  trap 'fm_custom_check_snapshot_cleanup' EXIT
  trap 'exit 143' HUP INT TERM
  error=$(mktemp "$STATE/.fm-routines-error.XXXXXX") || exit 1
  # shellcheck disable=SC2064  # the path is fixed now
  trap "fm_custom_check_snapshot_cleanup; rm -f -- '$error'" EXIT
  plan=$(routines tick 2>"$error") || sweep_failed "$(tail -n 1 "$error")"
  while IFS=$'\t' read -r key payload; do
    [ "$key" != claimed ] || printf 'claimed\t%s\n' "$payload"
  done <<< "$plan"
  while IFS=$'\t' read -r key id day check; do
    [ "$key" = check ] || continue
    run_due_check "$id" "$day" "$check" 2>"$error" || sweep_failed "$(tail -n 1 "$error")"
  done <<< "$plan"
  wakes=$(routines wakes 2>"$error") || sweep_failed "$(tail -n 1 "$error")"
  while IFS=$'\t' read -r key payload; do
    [ -n "$key" ] || continue
    queue_wake "$key" "$payload" || exit 1
    keys+=("$key")
    printf '%s\n' "$payload"
  done <<< "$wakes"
  [ "${#keys[@]}" -eq 0 ] || routines woken "${keys[@]}" 2>"$error" || sweep_failed "$(tail -n 1 "$error")"
  rm -f -- "$STATE/routines/sweep-error"
}

case "${1:-}:$#" in
  -h:*|--help:*) usage ;;
  list:1) routines list ;;
  start:2) routines start "$2" ;;
  finish:4)
    case "$4" in
      ok|needs-you|failed) routines finish "$2" "$3" "$4" ;;
      *) usage >&2; exit 2 ;;
    esac
    ;;
  sweep:1) sweep ;;
  *) usage >&2; exit 2 ;;
esac
