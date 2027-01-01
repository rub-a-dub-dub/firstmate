#!/usr/bin/env bash
# fm-ci-watch.sh - wake firstmate when a watched GitHub Actions run fails, or
# when a run that should happen regularly does not.
#
# Usage:
#   fm-ci-watch.sh [check]
#   fm-ci-watch.sh arm
#   fm-ci-watch.sh disarm
#   fm-ci-watch.sh --help
#
# What to watch is read from config/ci-watch.json; docs/configuration.md
# ("CI run watch") owns that schema and what counts as a failed run. Without the
# file `check` does nothing and `arm` refuses. GitHub is only ever read.
#
# `arm` writes and registers state/ci-watch.check.sh, so the watcher runs `check`
# on its normal cadence and turns its one line into a `check:` wake. `disarm`
# removes that and the record.
#
# `check` prints one line when there is something new, and nothing otherwise:
#   - each failed run it reads, once;
#   - a missing regular run once a day while it stays missing;
#   - a watch GitHub gave no complete answer for in a long time, once a day;
#   - a watch with too many new runs to read all of them, once for that look.
# A missing run is judged only after a complete answer, so an outage is reported
# as an outage.
# On the first look at a watch, runs that finished more than a day earlier are
# left alone, and the two waiting times start from that look.
#
# Each event of a watch is one request for the newest 100 finished runs, whatever
# their workflow; the named workflows are picked from the answer. When those 100
# do not reach back to the last complete look (a day back on the first one), the
# line says so, older runs stay unchecked, and the wait for a missing run starts
# again.
# GitHub lists runs by when they were created. So a run that started before the
# newest 100 finished runs, such as a slow or re-run one in a busy repository, can
# be missed without a message. Setting `branch` makes this less likely.
#
# GitHub is asked at most every FM_CI_WATCH_INTERVAL seconds (default 600, 0 asks
# every time). A whole look is bounded to 20 seconds, or less when
# FM_CHECK_TIMEOUT leaves less. The watches looked at longest ago go first, so
# one slow repository cannot keep the others from being read.
#
# The record state/.ci-watch.json holds the reported run ids (`seen`) and each
# watch's times. It is written after the line is printed, so a failed write
# repeats a report instead of losing one. Findings that do not fit in the line
# stay unrecorded and come with the next look.
set -u
export LC_ALL=C GH_PROMPT_DISABLED=1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/ci-watch.json"
RECORD="$STATE/.ci-watch.json"
PROBLEM="$STATE/.ci-watch.problem"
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
  fm-ci-watch.sh [check]   report new failed or missing CI runs (silent otherwise)
  fm-ci-watch.sh arm       write and register state/ci-watch.check.sh
  fm-ci-watch.sh disarm    remove the check, its trust binding, and the record
  fm-ci-watch.sh --help    print this help

What to watch is read from config/ci-watch.json (local, gitignored).
See docs/configuration.md for the schema and docs/examples/ci-watch.json for a starting point.
USAGE
}

