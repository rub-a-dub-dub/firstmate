#!/usr/bin/env bash
# fm-rework-watch.sh - wake firstmate when a worker keeps fixing the same pull
# request, so the task can move to a stronger model.
#
# Usage:
#   fm-rework-watch.sh [check]
#   fm-rework-watch.sh arm
#   fm-rework-watch.sh disarm
#   fm-rework-watch.sh --help
#
# The settings are in config/rework-watch.json; docs/configuration.md ("Rework
# watch") owns that schema. Without the file `check` does nothing and `arm`
# refuses. GitHub is only ever read, and no task is changed.
#
# `check` looks at every ship task record (state/<id>.meta) that has a github.com
# pull request which is still open, and counts two things:
#   - commits made after the pull request was opened, without merge commits. The
#     author date decides, so a rebase does not turn earlier commits into fixes;
#   - commits with a failed CI run on the pull request's branch, among its latest
#     50 runs and without the workflows the settings ignore.
# When either count reaches the threshold, the task and that pull request are
# reported once.
#
# `arm` writes and registers state/rework-watch.check.sh, so the watcher runs
# `check` on its normal cadence and turns its one line into a `check:` wake.
# `disarm` removes that and the record.
#
# A full round is made at most every FM_REWORK_WATCH_INTERVAL seconds (default
# 900, 0 looks every time). One run is bounded to 20 seconds, or less when
# FM_CHECK_TIMEOUT leaves less. Tasks are looked at in order of their id, and a
# round that does not fit continues at the next run with the task after the last
# one looked at, or with the one the time limit cut short.
#
# The record state/.rework-watch holds one `seen=<task> <pull request URL>` line
# per report. It is written after the line is printed, so a failed write repeats
# a report instead of losing one.
set -u
export LC_ALL=C GH_PROMPT_DISABLED=1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/rework-watch.json"
RECORD="$STATE/.rework-watch"
PROBLEM="$STATE/.rework-watch.problem"
SCHEMA=fm-rework-watch-v1
CALL_SECS=10

# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-check-lib.sh
. "$SCRIPT_DIR/fm-check-lib.sh"
# shellcheck source=bin/fm-check-arm-lib.sh
. "$SCRIPT_DIR/fm-check-arm-lib.sh"

usage() {
  cat <<'USAGE'
Usage:
  fm-rework-watch.sh [check]   report tasks whose pull request keeps being fixed (silent otherwise)
  fm-rework-watch.sh arm       write and register state/rework-watch.check.sh
  fm-rework-watch.sh disarm    remove the check, its trust binding, and the record
  fm-rework-watch.sh --help    print this help

The settings are read from config/rework-watch.json (local, gitignored).
See docs/configuration.md for the schema and docs/examples/rework-watch.json for a starting point.
USAGE
}

