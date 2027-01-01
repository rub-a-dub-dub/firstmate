#!/usr/bin/env bash
# Tests for fm-rework-watch.sh, the repeated-fix report.
#
# A fake gh answers like the real one: `pr view` lists no commit parents, and
# only the REST listing carries them. Nothing reaches the network.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CHECK="$ROOT/bin/fm-rework-watch.sh"
TMP_ROOT=$(fm_test_tmproot fm-rework-watch)
PR=https://github.com/example/app/pull/7
ADVICE=' - consider moving it to a stronger model'

new_home() {
  HOME_DIR="$TMP_ROOT/$1"
  mkdir -p "$HOME_DIR/state" "$HOME_DIR/config" "$HOME_DIR/bin"
  printf '{"threshold":3,"ignore_workflows":["Approval"]}\n' > "$HOME_DIR/config/rework-watch.json"
  task job-a
}

task() { printf 'kind=%s\npr=%s\n' "${2:-ship}" "${3:-$PR}" > "$HOME_DIR/state/$1.meta"; }

# github <commits> <merge-commits> <failed-runs> [<state>]
github() {
  jq -nc --argjson n "$1" --argjson m "$2" '[range($n) | {sha: "c\(.)", parents: [{}]}] + [range($m) | {sha: "m\(.)", parents: [{}, {}]}]' > "$HOME_DIR/commits"
  jq -nc --argjson n "$3" '[range($n) | {conclusion: "failure", workflowName: "CI"}]
    + [range(5) | {conclusion: "failure", workflowName: "Release approval gate"}, {conclusion: "success", workflowName: "CI"}]' > "$HOME_DIR/runs"
  printf '{"state":"%s","headRefName":"fm/job"}\n' "${4:-OPEN}" > "$HOME_DIR/view"
  cat > "$HOME_DIR/bin/gh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> '$HOME_DIR/gh.log'
case "\$1 \$2" in
  'pr view') cat '$HOME_DIR/view' ;;
  'run list') cat '$HOME_DIR/runs' ;;
  'api --paginate') cat '$HOME_DIR/commits' ;;
  *) exit 96 ;;
esac
SH
  chmod 0755 "$HOME_DIR/bin/gh"
}

check() {
  local status=0
  OUT=$(env FM_HOME="$HOME_DIR" PATH="$HOME_DIR/bin:$PATH" FM_REWORK_WATCH_NOW="${1:-1900000000}" FM_REWORK_WATCH_INTERVAL="${2:-0}" "$CHECK" 2>&1) || status=$?
  expect_code 0 "$status" "check exit"
}

says() { [ "$OUT" = "$1" ] || fail "$2: expected '$1', got '$OUT'"; }

test_follow_up_commits_are_reported_once() {
  new_home commits
  github 4 0 0
  check
  says "rework-watch: job-a has 3 follow-up commits and 0 failed CI runs on $PR$ADVICE" "three follow-ups"
  check
  says '' "already reported"
  task job-a ship "${PR%7}8"
  check
  assert_contains "$OUT" '/pull/8' "a new pull request on the same task was not reported"
  pass "three follow-up commits are reported once per task and pull request"
}

test_what_does_not_count() {
  new_home quiet
  github 1 3 0
  check
  says '' "merge commits"
  github 3 0 2
  check
  says '' "two of each"
  github 4 0 3 MERGED
  check
  says '' "a merged pull request"
  github 4 0 3
  task job-a scout
  task job-b ship https://gitlab.example.invalid/example/app/-/merge_requests/7
  printf 'kind=ship\n' > "$HOME_DIR/state/job-c.meta"
  check
  says '' "a scout, another forge, and no pull request"
  pass "merge commits, closed pull requests and other tasks do not count"
}

test_failed_runs_count_without_ignored_workflows() {
  new_home runs
  github 1 0 3
  check
  says "rework-watch: job-a has 0 follow-up commits and 3 failed CI runs on $PR$ADVICE" "three failed runs"
  pass "failed runs count, and ignored workflows do not"
}

test_settings() {
  local config
  new_home settings
  github 4 0 3
  printf '{"threshold":4}\n' > "$HOME_DIR/config/rework-watch.json"
  check
  assert_contains "$OUT" '8 failed CI runs' "the ignored workflow names do not come from the settings"
  rm "$HOME_DIR/state/.rework-watch"
  printf '{"threshold":5,"ignore_workflows":["approval"]}\n' > "$HOME_DIR/config/rework-watch.json"
  check
  says '' "a higher threshold"
  printf '{"threshold":1,"ignore_tasks":["job-a"]}\n' > "$HOME_DIR/config/rework-watch.json"
  check
  says '' "an ignored task"
  for config in nonsense '{}' '{"threshold":0}' '{"threshold":"3"}' '{"threshold":3,"ignore_tasks":"job-a"}' '{"threshold":3,"other":1}'; do
    printf '%s\n' "$config" > "$HOME_DIR/config/rework-watch.json"
    ! FM_HOME="$HOME_DIR" PATH="$HOME_DIR/bin:$PATH" "$CHECK" arm >/dev/null 2>&1 || fail "armed with $config"
  done
  check
  says 'rework-watch: config/rework-watch.json: unknown setting other' "broken settings"
  check
  says '' "broken settings are said once"
  rm "$HOME_DIR/config/rework-watch.json" "$HOME_DIR/gh.log"
  check
  says '' "no settings"
  assert_absent "$HOME_DIR/gh.log" "GitHub was asked without settings"
  ! FM_HOME="$HOME_DIR" PATH="$HOME_DIR/bin:$PATH" "$CHECK" arm >/dev/null 2>&1 || fail "armed without settings"
  pass "the threshold and both ignore lists are settings, and nothing runs without them"
}