# Print what keeps this check from working, or nothing.
setup_problem() {
  local tool found
  for tool in jq gh; do
    command -v "$tool" >/dev/null 2>&1 || { printf '%s is not on PATH\n' "$tool"; return; }
  done
  found=$(jq -rs '
    def words($p): type == "array" and length > 0 and all(.[]; type == "string" and test($p));
    def hours: type == "number" and . > 0;
    def problem:
      if type != "object" then "every watch must be an object"
      elif (.name | type) != "string" or (.name | test("^[A-Za-z0-9._-]+$") | not) then "every watch needs a name of letters, digits, dot, underscore, and dash"
      elif (.repo | type) != "string" or (.repo | test("^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$") | not) then "watch \(.name): repo must be owner/repo"
      elif has("branch") and ((.branch | type) != "string" or (.branch | test("^[A-Za-z0-9._/-]+$") | not)) then "watch \(.name): branch must be a plain branch name"
      elif has("workflows") and (.workflows | words("^[A-Za-z0-9._-]+$") | not) then "watch \(.name): workflows must list workflow file names, such as ci.yml"
      elif has("events") and (.events | words("^[a-z_]+$") | not) then "watch \(.name): events must list GitHub event names"
      elif has("max_gap_hours") and (.max_gap_hours | hours | not) then "watch \(.name): max_gap_hours must be a number above 0"
      elif (keys - ["name", "repo", "branch", "workflows", "events", "max_gap_hours"] | length) > 0 then "watch \(.name): unknown setting \(keys - ["name", "repo", "branch", "workflows", "events", "max_gap_hours"] | .[0])"
      else empty end;
    if length != 1 or (.[0] | type) != "object" then "the top level must be one object"
    else .[0]
      | if (.watches | type) != "array" or (.watches | length) == 0 then "watches must list at least one watch"
        elif (keys - ["watches"] | length) > 0 then "unknown setting \(keys - ["watches"] | .[0])"
        else ([.watches[] | problem][0]
          // (if (.watches | map(.name) | unique | length) != (.watches | length) then "watch names must be unique" else "" end))
        end
    end' "$CONFIG" 2>/dev/null) || found='not valid JSON'
  [ -z "$found" ] || printf 'config/ci-watch.json: %s\n' "$found"
}

# One line per watch, longest-unread first: name, then one API path per event.
# shellcheck disable=SC2016  # jq variables.
REQUESTS='
  ($state[0].watches // {}) as $known
  | .watches | sort_by($known[.name].tried // 0)[]
  | . as $w
  | [.name] + [
      (.events // ["push"] | unique)[] as $event
      | "repos/\($w.repo)/actions/runs?event=\($event)&status=completed&per_page=100"
        + (if $w.branch then "&branch=\($w.branch)" else "" end)
    ]
  | join(" ")'

# Turn the answers into {line, record}.
# shellcheck disable=SC2016  # jq variables.
JUDGE='
  def flat: tostring | gsub("[[:cntrl:][:space:]]+"; " ");
  def clean: flat | .[0:80];
  def failed: if .event == "schedule" then .conclusion != "success"
    else .conclusion | IN("failure", "timed_out", "startup_failure") end;
  $config[0] as $c
  | ($state[0] // {}) as $old
  | ($old.seen // []) as $seen
  | (reduce $answers[] as $a ({}; .[$a.name] = $a)) as $got
  | [ $c.watches[]
      | . as $w
      | $got[.name] as $a
      | ({since: ($now - 86400), read: $now, last: $now} + ($old.watches[.name] // {})) as $was
      | ([$a.pages[]?[]
          | select($w.workflows == null or (.path | split("@")[0] | split("/")[-1] | IN($w.workflows[])))
          | .at = (.updated_at | fromdateiso8601)] | unique_by(.id)) as $runs
      | ($a.complete // false) as $read
      | ($read and any($a.pages[]; length == 100
          and (map(.created_at | fromdateiso8601) | min) > ($old.watches[$w.name].read // ($now - 86400)))) as $many
      | {
          name,
          record: ($was
            | if $a then .tried = $now else . end
            | if $read then .read = $now | del(.unread_told) else . end
            | .last = (if $many then $now else [.last, $runs[].at] | max end)
            | if $w.max_gap_hours and $now - .last <= $w.max_gap_hours * 3600 then del(.gap_told) else . end)
        }
      | .record as $r
      | .items = [
          (select($many)
            | {many: true, text: "\($w.name): too many runs to read all of them, so older ones were not checked"}),
          ($runs[]
            | select(.at >= $r.since and (.id | IN($seen[]) | not))
            | select(failed)
            | {id, text: "\($w.name): \(.name // "workflow" | clean) run on \(.head_branch | clean) finished: \(.conclusion | clean) - \(.display_title // "" | clean) \(.html_url | flat)"}),
          (select($read and $w.max_gap_hours and $now - $r.last > $w.max_gap_hours * 3600 and $now - ($r.gap_told // 0) > 86400)
            | {told: "gap_told", text: "\($w.name): no finished run for over \($w.max_gap_hours) hours"}),
          (select($now - $r.read > 86400 and $now - ($r.unread_told // 0) > 86400)
            | {told: "unread_told", text: "\($w.name): GitHub could not be read for over 24 hours"})
          | .watch = $w.name
        ]
    ] as $watches
  | (reduce ($watches[].items[]) as $i ({kept: [], ids: [], size: 0};
      if $i.id and (.ids | index($i.id)) then .
      elif ($i.many | not) and .size > 0 and .size + ($i.text | length) > 900 then .size = 9999
      else .kept += [$i] | .ids += [$i.id // empty] | .size += ($i.text | length) end)) as $take
  | {
      line: ($take.kept | map(.text) | join("; ")),
      record: {
        schema: "fm-ci-watch-v1",
        checked: $now,
        seen: (($seen + $take.ids) | .[-2000:]),
        watches: (reduce $take.kept[] as $i
          (($watches | map({(.name): .record}) | add);
           if $i.told then .[$i.watch][$i.told] = $now else . end))
      }
    }'

action_check() {
  local now interval problem budget deadline work state answers name paths path left complete result line checked
  [ -f "$CONFIG" ] && [ -d "$STATE" ] || return 0
  problem=$(setup_problem)
  if [ -n "$problem" ]; then
    fm_check_problem "$PROBLEM" ci-watch "$problem"
    return 0
  fi

  now=${FM_CI_WATCH_NOW:-$(date +%s)}
  interval=${FM_CI_WATCH_INTERVAL:-600}
  case "$interval" in *[!0-9]*) interval=600 ;; esac
  # A record that cannot be read is treated as no record.
  state=$(jq -ce 'select(type == "object" and .schema == "fm-ci-watch-v1")' "$RECORD" 2>/dev/null) || state='{}'
  checked=$(jq -r '.checked // 0' <<< "$state")
  [ "$now" -lt "$checked" ] || [ $((now - checked)) -ge "$interval" ] || return 0

  budget=${FM_CHECK_TIMEOUT:-30}
  case "$budget" in ''|*[!0-9]*) budget=30 ;; esac
  budget=$((budget - 3))
  [ "$budget" -le 20 ] || budget=20
  deadline=$(($(date +%s) + budget))

  work=$(mktemp -d "${TMPDIR:-/tmp}/fm-ci-watch.XXXXXX") || return 1
  # shellcheck disable=SC2064  # The path must be fixed now.
  trap "rm -rf -- $(printf '%q' "$work")" EXIT
  printf '%s\n' "$state" > "$work/state"
  answers="$work/answers"
  : > "$answers"
  while read -r name paths; do
    [ "$(date +%s)" -lt "$deadline" ] || break
    complete=true
    : > "$work/pages"
    for path in $paths; do
      left=$((deadline - $(date +%s)))
      [ "$left" -ge 1 ] || { complete=false; break; }
      [ "$left" -le "$CALL_SECS" ] || left=$CALL_SECS
      # An answer counts only when it is a run list, never an error document.
      if ! fm_run_timed "$left" gh api "$path" > "$work/answer" 2>/dev/null </dev/null \
        || ! jq -ce '.workflow_runs | arrays' "$work/answer" >> "$work/pages" 2>/dev/null; then
        complete=false
      fi
    done
    jq -cs --arg name "$name" --argjson complete "$complete" \
      '{name: $name, complete: $complete, pages: .}' "$work/pages" >> "$answers"
  done < <(jq -r --slurpfile state "$work/state" "$REQUESTS" "$CONFIG")

  result=$(jq -nc --argjson now "$now" --slurpfile config "$CONFIG" --slurpfile state "$work/state" \
    --slurpfile answers "$answers" "$JUDGE" 2>/dev/null)
  if [ -z "$result" ]; then
    fm_check_problem "$PROBLEM" ci-watch "GitHub's answer or the record could not be understood"
    return 0
  fi
  fm_check_problem "$PROBLEM" ci-watch ''
  line=$(jq -r '.line' <<< "$result")
  [ -z "$line" ] || printf 'ci-watch: %s\n' "$line"
  jq -c '.record' <<< "$result" | fm_check_record_write "$RECORD"
}

action_arm() {
  local problem
  if [ ! -f "$CONFIG" ]; then
    printf 'fm-ci-watch: nothing to watch: no %s\n' "$CONFIG" >&2
    return 1
  fi
  problem=$(setup_problem)
  if [ -n "$problem" ]; then
    printf 'fm-ci-watch: %s\n' "$problem" >&2
    return 1
  fi
  fm_check_arm "$STATE" "$FM_HOME" ci-watch "$SCRIPT_DIR/fm-ci-watch.sh"
}

case "${1:-check}" in
  check) action_check ;;
  arm) action_arm ;;
  disarm) fm_check_disarm "$STATE" ci-watch "$RECORD" "$PROBLEM" ;;
  -h|--help) usage ;;
  *)
    printf 'fm-ci-watch: unknown action: %s\n' "$1" >&2
    usage >&2
    exit 2
    ;;
esac