# Print what keeps this check from working, or nothing.
setup_problem() {
  local tool found
  for tool in jq gh; do
    command -v "$tool" >/dev/null 2>&1 || { printf '%s is not on PATH\n' "$tool"; return; }
  done
  found=$(jq -rs '
    def names: type == "array" and all(.[]; type == "string" and length > 0);
    if length != 1 or (.[0] | type) != "object" then "the top level must be one object"
    else .[0]
      | if (.threshold | type) != "number" or .threshold < 1 or .threshold != (.threshold | floor) then "threshold must be a whole number of 1 or more"
        elif has("ignore_workflows") and (.ignore_workflows | names | not) then "ignore_workflows must be a list of names"
        elif (keys - ["threshold", "ignore_workflows"] | length) > 0 then "unknown setting \(keys - ["threshold", "ignore_workflows"] | .[0])"
        else "" end
    end' "$CONFIG" 2>/dev/null) || found='not valid JSON'
  [ -z "$found" ] || printf 'config/rework-watch.json: %s\n' "$found"
}

DEADLINE=0
read_github() {
  local left=$((DEADLINE - $(date +%s)))
  [ "$left" -ge 1 ] || return 1
  [ "$left" -le "$CALL_SECS" ] || left=$CALL_SECS
  fm_run_timed "$left" gh "$@" 2>/dev/null </dev/null
}

FOUND=
# Set FOUND to the report for one task, or to nothing.
look() {
  local task=$1 pr=$2 threshold=$3 repo number view branch opened commits fixes runs failures
  FOUND=
  repo=${pr#https://github.com/}
  number=${repo##*/}
  repo=${repo%/pull/*}
  view=$(read_github pr view "$number" --repo "$repo" --json headRefName,state,createdAt) || return 0
  branch=$(jq -r 'select(.state == "OPEN") | .headRefName' <<< "$view" 2>/dev/null)
  opened=$(jq -r '.createdAt // empty' <<< "$view" 2>/dev/null)
  [ -n "$branch" ] && [ -n "$opened" ] || return 0
  # `gh pr view` leaves out a commit's parents; the REST listing has them.
  commits=$(read_github api --paginate "repos/$repo/pulls/$number/commits?per_page=100") || return 0
  fixes=$(jq -s --arg opened "$opened" '($opened | fromdateiso8601) as $opened
    | add | map(select((.parents | length) < 2 and (.commit.author.date | fromdateiso8601) > $opened)) | length' <<< "$commits" 2>/dev/null)
  [ -n "$fixes" ] || return 0
  failures=unknown
  if runs=$(read_github run list --repo "$repo" --branch "$branch" --limit 50 --json conclusion,headSha,workflowName); then
    failures=$(jq --slurpfile config "$CONFIG" '
      ($config[0].ignore_workflows // [] | map(ascii_downcase)) as $ignore
      | map(select(.conclusion == "failure")
          | select((.workflowName | ascii_downcase) as $name | any($ignore[]; . as $part | $name | contains($part)) | not)
          | .headSha)
      | unique | length' <<< "$runs" 2>/dev/null) || failures=unknown
  fi
  if [ "$fixes" -ge "$threshold" ] || { [ "$failures" != unknown ] && [ "$failures" -ge "$threshold" ]; }; then
    FOUND="$task has $fixes follow-up commits and $failures commits with failed CI on $pr"
  fi
}

action_check() {
  local now interval problem budget epoch=0 cursor='' seen='' meta task pr tasks='' line='' threshold last finished=1
  [ -f "$CONFIG" ] && [ -d "$STATE" ] || return 0
  problem=$(setup_problem)
  fm_check_problem "$PROBLEM" rework-watch "$problem"
  [ -z "$problem" ] || return 0

  now=${FM_REWORK_WATCH_NOW:-$(date +%s)}
  interval=${FM_REWORK_WATCH_INTERVAL:-900}
  case "$interval" in *[!0-9]*) interval=900 ;; esac
  if [ "$(head -n 1 "$RECORD" 2>/dev/null)" = "$SCHEMA" ]; then
    epoch=$(sed -n 's/^epoch=\([0-9][0-9]*\)$/\1/p' "$RECORD" | tail -n 1)
    cursor=$(sed -n 's/^cursor=//p' "$RECORD" | tail -n 1)
    seen=$(sed -n 's/^seen=//p' "$RECORD" | tail -n 1000)
  fi
  [ "$now" -lt "${epoch:-0}" ] || [ $((now - ${epoch:-0})) -ge "$interval" ] || return 0

  budget=${FM_CHECK_TIMEOUT:-30}
  case "$budget" in ''|*[!0-9]*) budget=30 ;; esac
  budget=$((budget - 3))
  [ "$budget" -le 20 ] || budget=20
  DEADLINE=$(($(date +%s) + budget))
  threshold=$(jq -r '.threshold' "$CONFIG")

  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] || continue
    task=${meta##*/}
    task=${task%.meta}
    grep -qx 'kind=ship' "$meta" || continue
    pr=$(sed -n 's/^pr=//p' "$meta" | tail -n 1)
    [[ "$pr" =~ ^https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/pull/[0-9]+$ ]] || continue
    ! grep -qxF -- "$task $pr" <<< "$seen" || continue
    [ -z "$cursor" ] || [[ "$task" > "$cursor" ]] || continue
    tasks="$tasks$task $pr"$'\n'
  done

  last=$cursor
  while read -r task pr; do
    [ -n "$task" ] || continue
    if [ "$(date +%s)" -ge "$DEADLINE" ] || [ "${#line}" -gt 700 ]; then
      finished=0
      break
    fi
    look "$task" "$pr" "$threshold"
    if [ -z "$FOUND" ] && [ "$last" != "$cursor" ] && [ "$(date +%s)" -ge "$DEADLINE" ]; then
      finished=0
      break
    fi
    last=$task
    [ -n "$FOUND" ] || continue
    line="${line:+$line; }$FOUND"
    seen="${seen:+$seen$'\n'}$task $pr"
  done <<< "$(sort <<< "$tasks")"

  [ -z "$line" ] || printf 'rework-watch: %s - consider moving it to a stronger model\n' "$line"
  {
    printf '%s\n' "$SCHEMA"
    if [ "$finished" = 1 ]; then
      printf 'epoch=%s\n' "$now"
    else
      printf 'cursor=%s\n' "$last"
    fi
    [ -z "$seen" ] || printf 'seen=%s\n' "${seen//$'\n'/$'\n'seen=}"
  } | fm_check_record_write "$RECORD"
}

action_arm() {
  local problem
  if [ ! -f "$CONFIG" ]; then
    printf 'fm-rework-watch: no settings at %s\n' "$CONFIG" >&2
    return 1
  fi
  problem=$(setup_problem)
  if [ -n "$problem" ]; then
    printf 'fm-rework-watch: %s\n' "$problem" >&2
    return 1
  fi
  fm_check_arm "$STATE" "$FM_HOME" rework-watch "$SCRIPT_DIR/fm-rework-watch.sh"
}

case "${1:-check}" in
  check) action_check ;;
  arm) action_arm ;;
  disarm) fm_check_disarm "$STATE" rework-watch "$RECORD" "$PROBLEM" ;;
  -h|--help) usage ;;
  *)
    printf 'fm-rework-watch: unknown action: %s\n' "$1" >&2
    usage >&2
    exit 2
    ;;
esac
