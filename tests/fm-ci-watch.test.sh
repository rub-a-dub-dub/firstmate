#!/usr/bin/env bash
# Tests for fm-ci-watch.sh, the failed and missing CI run report.
#
# A fake gh answers with files shaped like GitHub's own run listing, chosen by
# event, and logs every call. Nothing reaches the network.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CHECK="$ROOT/bin/fm-ci-watch.sh"
TMP_ROOT=$(fm_test_tmproot fm-ci-watch)
NOW=1900000000
HOUR=3600

NIGHTLY='{"name":"nightly","repo":"example/app","workflows":["ci.yml"],"events":["schedule"],"max_gap_hours":30}'
MAIN='{"name":"main","repo":"example/library","branch":"main"}'

# new_home <name> <watch>...: sets HOME_DIR, and a gh that knows no runs.
new_home() {
  HOME_DIR="$TMP_ROOT/$1"
  shift
  mkdir -p "$HOME_DIR/state" "$HOME_DIR/config" "$HOME_DIR/bin" "$HOME_DIR/answers"
  (IFS=,; printf '{"watches":[%s]}\n' "$*") > "$HOME_DIR/config/ci-watch.json"
  cat > "$HOME_DIR/bin/gh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> '$HOME_DIR/gh.log'
[ "\$1" = api ] && [ "\$#" -eq 2 ] || exit 96
repo=\${2#repos/}; repo=\${repo%%/actions/*}; event=\${2#*event=}; event=\${event%%&*}
file='$HOME_DIR/answers'/\${repo##*/}-\$event
[ ! -e "\$file.down" ] || { echo '{"message":"Server Error"}'; exit 1; }
[ -e "\$file" ] && cat "\$file" || echo '{"total_count":0,"workflow_runs":[]}'
SH
  chmod 0755 "$HOME_DIR/bin/gh"
}

# run <id> <event> <conclusion> <finished-epoch> [<workflow> [<title>]]
run() {
  jq -nc --argjson id "$1" --arg event "$2" --arg result "$3" --argjson at "$4" --arg name "${5:-CI}" --arg title "${6:-a change}" '
    {id: $id, name: $name, path: ".github/workflows/ci.yml", event: $event, status: "completed", conclusion: $result, head_branch: "main",
     display_title: $title, created_at: ($at - 300 | todateiso8601), updated_at: ($at | todateiso8601), html_url: "https://example.invalid/runs/\($id)"}'
}

# answer <repo-name> <event> <run>...
answer() {
  local file="$HOME_DIR/answers/$1-$2"
  shift 2
  printf '%s\n' "$@" | jq -s '{total_count: length, workflow_runs: .}' > "$file"
}

# check <epoch>: one look at that time; the report is left in OUT.
check() {
  local status=0
  OUT=$(env FM_HOME="$HOME_DIR" PATH="$HOME_DIR/bin:$PATH" FM_CI_WATCH_NOW="$1" FM_CI_WATCH_INTERVAL="${2:-0}" "$CHECK" 2>&1) || status=$?
  expect_code 0 "$status" "check exit"
}

says() { [ "$OUT" = "$1" ] || fail "$2: expected '$1', got '$OUT'"; }

test_a_failed_run_is_reported_once() {
  new_home failed "$MAIN"
  answer library push "$(run 1 push failure "$NOW" Release $'two\nlines')"
  check "$NOW"
  says 'ci-watch: main: Release run on main finished: failure - two lines https://example.invalid/runs/1' "first failed run"
  answer library push "$(run 2 push timed_out "$NOW" Audit)" "$(run 1 push failure "$NOW" Release)"
  check $((NOW + HOUR))
  says 'ci-watch: main: Audit run on main finished: timed_out - a change https://example.invalid/runs/2' "second failed run"
  check $((NOW + 2 * HOUR))
  says '' "both already reported"
  assert_grep 'repos/example/library/actions/runs?event=push&status=completed&per_page=100&branch=main' "$HOME_DIR/gh.log" "the wrong runs were asked for"
  pass "each failed run on a branch is reported once"
}

test_passing_and_cancelled_runs_are_quiet() {
  new_home quiet "$MAIN"
  answer library push "$(run 1 push cancelled "$NOW")" "$(run 2 push success "$NOW")" "$(run 3 push skipped "$NOW")"
  check "$NOW"
  says '' "passing, cancelled and skipped runs"
  pass "passing, cancelled and skipped runs are not failures"
}

test_scheduled_runs() {
  new_home nightly "$NIGHTLY"
  answer app schedule "$(run 1 schedule success $((NOW - HOUR)))" "$(run 2 schedule cancelled "$NOW")"
  check "$NOW"
  says 'ci-watch: nightly: CI run on main finished: cancelled - a change https://example.invalid/runs/2' "nightly report"
  check $((NOW + HOUR))
  says '' "already reported"
  pass "a scheduled run that did not pass is reported once"
}

test_a_missing_run_is_reported_daily() {
  local late='ci-watch: nightly: no finished run for over 30 hours'
  new_home missing "$NIGHTLY"
  check "$NOW"
  says '' "first look"
  check $((NOW + 29 * HOUR))
  says '' "29 hours"
  check $((NOW + 31 * HOUR))
  says "$late" "31 hours"
  check $((NOW + 32 * HOUR))
  says '' "said already"
  check $((NOW + 56 * HOUR))
  says "$late" "a day later"
  answer app schedule "$(run 4 schedule success $((NOW + 57 * HOUR)))"
  check $((NOW + 58 * HOUR))
  says '' "the nightly run came back"
  check $((NOW + 88 * HOUR))
  says "$late" "missing again"
  pass "a missing regular run is reported, then once a day"
}

test_an_unreadable_github_is_reported() {
  local blind='ci-watch: nightly: GitHub could not be read for over 24 hours'
  new_home blind "$NIGHTLY" "$MAIN"
  check "$NOW"
  : > "$HOME_DIR/answers/app-schedule.down"
  check $((NOW + 24 * HOUR))
  says '' "24 hours"
  check $((NOW + 40 * HOUR))
  says "$blind" "an outage is not a missing run, and only the unreadable watch is named"
  check $((NOW + 41 * HOUR))
  says '' "said already"
  check $((NOW + 65 * HOUR))
  says "$blind" "a day later"
  rm "$HOME_DIR/answers/app-schedule.down"
  answer app schedule "$(run 1 schedule failure $((NOW + 50 * HOUR)))"
  check $((NOW + 66 * HOUR))
  says 'ci-watch: nightly: CI run on main finished: failure - a change https://example.invalid/runs/1' "a failure during the outage"
  pass "a long outage is said once a day, and nothing that failed in it is lost"
}

test_an_error_document_is_not_an_answer() {
  new_home document "$MAIN"
  check "$NOW"
  printf '{"message":"Not Found"}\n' > "$HOME_DIR/answers/library-push"
  check $((NOW + 25 * HOUR))
  says 'ci-watch: main: GitHub could not be read for over 24 hours' "an answer without runs"
  pass "an answer that is no run list does not count as read"
}

test_old_failures_are_left_alone() {
  new_home old "$MAIN"
  answer library push "$(run 1 push failure $((NOW - 25 * HOUR)))" "$(run 2 push failure $((NOW - 23 * HOUR)))"
  check "$NOW"
  assert_contains "$OUT" 'runs/2' "a failure from the last day was left out"
  assert_not_contains "$OUT" 'runs/1' "an old failure was reported on the first look"
  printf '{"schema":"fm-ci-watch-v1","seen":[2]}\n' > "$HOME_DIR/state/.ci-watch.json"
  check "$NOW"
  says '' "a record that holds only carried-over run ids"
  pass "failures from before the watch, or carried over from another record, are not reported"
}

test_what_does_not_fit_comes_next() {
  local i runs=() seen='' round
  new_home many "$MAIN"
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do runs+=("$(run $((100 + i)) push failure "$NOW" Release "$(printf 'x%.0s' {1..80})")"); done
  answer library push "${runs[@]}"
  for round in 1 2 3; do
    check $((NOW + round))
    [ "${#OUT}" -le 1100 ] || fail "the line is ${#OUT} characters long"
    seen="$seen$OUT"
  done
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
    [ "$(grep -o "runs/$((100 + i))" <<< "$seen" | wc -l)" -eq 1 ] || fail "run $((100 + i)) was not reported exactly once"
  done
  pass "a long list is spread over several looks without losing any"
}

# full_page <repo-name> <event> <newest-finished-epoch> [<failed-id>]: 100 runs of
# other.yml with ids 1200 down to 1101, a minute apart.
full_page() {
  jq -n --arg event "$2" --argjson at "$3" --argjson failed "${4:-0}" '
    {total_count: 250, workflow_runs: [range(100) | ($at - . * 60) as $at | (1200 - .) as $id
      | {id: $id, name: "Other", path: ".github/workflows/other.yml", event: $event, status: "completed",
         conclusion: (if $id == $failed then "failure" else "success" end), head_branch: "main", display_title: "a change",
         created_at: ($at - 300 | todateiso8601), updated_at: ($at | todateiso8601), html_url: "https://example.invalid/runs/\($id)"}]}' \
    > "$HOME_DIR/answers/$1-$2"
}

test_too_many_runs_are_said_once() {
  local later=$((NOW + 20 * HOUR)) many='too many runs to read all of them, so older ones were not checked'
  new_home pause "$MAIN"
  check "$NOW"
  full_page library push $later 1150
  check $later
  says "ci-watch: main: $many; main: Other run on main finished: failure - a change https://example.invalid/runs/1150" "a full page after a pause"
  check $((later + HOUR))
  says '' "said already"
  # These 100 runs took 99 minutes, so they reach back to a look an hour before.
  full_page library push $((later + 2 * HOUR))
  check $((later + 2 * HOUR))
  says '' "a full page that reaches back to the last look"
  pass "more runs than one look can read are said once"
}

test_too_many_runs_restart_the_missing_run_wait() {
  new_home unsure "$NIGHTLY"
  check "$NOW"
  full_page app schedule $((NOW + 40 * HOUR))
  check $((NOW + 40 * HOUR))
  says 'ci-watch: nightly: too many runs to read all of them, so older ones were not checked' "a nightly run that may be among the unread ones"
  check $((NOW + 69 * HOUR))
  says '' "29 hours later"
  check $((NOW + 71 * HOUR))
  says 'ci-watch: nightly: no finished run for over 30 hours' "31 hours later"
  pass "a run that may be among the unread ones is not called missing"
}

test_only_named_workflows_count() {
  new_home workflows '{"name":"main","repo":"example/library","workflows":["release.yml","audit.yml"]}'
  answer library push \
    "$(run 1 push failure "$NOW" Release | jq -c '.path = ".github/workflows/release.yml"')" \
    "$(run 2 push failure "$NOW" Audit | jq -c '.path = ".github/workflows/audit.yml@main"')" \
    "$(run 3 push failure "$NOW" Other | jq -c '.path = ".github/workflows/pre-release.yml"')"
  check "$NOW"
  assert_contains "$OUT" 'runs/1' "a named workflow was left out"
  assert_contains "$OUT" 'runs/2' "a named workflow with a ref in its path was left out"
  assert_not_contains "$OUT" 'runs/3' "another workflow was reported"
  [ "$(wc -l < "$HOME_DIR/gh.log")" -eq 1 ] || fail "one event took more than one request"
  pass "only the named workflows are reported, with one request for the event"
}

test_a_long_link_is_whole() {
  local link=https://github.com/example-organization/customer-facing-website-with-a-long-name/actions/runs/53123627845
  new_home link "$MAIN"
  answer library push "$(run 1 push failure "$NOW" | jq -c --arg link "$link" '.html_url = $link')"
  check "$NOW"
  [ "${OUT##* }" = "$link" ] || fail "the link was changed: $OUT"
  pass "a long link to a run is not cut"
}

test_github_is_asked_at_most_every_interval() {
  new_home interval "$NIGHTLY"
  check "$NOW" 600
  check $((NOW + 599)) 600
  [ "$(wc -l < "$HOME_DIR/gh.log")" -eq 1 ] || fail "GitHub was asked again within the interval"
  check $((NOW + 600)) 600
  [ "$(wc -l < "$HOME_DIR/gh.log")" -eq 2 ] || fail "GitHub was not asked after the interval"
  ! grep -vq '^api repos/' "$HOME_DIR/gh.log" || fail "gh was used for more than reading"
  pass "GitHub is only read, at most once per interval"
}

test_a_slow_repository_does_not_starve_the_others() {
  new_home slow '{"name":"slow","repo":"example/slow"}' "$MAIN"
  # shellcheck disable=SC2016  # Expanded by the fake gh.
  sed -i.bak '2a\
case "$2" in *example/slow*) sleep 30 ;; esac' "$HOME_DIR/bin/gh"
  answer library push "$(run 1 push failure "$NOW")"
  # Five seconds leave two for the whole look, which the slow one uses up.
  FM_CHECK_TIMEOUT=5 check "$NOW"
  says '' "the slow repository came first"
  FM_CHECK_TIMEOUT=5 check $((NOW + 1))
  assert_contains "$OUT" 'runs/1' "the other repository was never reached"
  pass "the watch read longest ago goes first"
}

test_settings() {
  local config status
  new_home settings "$MAIN"
  rm "$HOME_DIR/config/ci-watch.json"
  check "$NOW"
  says '' "no settings"
  assert_absent "$HOME_DIR/gh.log" "GitHub was asked without settings"
  ! FM_HOME="$HOME_DIR" PATH="$HOME_DIR/bin:$PATH" "$CHECK" arm >/dev/null 2>&1 || fail "armed without settings"
  for config in 'nonsense' '{"watches":[]}' \
    '{"watches":[{"name":"a","repo":"no-slash"}]}' \
    '{"watches":[{"name":"a","repo":"example/app","workflows":["../secrets"]}]}' \
    '{"watches":[{"name":"a","repo":"example/app","branch":"main&event=push"}]}' \
    '{"watches":[{"name":"a","repo":"example/app","max_gap_hours":"30"}]}' \
    '{"watches":[{"name":"a","repo":"example/app","max_gap":30}]}' \
    '{"watches":[{"name":"a","repo":"example/app"}],"other":1}' \
    '{"watches":[{"name":"a","repo":"example/app"},{"name":"a","repo":"example/library"}]}'; do
    printf '%s\n' "$config" > "$HOME_DIR/config/ci-watch.json"
    ! FM_HOME="$HOME_DIR" PATH="$HOME_DIR/bin:$PATH" "$CHECK" arm >/dev/null 2>&1 || fail "armed with $config"
  done
  check "$NOW"
  says 'ci-watch: config/ci-watch.json: watch names must be unique' "broken settings"
  check $((NOW + HOUR))
  says '' "broken settings are said once"
  status=0
  "$CHECK" sweep >/dev/null 2>&1 || status=$?
  expect_code 2 "$status" "unknown action exit"
  pass "nothing runs without settings, and broken ones are said once"
}

test_arm_and_disarm() {
  local shim target
  new_home arm "$MAIN"
  shim="$HOME_DIR/state/ci-watch.check.sh"
  (cd "$TMP_ROOT" && FM_HOME=arm PATH="$HOME_DIR/bin:$PATH" "$CHECK" arm) >/dev/null || fail "arm failed"
  assert_grep fm-custom-check-v1 "$HOME_DIR/state/ci-watch.check-trust" "the check was not registered"
  answer library push "$(run 1 push failure "$(date +%s)")"
  OUT=$(cd / && env -u FM_HOME PATH="$HOME_DIR/bin:$PATH" bash "$shim")
  assert_contains "$OUT" 'runs/1' "the armed check did not reach its own home"
  # Arming again keeps it valid.
  FM_HOME="$HOME_DIR" PATH="$HOME_DIR/bin:$PATH" "$CHECK" arm >/dev/null || fail "arming twice failed"
  FM_HOME="$HOME_DIR" "$CHECK" disarm >/dev/null || fail "disarm failed"
  [ -z "$(ls -A "$HOME_DIR/state")" ] || fail "disarm left files behind: $(ls -A "$HOME_DIR/state")"

  # A new arm that cannot save the earlier check leaves it working.
  FM_HOME="$HOME_DIR" PATH="$HOME_DIR/bin:$PATH" "$CHECK" arm >/dev/null || fail "arm failed"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$HOME_DIR/bin/mktemp"
  chmod 0755 "$HOME_DIR/bin/mktemp"
  ! FM_HOME="$HOME_DIR" PATH="$HOME_DIR/bin:$PATH" "$CHECK" arm >/dev/null 2>&1 || fail "armed without a backup"
  rm "$HOME_DIR/bin/mktemp"
  rm -f "$HOME_DIR/state/.ci-watch.json"
  OUT=$(env -u FM_HOME PATH="$HOME_DIR/bin:$PATH" bash "$shim")
  assert_contains "$OUT" 'runs/1' "a failed new arm broke the earlier check"
  FM_HOME="$HOME_DIR" "$CHECK" disarm >/dev/null || fail "disarm failed"

  # A symlink in the way is refused, and a failed registration leaves no shim.
  target="$HOME_DIR/target"
  echo keep > "$target"
  ln -s "$target" "$shim"
  ! FM_HOME="$HOME_DIR" PATH="$HOME_DIR/bin:$PATH" "$CHECK" arm >/dev/null 2>&1 || fail "armed through a symlink"
  [ "$(cat "$target")" = keep ] || fail "arm wrote through a symlink"
  rm -f "$shim"
  ln -s "$target" "$HOME_DIR/state/ci-watch.check-trust"
  ! FM_HOME="$HOME_DIR" PATH="$HOME_DIR/bin:$PATH" "$CHECK" arm >/dev/null 2>&1 || fail "armed without a trust binding"
  assert_absent "$shim" "a failed arm left an unregistered check behind"
  pass "arm registers a check for this home, and a failed arm or a disarm leaves nothing behind"
}

fm_test_run \
  test_a_failed_run_is_reported_once \
  test_passing_and_cancelled_runs_are_quiet \
  test_scheduled_runs \
  test_a_missing_run_is_reported_daily \
  test_an_unreadable_github_is_reported \
  test_an_error_document_is_not_an_answer \
  test_old_failures_are_left_alone \
  test_what_does_not_fit_comes_next \
  test_too_many_runs_are_said_once \
  test_too_many_runs_restart_the_missing_run_wait \
  test_only_named_workflows_count \
  test_a_long_link_is_whole \
  test_github_is_asked_at_most_every_interval \
  test_a_slow_repository_does_not_starve_the_others \
  test_settings \
  test_arm_and_disarm