test_failed_lookups_are_tried_again() {
  new_home lookups
  github 1 0 3
  sed -i.bak "s/^  'run list').*/  'run list') exit 1 ;;/" "$HOME_DIR/bin/gh"
  check
  says '' "unreadable runs"
  github 4 0 0
  sed -i.bak "s/^  'run list').*/  'run list') exit 1 ;;/" "$HOME_DIR/bin/gh"
  check
  says "rework-watch: job-a has 3 follow-up commits and unknown failed CI runs on $PR$ADVICE" "unreadable runs are not called zero"
  new_home lookups-commits
  github 4 0 0
  sed -i.bak "s/^  'api --paginate').*/  'api --paginate') exit 1 ;;/" "$HOME_DIR/bin/gh"
  check
  says '' "unreadable commits"
  github 4 0 0
  check
  assert_contains "$OUT" '3 follow-up commits' "a failed look was remembered as done"
  pass "a failed look says nothing and loses nothing"
}

test_carried_over_reports_are_not_repeated() {
  new_home carried
  github 4 0 0
  task job-b ship "${PR%7}9"
  printf 'fm-rework-watch-v1\nseen=job-a %s\n' "$PR" > "$HOME_DIR/state/.rework-watch"
  check
  says "rework-watch: job-b has 3 follow-up commits and 0 failed CI runs on ${PR%7}9$ADVICE" "a carried-over record"
  pass "a report carried over from another record is not repeated"
}

test_it_only_reads_and_keeps_its_interval() {
  new_home reads
  github 2 0 0
  check 1900000000 900
  check 1900000899 900
  [ "$(wc -l < "$HOME_DIR/gh.log")" -eq 3 ] || fail "GitHub was asked again within the interval"
  check 1900000900 900
  [ "$(wc -l < "$HOME_DIR/gh.log")" -eq 6 ] || fail "GitHub was not asked after the interval"
  ! grep -Eq -- '(^| )(-X|--method|-f|-F|--field|--input)( |$)' "$HOME_DIR/gh.log" || fail "gh was asked to write"
  pass "GitHub is only read, at most once per interval"
}

test_a_round_that_does_not_fit_continues() {
  new_home rounds
  github 4 0 0
  task job-b ship "${PR%7}8"
  # shellcheck disable=SC2016  # Expanded by the fake gh.
  sed -i.bak '2a\
case "$*" in "pr view 7 "*) sleep 30 ;; esac' "$HOME_DIR/bin/gh"
  # Five seconds leave two for one run, which the first task uses up.
  FM_CHECK_TIMEOUT=5 check 1900000000 900
  says '' "the slow task came first"
  FM_CHECK_TIMEOUT=5 check 1900000001 900
  assert_contains "$OUT" 'job-b has 3' "the second task was never reached"
  pass "a round that does not fit continues with the next task"
}

test_arm_and_disarm() {
  new_home arm
  github 4 0 0
  FM_HOME="$HOME_DIR" PATH="$HOME_DIR/bin:$PATH" "$CHECK" arm >/dev/null || fail "arm failed"
  assert_grep fm-custom-check-v1 "$HOME_DIR/state/rework-watch.check-trust" "the check was not registered"
  OUT=$(cd / && env -u FM_HOME PATH="$HOME_DIR/bin:$PATH" bash "$HOME_DIR/state/rework-watch.check.sh")
  assert_contains "$OUT" 'job-a has 3' "the armed check did not reach its own home"
  FM_HOME="$HOME_DIR" "$CHECK" disarm >/dev/null || fail "disarm failed"
  [ "$(ls -A "$HOME_DIR/state")" = job-a.meta ] || fail "disarm left files behind: $(ls -A "$HOME_DIR/state")"
  pass "arm registers a check for this home and disarm removes every trace"
}

fm_test_run \
  test_follow_up_commits_are_reported_once \
  test_what_does_not_count \
  test_failed_runs_count_without_ignored_workflows \
  test_settings \
  test_failed_lookups_are_tried_again \
  test_carried_over_reports_are_not_repeated \
  test_it_only_reads_and_keeps_its_interval \
  test_a_round_that_does_not_fit_continues \
  test_arm_and_disarm
