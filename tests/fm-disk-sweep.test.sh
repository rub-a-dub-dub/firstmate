#!/usr/bin/env bash
# Behavior tests for bin/fm-disk-sweep.sh.
#
# Covers task teardown cleanup for a task that owns a worktree and for a
# secondmate that owns none, orphan-sweep age/live-state rules, process-use
# refusal for inferred candidates, honest reporting and record-keeping when a
# bounded size probe cannot finish, unconditional removal of the two temp roots
# teardown owns, wrong-root refusal, Xcode cache structure and WorkspacePath
# provenance (including a WorkspacePath equal to the worktree root),
# DerivedData matching, refusal to touch anything inside a worktree, Treehouse
# pool-root attribution of orphan and consumer rows, the available-versus-busy
# slot decision for a workspace that still exists, low-space thresholds and
# wake throttling, dry-run-by-default, and the watcher's critical wake plus
# detached daily-sweep collection.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SWEEP="$ROOT/bin/fm-disk-sweep.sh"
TMP_ROOT=$(fm_test_tmproot fm-disk-sweep-tests)
FM_TEST_CLEANUP_DIRS+=("$TMP_ROOT")
trap fm_test_cleanup EXIT

make_case() {  # <name>
  local dir=$1
  dir="$TMP_ROOT/$dir"
  mkdir -p "$dir/home/state" "$dir/home/data" "$dir/home/config" \
    "$dir/home/projects/demo" "$dir/temp" "$dir/derived" "$dir/fakebin"
  # A whole-system listing in which every *in-use* directory holds an open file.
  cat > "$dir/fakebin/lsof" <<'SH'
#!/usr/bin/env bash
[ -z "${FM_FAKE_LSOF_FAIL:-}" ] || exit 1
printf 'p1\nfcwd\nn/\n'
[ -n "${FM_FAKE_LSOF_ROOT:-}" ] || exit 0
root=$(cd "$FM_FAKE_LSOF_ROOT" && pwd -P)
find "$root" -type d -name '*in-use*' | while IFS= read -r d; do
  printf 'f3\nn%s/Build/open-file\n' "$d"
done
SH
  cat > "$dir/fakebin/ps" <<'SH'
#!/usr/bin/env bash
# The watcher needs real PID identity queries on macOS, which lacks /proc.
[ "$*" = '-axo pid=,command=' ] || exec /bin/ps "$@"
if [ -n "${FM_FAKE_PS_PATH:-}" ]; then
  printf '99999 fake-worker %s\n' "$FM_FAKE_PS_PATH"
fi
SH
  cat > "$dir/fakebin/df" <<'SH'
#!/usr/bin/env bash
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf 'fake-volume 2000000000 1 %s 1%% /\n' "${FM_FAKE_FREE_KIB:-50000000}"
SH
  cat > "$dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = status ] && [ "${2:-}" = --json ]; then
  if [ -n "${FM_FAKE_SLOTS:-}" ]; then
    # <path>|<status> entries separated by ';', as one pool's slot list.
    printf '['
    sep=''
    IFS=';' read -r -a slots <<< "$FM_FAKE_SLOTS"
    for slot in "${slots[@]}"; do
      [ -n "$slot" ] || continue
      printf '%s{"name":"s","path":"%s","status":"%s","processes":[]}' \
        "$sep" "${slot%%|*}" "${slot#*|}"
      sep=','
    done
    printf ']\n'
  else
    printf '[]\n'
  fi
  exit 0
fi
exit 1
SH
  chmod +x "$dir/fakebin/lsof" "$dir/fakebin/ps" "$dir/fakebin/df" "$dir/fakebin/treehouse"
  printf '%s\n' "$dir"
}

plist() {  # <entry> <workspace> [capitalized]
  local entry=$1 workspace=$2 file=info.plist
  [ "${3:-}" = capitalized ] && file=Info.plist
  mkdir -p "$entry"
  printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' \
    '<plist><dict><key>WorkspacePath</key>' \
    "<string>$workspace</string></dict></plist>" > "$entry/$file"
}

xcresult() {  # <bundle>; an Xcode result bundle, which records no WorkspacePath
  mkdir -p "$1/Data"
  printf '<plist/>\n' > "$1/Info.plist"
}

old() {
  touch -t 202001010000 "$1"
}

run_sweep() {  # <case> [args...]
  local dir=$1
  shift
  PATH="$dir/fakebin:$PATH" \
    FM_FAKE_LSOF_ROOT="$dir" \
    FM_HOME="$dir/home" \
    FM_DISK_TEMP_ROOTS="$dir/temp" \
    FM_DISK_DERIVED_DATA_ROOT="$dir/derived" \
    "$SWEEP" "$@"
}

test_task_cleanup_rules() {
  local dir wt out task_tmp launch
  dir=$(make_case cleanup)
  wt="$dir/wt"
  mkdir -p "$wt/build-cache/a" "$wt/keep"
  printf 'golden\n' > "$wt/.env"

  mkdir -p "$dir/temp/attempt-task-a/Build"
  plist "$dir/temp/attempt-task-a" "$wt/App.xcodeproj"
  xcresult "$dir/temp/result-task-a.xcresult"
  printf 'worktree=%s\n' "$dir/sibling-wt" > "$dir/home/state/task-a-ui.meta"
  mkdir -p "$dir/temp/task-a-ui-Run/Build"
  plist "$dir/temp/task-a-ui-Run" "$wt/App.xcodeproj"
  mkdir -p "$dir/temp/name-only-task-a"
  printf 'not a cache\n' > "$dir/temp/name-only-task-a/file"
  mkdir -p "$dir/temp/in-use-task-a/Build"
  plist "$dir/temp/in-use-task-a" "$wt/App.xcodeproj"
  mkdir -p "$dir/temp/cmdline-task-a/Build"
  plist "$dir/temp/cmdline-task-a" "$wt/App.xcodeproj"
  mkdir -p "$dir/temp/other-task/Build"
  plist "$dir/temp/other-task" "$wt/App.xcodeproj"
  mkdir -p "$dir/outside/linked/Build"
  plist "$dir/outside/linked" "$wt/App.xcodeproj"
  ln -s "$dir/outside/linked" "$dir/temp/link-task-a"

  mkdir -p "$dir/derived/Demo-task-a/Build"
  plist "$dir/derived/Demo-task-a" "$wt/App.xcodeproj"
  mkdir -p "$dir/derived/Other/Build"
  plist "$dir/derived/Other" "$dir/another/App.xcodeproj"
  # Xcode records the package directory itself for a Swift package opened as a
  # folder, so the worktree root is a WorkspacePath this cleanup must match.
  mkdir -p "$dir/derived/Package-task-a/Build"
  plist "$dir/derived/Package-task-a" "$wt"

  task_tmp="$dir/temp/fm-task-a"
  mkdir -p "$task_tmp"
  printf 'temporary\n' > "$task_tmp/file"
  launch="$dir/temp/fm-task-a+$(home_hash_for "$dir/home")"
  mkdir -p "$launch"
  printf 'launch\n' > "$launch/command"

  # A whole-system listing that cannot complete must retain every inferred
  # candidate, and must not strand the two roots teardown created itself.
  out=$(PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_LSOF_ROOT="$dir" \
    FM_DISK_TEMP_ROOTS="$dir/temp" FM_DISK_DERIVED_DATA_ROOT="$dir/derived" \
    FM_DISK_TASK_TMP="$task_tmp" FM_FAKE_LSOF_FAIL=1 \
    "$SWEEP" --cleanup-task task-a "$wt" 2>&1)
  [ -e "$dir/temp/attempt-task-a" ] || fail "cache was deleted although open files could not be listed"
  [ -e "$dir/derived/Demo-task-a" ] || fail "DerivedData was deleted although open files could not be listed"
  assert_contains "$out" "skip unprovable-open-state" "failed open-file listing was not reported as a refusal"
  [ ! -e "$task_tmp" ] || fail "recorded task temp root was stranded by a failed open-file listing"
  [ ! -e "$launch" ] || fail "launch temp namespace was stranded by a failed open-file listing"

  out=$(PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_LSOF_ROOT="$dir" \
    FM_DISK_TEMP_ROOTS="$dir/temp" FM_DISK_DERIVED_DATA_ROOT="$dir/derived" \
    FM_FAKE_PS_PATH="$dir/temp/cmdline-task-a" \
    "$SWEEP" --cleanup-task task-a "$wt" 2>&1)

  [ ! -e "$dir/temp/attempt-task-a" ] || fail "recognized task DerivedData temp cache was retained"
  [ -e "$dir/temp/result-task-a.xcresult" ] \
    || fail "a result bundle was deleted on its task-id-bearing name, with no WorkspacePath to prove whose it is"
  [ -e "$dir/temp/task-a-ui-Run" ] || fail "a live sibling task's cache was deleted"
  assert_contains "$out" "skip cache also named for live task task-a-ui" "live sibling refusal was not reported"
  [ ! -e "$dir/derived/Demo-task-a" ] || fail "matching global DerivedData was retained"
  [ ! -e "$dir/derived/Package-task-a" ] || fail "DerivedData whose WorkspacePath is the worktree root was retained"
  [ -e "$dir/temp/name-only-task-a" ] || fail "bare task-name match was deleted"
  [ -e "$dir/temp/in-use-task-a" ] || fail "lsof-held cache was deleted"
  [ -e "$dir/temp/cmdline-task-a" ] || fail "command-line-held cache was deleted"
  [ -e "$dir/temp/other-task" ] || fail "another task's cache was deleted"
  [ -e "$dir/outside/linked/Build" ] || fail "symlinked temp candidate escaped to a cache outside the temp root"
  [ -e "$dir/derived/Other" ] || fail "nonmatching DerivedData was deleted"
  [ -e "$wt/build-cache/a" ] || fail "build output inside the worktree was deleted"
  [ -e "$wt/.env" ] || fail "golden local file was deleted"
  assert_contains "$out" "disk cleanup task-a: freed" "cleanup did not print one freed-space summary"
  assert_contains "$out" "skip in-use task temp cache" "in-use refusal was not reported"
  assert_contains "$out" "skip command-line-in-use task temp cache" "command-line refusal was not reported"
  assert_grep 'removed=task temp cache' "$dir/home/state/disk-sweep.log" "removed paths were not logged durably"

  pass "task cleanup requires structure, WorkspacePath, allowed roots, and process safety, and never deletes inside the worktree"
}

home_hash_for() {  # <home>
  local root
  root=$(cd "$1" && pwd -P)
  if command -v shasum >/dev/null 2>&1; then
    printf '%s' "$root" | shasum -a 256 | awk '{print $1}'
  else
    printf '%s' "$root" | sha256sum | awk '{print $1}'
  fi
}

# A secondmate teardown owns no worktree, so bin/fm-teardown.sh calls the same
# cleanup with an empty worktree argument.
test_secondmate_cleanup_without_a_worktree() {
  local dir out task_tmp launch
  dir=$(make_case secondmate)
  task_tmp="$dir/temp/fm-design"
  launch="$dir/temp/fm-design+$(home_hash_for "$dir/home")"
  mkdir -p "$task_tmp/gotmp" "$launch"
  printf 'temporary\n' > "$task_tmp/gotmp/build-artifact"
  printf 'launch\n' > "$launch/command"
  xcresult "$dir/temp/run-design.xcresult"
  mkdir -p "$dir/temp/attempt-design/Build"
  plist "$dir/temp/attempt-design" "$dir/elsewhere/App.xcodeproj"
  mkdir -p "$dir/derived/Demo-design/Build"
  plist "$dir/derived/Demo-design" "$dir/elsewhere/App.xcodeproj"

  out=$(FM_DISK_TASK_TMP="$task_tmp" run_sweep "$dir" --cleanup-task design "" 2>&1) \
    || fail "cleanup refused a secondmate's empty worktree argument: $out"

  [ ! -e "$task_tmp" ] || fail "secondmate cleanup retained the recorded task temp root"
  [ ! -e "$launch" ] || fail "secondmate cleanup retained this home's launch namespace"
  [ -e "$dir/temp/run-design.xcresult" ] \
    || fail "secondmate cleanup deleted a result bundle on its name alone"
  [ -e "$dir/temp/attempt-design" ] \
    || fail "a DerivedData-layout temp cache was deleted with no worktree to prove its WorkspacePath"
  [ -e "$dir/derived/Demo-design" ] || fail "global DerivedData was deleted with no worktree to match"
  assert_contains "$out" "disk cleanup design: freed" "cleanup did not print one freed-space summary"
  pass "cleanup for a secondmate with no worktree clears its temp roots and touches no DerivedData"
}

# A remote secondmate's control state lives inside the home being retired, so
# bin/fm-teardown.sh calls this cleanup after that home is gone. The temp roots
# must still be cleared, and no durable record may recreate the retired home.
test_cleanup_after_the_home_is_retired_writes_nothing_back() {
  local dir out retired task_tmp launch
  dir=$(make_case retired)
  retired="$dir/retired-home"
  task_tmp="$dir/temp/fm-ios"
  launch="$dir/temp/fm-ios+$(home_hash_for "$dir/home")"
  mkdir -p "$task_tmp/gotmp" "$launch"
  printf 'temporary\n' > "$task_tmp/gotmp/build-artifact"
  printf 'launch\n' > "$launch/command"

  out=$(PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" \
    FM_STATE_OVERRIDE="$retired/state/parent-route" \
    FM_DISK_TEMP_ROOTS="$dir/temp" FM_DISK_DERIVED_DATA_ROOT="$dir/derived" \
    FM_DISK_TASK_TMP="$task_tmp" \
    "$SWEEP" --cleanup-task ios "" 2>&1) \
    || fail "cleanup failed once the retired home's state was gone: $out"

  [ ! -e "$task_tmp" ] || fail "cleanup retained the retired secondmate's task temp root"
  [ ! -e "$launch" ] || fail "cleanup retained the retired secondmate's launch namespace"
  [ ! -e "$retired" ] || fail "cleanup recreated the retired home to write its durable record"
  assert_contains "$out" "disk cleanup ios: freed" "cleanup did not print one freed-space summary"
  pass "cleanup for a retired home clears its temp roots without recreating the removed home"
}

# state/disk-sweep.log is this script's documented durable record: one
# `removed=<label>\tbytes=<size>\tpath=<path>` row per removed path.
test_unmeasurable_size_is_not_reported_as_zero() {
  local dir out task_tmp
  dir=$(make_case unsized)
  # The size probe is bounded; a walk of a multi-GiB tree that outruns its
  # bound leaves fm_run_timed with a nonzero status, exactly as this stands in.
  cat > "$dir/fakebin/du" <<'SH'
#!/usr/bin/env bash
exit 124
SH
  chmod +x "$dir/fakebin/du"
  task_tmp="$dir/temp/fm-slow"
  mkdir -p "$task_tmp"
  printf 'temporary\n' > "$task_tmp/file"

  out=$(FM_DISK_TASK_TMP="$task_tmp" run_sweep "$dir" --cleanup-task slow "" 2>&1) \
    || fail "cleanup failed when the size probe could not finish: $out"

  [ ! -e "$task_tmp" ] || fail "an unmeasurable path was not removed"
  assert_contains "$out" "1 removed path(s) of unmeasured size" \
    "the summary hid that a removed path's size could not be measured"
  assert_grep 'bytes=unknown' "$dir/home/state/disk-sweep.log" \
    "the durable record logged an unmeasurable size as a measured value"
  assert_not_contains "$out" "freed 1" "an unmeasured path was counted into the freed total"
  pass "a removed path whose bounded size probe cannot finish is reported as unmeasured, not as zero bytes"
}

test_orphan_sweep_rules_and_default_dry_run() {
  local dir missing idle busy live_wt lookalike out slots
  dir=$(make_case orphan)
  git init -q "$dir/home/projects/demo"
  printf 'done [at=1]: old\n' > "$dir/home/state/old-task.status"
  printf 'working [at=1]: live\n' > "$dir/home/state/live-task.status"
  # Every slot of this project shares one Treehouse pool root; slot 9 is gone.
  idle="$dir/pool/1/demo"
  busy="$dir/pool/3/demo"
  live_wt="$dir/pool/2/demo"
  missing="$dir/pool/9/demo/App.xcodeproj"
  mkdir -p "$live_wt"
  git init -q "$live_wt"
  printf 'worktree=%s\n' "$live_wt" > "$dir/home/state/live-task.meta"
  # A digit-leading ancestor plus a project name is not this home's layout.
  lookalike="$dir/Dropbox/2024/demo/App.xcodeproj"
  mkdir -p "$dir/temp/cache-old-task/Build"
  plist "$dir/temp/cache-old-task" "$missing"
  old "$dir/temp/cache-old-task"
  mkdir -p "$dir/temp/cache-live-task/Build"
  plist "$dir/temp/cache-live-task" "$live_wt/App.xcodeproj"
  old "$dir/temp/cache-live-task"
  mkdir -p "$dir/temp/cache-young-old-task/Build"
  plist "$dir/temp/cache-young-old-task" "$missing"
  mkdir -p "$dir/temp/name-only-old-task"
  old "$dir/temp/name-only-old-task"
  mkdir -p "$dir/temp/in-use-old-task/Build"
  plist "$dir/temp/in-use-old-task" "$missing"
  old "$dir/temp/in-use-old-task"
  # The done task's slot now serves the live task; the cache is still orphaned.
  mkdir -p "$dir/temp/reused-slot-old-task/Build"
  plist "$dir/temp/reused-slot-old-task" "$live_wt/App.xcodeproj"
  old "$dir/temp/reused-slot-old-task"
  mkdir -p "$dir/temp/foreign-old-task/Build"
  plist "$dir/temp/foreign-old-task" "$dir/elsewhere/App.xcodeproj"
  old "$dir/temp/foreign-old-task"
  mkdir -p "$dir/temp/cache-unknown-task/Build"
  plist "$dir/temp/cache-unknown-task" "$missing"
  old "$dir/temp/cache-unknown-task"
  # A task the backlog still lists as in flight, carrying no live state file.
  printf 'done [at=1]: stale\n' > "$dir/home/state/backlog-task.status"
  printf '%s\n' '## In flight' '- [ ] backlog-task Still running' \
    '## Queued' '- [ ] queued-task Waiting' > "$dir/home/data/backlog.md"
  mkdir -p "$dir/temp/cache-backlog-task/Build"
  plist "$dir/temp/cache-backlog-task" "$missing"
  old "$dir/temp/cache-backlog-task"
  mkdir -p "$dir/temp/cache-queued-task/Build"
  plist "$dir/temp/cache-queued-task" "$missing"
  old "$dir/temp/cache-queued-task"
  mkdir -p "$dir/temp/lookalike-old-task/Build"
  plist "$dir/temp/lookalike-old-task" "$lookalike"
  old "$dir/temp/lookalike-old-task"

  mkdir -p "$dir/derived/Dead/Build"
  plist "$dir/derived/Dead" "$missing"
  old "$dir/derived/Dead"
  mkdir -p "$dir/derived/Live/Build"
  plist "$dir/derived/Live" "$live_wt/App.xcodeproj"
  old "$dir/derived/Live"
  mkdir -p "$dir/derived/Young/Build"
  plist "$dir/derived/Young" "$missing"
  mkdir -p "$dir/derived/Lookalike/Build"
  plist "$dir/derived/Lookalike" "$lookalike"
  old "$dir/derived/Lookalike"

  # Both slots keep a tracked workspace the way a returned Hattie slot does, so
  # the missing-workspace branch cannot decide either: only the slot state can.
  mkdir -p "$idle/App.xcodeproj"
  git init -q "$idle"
  mkdir -p "$dir/derived/Idle/Build"
  plist "$dir/derived/Idle" "$idle/App.xcodeproj"
  old "$dir/derived/Idle"
  mkdir -p "$busy/App.xcodeproj"
  git init -q "$busy"
  mkdir -p "$dir/derived/Busy/Build"
  plist "$dir/derived/Busy" "$busy/App.xcodeproj"
  old "$dir/derived/Busy"
  slots="$idle|available;$busy|busy"

  out=$(FM_FAKE_SLOTS="$slots" run_sweep "$dir" 2>&1)
  assert_contains "$out" "(dry run)" "default sweep was not a dry run"
  [ -e "$dir/temp/cache-old-task" ] || fail "dry run deleted an orphan temp cache"
  [ -e "$dir/derived/Dead" ] || fail "dry run deleted orphan DerivedData"

  out=$(FM_FAKE_SLOTS="$slots" run_sweep "$dir" --apply 2>&1)
  [ ! -e "$dir/temp/cache-old-task" ] || fail "old orphan temp cache was retained"
  [ ! -e "$dir/temp/reused-slot-old-task" ] || fail "done task's cache was retained because its slot was reused"
  [ -e "$dir/temp/foreign-old-task" ] || fail "cache recording another home's workspace was deleted"
  [ -e "$dir/temp/cache-unknown-task" ] || fail "cache for a task id unknown to this home was deleted"
  [ -e "$dir/temp/cache-backlog-task" ] || fail "cache for a task the backlog lists as in flight was deleted"
  [ ! -e "$dir/temp/cache-queued-task" ] || fail "cache for a queued backlog task was retained"
  [ ! -e "$dir/derived/Dead" ] || fail "missing-workspace DerivedData was retained"
  [ ! -e "$dir/derived/Idle" ] || fail "old idle-slot DerivedData was retained"
  [ -e "$dir/derived/Busy" ] || fail "DerivedData for a slot Treehouse reports busy was deleted"
  [ -e "$dir/temp/cache-live-task" ] || fail "live task temp cache was deleted"
  [ -e "$dir/temp/cache-young-old-task" ] || fail "young temp cache was deleted"
  [ -e "$dir/temp/name-only-old-task" ] || fail "unstructured temp directory was deleted"
  [ -e "$dir/temp/in-use-old-task" ] || fail "in-use orphan temp cache was deleted"
  [ -e "$dir/derived/Live" ] || fail "live-worktree DerivedData was deleted"
  [ -e "$dir/derived/Young" ] || fail "young DerivedData was deleted"
  [ -e "$dir/temp/lookalike-old-task" ] || fail "a temp cache whose workspace only ends in a project name was deleted"
  [ -e "$dir/derived/Lookalike" ] || fail "DerivedData whose workspace only ends in a project name was deleted"
  assert_contains "$out" "disk sweep:" "applied sweep did not report totals"
  assert_grep 'mode=orphan-sweep' "$dir/home/state/disk-sweep.log" "durable sweep log omitted totals"
  pass "orphan sweep is dry-run by default and enforces age, live-task, backlog, structure, pool-root workspace, slot-availability, and in-use rules"
}

# state/disk-usage.cache is this script's documented durable record: one
# `bytes<TAB>kind<TAB>label` row per attributed consumer.
usage_row_bytes() {  # <cache> <kind> <label>
  awk -F '\t' -v k="$2" -v l="$3" '$2 == k && $3 == l { print $1; found = 1 }
    END { exit found ? 0 : 1 }' "$1"
}

test_usage_cache_attributes_each_slot_to_its_own_project() {
  local dir cache app_bytes demo_bytes
  dir=$(make_case usage)
  mkdir -p "$dir/home/projects/app"
  git init -q "$dir/home/projects/demo"
  git init -q "$dir/home/projects/app"
  # Two of this home's projects share one pool root, and the first-sorted slot
  # of that root belongs to no project here.
  mkdir -p "$dir/pool/0/ghost" "$dir/pool/1/app" "$dir/pool/2/demo"
  mkdir -p "$dir/pool/0/ghost/junk"
  dd if=/dev/zero of="$dir/pool/0/ghost/junk/blob" bs=1024 count=700 2>/dev/null
  dd if=/dev/zero of="$dir/pool/1/app/blob" bs=1024 count=400 2>/dev/null
  dd if=/dev/zero of="$dir/pool/2/demo/blob" bs=1024 count=8 2>/dev/null

  FM_FAKE_SLOTS="$dir/pool/0/ghost|busy;$dir/pool/1/app|busy;$dir/pool/2/demo|busy" \
    run_sweep "$dir" --apply >/dev/null 2>&1

  cache="$dir/home/state/disk-usage.cache"
  [ -f "$cache" ] || fail "the sweep published no consumer attribution record"
  app_bytes=$(usage_row_bytes "$cache" treehouse app) \
    || fail "no treehouse row for app: $(cat "$cache")"
  demo_bytes=$(usage_row_bytes "$cache" treehouse demo) \
    || fail "a project sharing a pool root was dropped from the record: $(cat "$cache")"
  usage_row_bytes "$cache" treehouse ghost >/dev/null \
    && fail "a slot belonging to no project here was attributed to this home"
  [ "$app_bytes" -gt $((300 * 1024)) ] \
    || fail "app's slot was not sized on its own: $app_bytes"
  [ "$demo_bytes" -lt $((200 * 1024)) ] \
    || fail "demo's row carried a sibling slot's bytes: $demo_bytes"
  [ "$app_bytes" -lt $((700 * 1024)) ] \
    || fail "app's row carried the whole pool root's bytes: $app_bytes"
  pass "each Treehouse slot is sized and attributed to its own project"
}

# state/disk-usage.cache is this script's documented durable record, and the
# low-disk warning is its only consumer.
test_usage_cache_never_publishes_unfinished_probes() {
  local dir cache out slots
  dir=$(make_case usagepartial)
  mkdir -p "$dir/home/projects/app"
  git init -q "$dir/home/projects/demo"
  git init -q "$dir/home/projects/app"
  mkdir -p "$dir/pool/1/app" "$dir/pool/2/demo"
  dd if=/dev/zero of="$dir/pool/1/app/blob" bs=1024 count=400 2>/dev/null
  dd if=/dev/zero of="$dir/pool/2/demo/blob" bs=1024 count=400 2>/dev/null
  slots="$dir/pool/1/app|busy;$dir/pool/2/demo|busy"
  cache="$dir/home/state/disk-usage.cache"

  FM_FAKE_SLOTS="$slots" run_sweep "$dir" --apply >/dev/null 2>&1
  usage_row_bytes "$cache" treehouse app >/dev/null \
    || fail "a complete refresh published no row for app: $(cat "$cache")"
  usage_row_bytes "$cache" treehouse demo >/dev/null \
    || fail "a complete refresh published no row for demo: $(cat "$cache")"
  grep -Fxq '#partial' "$cache" && fail "a complete refresh marked its record partial"

  # Every size probe outruns its bound: this refresh knows nothing, so it must
  # not replace the record the complete refresh published.
  cat > "$dir/fakebin/du" <<'SH'
#!/usr/bin/env bash
exit 124
SH
  chmod +x "$dir/fakebin/du"
  FM_FAKE_SLOTS="$slots" run_sweep "$dir" --apply >/dev/null 2>&1
  usage_row_bytes "$cache" treehouse app >/dev/null \
    || fail "a refresh whose probes all failed erased the last good record: $(cat "$cache")"
  grep -Fxq '#partial' "$cache" \
    && fail "a discarded refresh marked the surviving good record partial"

  # One probe finishes and one does not: the surviving row is published, and
  # the record says so rather than presenting itself as the whole picture.
  cat > "$dir/fakebin/du" <<SH
#!/usr/bin/env bash
case "\$*" in *"$dir/pool/1/app"*) exit 124 ;; esac
exec /usr/bin/du "\$@"
SH
  chmod +x "$dir/fakebin/du"
  FM_FAKE_SLOTS="$slots" run_sweep "$dir" --apply >/dev/null 2>&1
  usage_row_bytes "$cache" treehouse demo >/dev/null \
    || fail "a partial refresh dropped a row whose probe did finish: $(cat "$cache")"
  usage_row_bytes "$cache" treehouse app >/dev/null \
    && fail "a row whose probe could not finish was published with a measured size"

  out=$(FM_FAKE_FREE_KIB=$((15 * 1024 * 1024)) run_sweep "$dir" --check --watcher 2>&1)
  assert_contains "$out" "Top attributed consumers for this home (partial" \
    "the low-disk warning presented a partial attribution as the whole picture"
  pass "the consumer record is never published from unfinished probes and says when it is partial"
}

test_low_disk_thresholds() {
  local dir out
  dir=$(make_case thresholds)

  out=$(FM_FAKE_FREE_KIB=$((25 * 1024 * 1024)) run_sweep "$dir" --check 2>&1)
  [ -z "$out" ] || fail "healthy disk check was noisy: $out"

  out=$(FM_FAKE_FREE_KIB=$((15 * 1024 * 1024)) run_sweep "$dir" --check --watcher 2>&1)
  assert_contains "$out" "warning: low disk" "warning threshold did not fire"
  assert_not_contains "$out" "wake:" "warning-only threshold escalated a wake"
  assert_contains "$out" "--apply" "low-disk warning omitted the safe reclaim command"

  out=$(FM_FAKE_FREE_KIB=$((5 * 1024 * 1024)) run_sweep "$dir" --check --watcher 2>&1)
  assert_contains "$out" "wake: disk space is below the 10 GiB critical threshold" "critical threshold did not escalate"
  out=$(FM_FAKE_FREE_KIB=$((5 * 1024 * 1024)) run_sweep "$dir" --check --watcher 2>&1)
  assert_contains "$out" "warning: low disk" "repeated critical check dropped the warning"
  assert_not_contains "$out" "wake:" "persisting critical space re-woke on the next check"
  out=$(FM_FAKE_FREE_KIB=$((25 * 1024 * 1024)) run_sweep "$dir" --check --watcher 2>&1)
  out=$(FM_FAKE_FREE_KIB=$((5 * 1024 * 1024)) run_sweep "$dir" --check --watcher 2>&1)
  assert_contains "$out" "wake:" "re-entering critical space after recovery did not wake"
  rm -f "$dir/home/state/.disk-space-critical-woke"
  pass "disk checks stay quiet when healthy and separate warning from wake thresholds"
}

wait_for_file() {  # <file> [tenths]
  local i=0
  while [ "$i" -lt "${2:-150}" ]; do
    [ -e "$1" ] && return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

watch_disk() {  # <case> <free-kib> <out> [sweep-interval]; runs the real watcher in the background
  local dir=$1
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" \
    FM_FAKE_LSOF_ROOT="$dir" FM_FAKE_FREE_KIB="$2" \
    FM_DISK_TEMP_ROOTS="$dir/temp" FM_DISK_DERIVED_DATA_ROOT="$dir/derived" \
    FM_DISK_SWEEP_INTERVAL="${4:-1}" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    FM_HEARTBEAT=999999 FM_SECONDMATE_LIVENESS_SECS=99999999 \
    "$ROOT/bin/fm-watch.sh" > "$3" 2>&1 &
}

ack_wakes() {  # <state>; handles the queued wakes like a supervisor would
  local state=$1 err sequence generation
  err="$state/.test-drain.err"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-wake-drain.sh" >/dev/null 2> "$err" || return 1
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  rm -f "$err"
  [ -n "$sequence" ] && [ -n "$generation" ] || return 1
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-wake-drain.sh" --ack-through "$sequence" \
    --recovery-generation "$generation" >/dev/null 2>&1
}

stop_pid() {  # <pid>; stops only the watcher this test started
  kill "$1" 2>/dev/null || true
  wait "$1" 2>/dev/null || true
}

test_watcher_wakes_once_and_collects_detached_sweep() {
  local dir state pid i
  dir=$(make_case watcher)
  state="$dir/home/state"
  touch -t 202001010000 "$state/.last-disk-sweep"

  watch_disk "$dir" $((5 * 1024 * 1024)) "$dir/watch1.out"
  pid=$!
  i=0
  while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
  stop_pid "$pid"
  assert_grep 'check: disk-space: disk space is below the 10 GiB critical threshold' "$dir/watch1.out" \
    "critical disk space did not wake the watcher: $(cat "$dir/watch1.out")"
  assert_grep 'disk-space' "$state/.wake-queue" "critical disk wake was not queued durably"

  wait_for_file "$state/.disk-sweep.report" || fail "detached daily sweep never published its report"
  i=0
  while [ -d "$state/.disk-sweep.running" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
  [ ! -d "$state/.disk-sweep.running" ] || fail "finished sweep left its running claim behind"
  ack_wakes "$state" || fail "could not acknowledge the disk-space wake"

  watch_disk "$dir" $((50 * 1024 * 1024)) "$dir/watch2.out" 999999
  pid=$!
  i=0
  while [ -e "$state/.disk-sweep.report" ] && [ "$i" -lt 150 ]; do sleep 0.1; i=$((i + 1)); done
  stop_pid "$pid"
  i=0
  while [ -d "$state/.disk-sweep.running" ] && [ "$i" -lt 150 ]; do sleep 0.1; i=$((i + 1)); done
  [ ! -e "$state/.disk-sweep.report" ] || fail "watcher never collected the finished sweep report: $(cat "$dir/watch2.out")"
  assert_not_contains "$(cat "$dir/watch2.out")" "check: disk-space" "a quiet sweep report woke the watcher"
  assert_grep 'mode=orphan-sweep' "$state/disk-sweep.log" "detached sweep did not log its totals"
  pass "watcher wakes on critical space and collects the detached daily sweep without waking"

  dir=$(make_case size-watcher)
  state="$dir/home/state"
  mkdir -p "$dir/home/data/big"
  cat > "$dir/fakebin/du" <<'SH'
#!/usr/bin/env bash
printf '6000000\t%s\n' "$2"
SH
  chmod +x "$dir/fakebin/du"
  old "$state/.last-disk-sweep"
  watch_disk "$dir" $((50 * 1024 * 1024)) "$dir/watch3.out" 86400
  pid=$!
  i=0
  while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
  stop_pid "$pid"
  assert_grep 'check: disk-space: disk usage above limit' "$state/.wake-queue" "size alert was not queued: $(cat "$dir/watch3.out")"
  assert_grep 'data/big 6.14 GB' "$state/.wake-queue" "size alert omitted largest task"
  ack_wakes "$state" || fail "could not acknowledge the size alert"

  rm -f "$state/.last-disk-check"
  watch_disk "$dir" $((50 * 1024 * 1024)) "$dir/watch4.out" 86400
  pid=$!
  wait_for_file "$state/.last-disk-check" || fail "second watcher never reached the space check: $(cat "$dir/watch4.out")"
  stop_pid "$pid"
  assert_not_contains "$(cat "$dir/watch4.out")" "check: disk-space" "a delivered size alert woke the next watcher"
  ! grep -q 'disk-space' "$state/.wake-queue" 2>/dev/null || fail "a delivered size alert was queued again"
  pass "detached daily size alert reaches the durable disk-space queue exactly once"
}

kill_tree() {  # <pid>; kills a process this test started and everything below it
  local child
  for child in $(pgrep -P "$1"); do kill_tree "$child"; done
  kill -KILL "$1" 2>/dev/null || true
}

test_size_alert_survives_a_killed_sweep() {
  local dir state pid i cycle
  dir=$(make_case killed-sweep)
  state="$dir/home/state"
  mkdir -p "$dir/home/data/big"
  cat > "$dir/fakebin/du" <<'SH'
#!/usr/bin/env bash
printf "6000000\t%s\n" "$2"
SH
  cp "$dir/fakebin/treehouse" "$dir/treehouse.real"
  printf '#!/usr/bin/env bash\ntouch "%s/sweeping"\nexec sleep 60\n' "$dir" > "$dir/fakebin/treehouse"
  chmod +x "$dir/fakebin/du" "$dir/fakebin/treehouse"
  old "$state/.last-disk-sweep"
  FM_DISK_SCAN_TIMEOUT=60 watch_disk "$dir" $((50 * 1024 * 1024)) "$dir/watch1.out" 86400
  pid=$!
  wait_for_file "$dir/sweeping" 300 || fail "the sweep never got past its size check: $(cat "$dir/watch1.out")"
  kill_tree "$pid"
  wait "$pid" 2>/dev/null || true
  [ -f "$state/.disk-output-alert" ] || fail "the sweep was killed before it saved its baseline"
  [ -d "$state/.disk-sweep.running" ] || fail "the killed sweep left no claim"
  ! grep -q 'disk-space' "$state/.wake-queue" 2>/dev/null || fail "the alert was queued before the kill"
  cp "$dir/treehouse.real" "$dir/fakebin/treehouse"

  # The next daily sweep is already due when the watcher returns.
  old "$state/.disk-sweep.running"
  old "$state/.last-disk-sweep"
  # A watcher returning from a kill first reports its own downtime and exits.
  for cycle in 1 2; do
    watch_disk "$dir" $((50 * 1024 * 1024)) "$dir/watch2.out" 86400
    pid=$!
    i=0
    while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
    stop_pid "$pid"
    [ "$cycle" = 2 ] || ! grep -q 'check: rearm-resurface' "$dir/watch2.out" || { ack_wakes "$state" || true; continue; }
    break
  done
  [ "$(grep -c 'check: disk-space: disk usage above limit.*data/big 6.14 GB' "$state/.wake-queue")" = 1 ] \
    || fail "the killed sweep's alert was not delivered once: $(cat "$dir/watch2.out")"
  ack_wakes "$state" || fail "could not acknowledge the size alert"

  rm -f "$state/disk-sweep.log"
  watch_disk "$dir" $((50 * 1024 * 1024)) "$dir/watch3.out" 86400
  pid=$!
  wait_for_file "$state/disk-sweep.log" 300 || fail "the due sweep never ran: $(cat "$dir/watch3.out")"
  i=0
  while { [ -d "$state/.disk-sweep.running" ] || [ -e "$state/.disk-sweep.report" ]; } && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
  stop_pid "$pid"
  [ ! -e "$state/.disk-sweep.report" ] || fail "the due sweep's report was not collected"
  ! grep -q 'disk-space' "$state/.wake-queue" 2>/dev/null || fail "the alert was delivered twice"
  pass "a size alert from a killed sweep is delivered exactly once"
}

# The layouts below follow what each tool writes: Swift package checkouts are Git
# repositories beside bare clones, npm links .bin, venv links its interpreter,
# and pytest links its latest run.
xcode_build() {  # <tree> <workspace>
  plist "$1" "$2"
  mkdir -p "$1/Build/Products/Debug" "$1/Build/Intermediates.noindex" \
    "$1/Index.noindex/DataStore" "$1/ModuleCache.noindex" "$1/SourcePackages/repositories" "$1/Logs/Test" \
    "$1/SDKExplicitPrecompiledModules/1A2B" "$1/SDKStatCaches.noindex" "$1/CompilationCache.noindex/generic"
  touch "$1/SDKExplicitPrecompiledModules/1A2B/Foundation-3C4D.pcm" \
    "$1/SDKStatCaches.noindex/macosx27.3-5E6F.sdkstatcache" "$1/CompilationCache.noindex/generic/lock"
  fm_git_init_commit "$1/SourcePackages/checkouts/lib"
  git clone -q --bare "$1/SourcePackages/checkouts/lib" "$1/SourcePackages/repositories/lib-1a2b"
  printf '%s/SourcePackages/checkouts/lib\n' "$1" > "$1/Build/Intermediates.noindex/build-notes.txt"
  ln -s ../../SourcePackages/checkouts/lib "$1/Build/Products/lib"
  xcresult "$1/Logs/Test/Run.xcresult"
}

node_project() {  # <dir>
  mkdir -p "$1/node_modules/pkg" "$1/node_modules/.bin"
  printf '{}\n' > "$1/package.json"
  printf '# pkg\n' > "$1/node_modules/pkg/README.md"
  printf 'cli\n' > "$1/node_modules/pkg/cli.js"
  ln -s ../pkg/cli.js "$1/node_modules/.bin/pkg"
}

venv() {  # <dir>
  mkdir -p "$1/bin" "$1/lib/site-packages/dep"
  touch "$1/pyvenv.cfg" "$1/lib/site-packages/dep/LICENSE.txt"
  ln -s /bin/sh "$1/bin/python"
}

pytest_tmp() {  # <parent>
  mkdir -p "$1/pytest-of-me/pytest-0/test_a0" "$1/pytest-of-me/pytest-1"
  printf 'x\n' > "$1/pytest-of-me/pytest-0/test_a0/report.md"
  ln -s "$1/pytest-of-me/pytest-1" "$1/pytest-of-me/pytest-current"
}

test_output_modes() {
  local dir home task out path cache scratch
  dir=$(make_case output)
  home="$dir/home"
  task="$home/data/closed"
  scratch="$dir/scratch"
  cache="$dir/temp/closed-cache"
  mkdir -p "$task" "$scratch" "$dir/wt" "$dir/outside"
  touch "$dir/outside/keep"
  xcode_build "$task/build" "$dir/App.xcodeproj"
  node_project "$task/app"
  venv "$task/env"
  ln -s "$dir/outside" "$task/env/lib/outside"
  pytest_tmp "$task"
  mkdir -p "$task/device.logarchive/Persist" "$task/unrelated/node_modules" "$task/unrelated/CompilationCache.noindex" "$task/fake.logarchive" \
    "$task/basetemp/test_a0" "$task/mixed/pytest-of-me/pytest-0"
  touch "$task/device.logarchive/Info.plist" "$task/device.logarchive/Persist/0001.tracev3" \
    "$task/pyvenv.cfg" "$task/mixed/pytest-of-me/saved.db"
  printf 'built in data/closed/build, ran data/closed/env/bin/python\n' > "$task/report.md"
  venv "$home/data/live/env"
  venv "$home/data/archived/env"
  venv "$home/data/unknown/env"
  printf '## In flight\n- [ ] live\n## Done\n- [x] closed\n- [x] live\n' > "$home/data/backlog.md"
  printf '## Archived 2026-12-27\n- [x] archived - old output\n' > "$home/data/done-archive.md"
  touch "$home/state/live.meta"

  mkdir -p "$cache/Build"
  plist "$cache" "$dir/wt/App.xcodeproj"
  printf 'delete\ninvalid\n' > "$home/config/task-output-cleanup"
  run_sweep "$dir" --task-output >/dev/null 2>&1 && fail "malformed config enabled the listing"
  run_sweep "$dir" --clean-task-output closed >/dev/null 2>&1 && fail "malformed config enabled output cleanup"
  FM_DISK_TASK_OUTPUT=merged run_sweep "$dir" --cleanup-task closed "$dir/wt" >/dev/null 2>&1 || fail "malformed config stopped cache cleanup"
  [ ! -e "$cache" ] || fail "malformed config kept a task cache"
  [ -d "$task/env" ] || fail "malformed config deleted output"

  mkdir -p "$cache/Build"
  plist "$cache" "$dir/wt/App.xcodeproj"
  printf 'list\n' > "$home/config/task-output-cleanup"
  FM_DISK_TASK_OUTPUT=merged run_sweep "$dir" --cleanup-task closed "$dir/wt" >/dev/null || fail "cache cleanup failed in list mode"
  [ ! -e "$cache" ] || fail "list mode kept a task cache"
  out=$(TMPDIR="$scratch" run_sweep "$dir" --clean-task-output closed) || fail "list failed"
  for path in build/Build build/SourcePackages build/Index.noindex build/ModuleCache.noindex \
    build/SDKExplicitPrecompiledModules build/SDKStatCaches.noindex build/CompilationCache.noindex \
    env app/node_modules device.logarchive pytest-of-me; do
    assert_contains "$out" "$task/$path (" "list missed $path"
    [ -d "$task/$path" ] || fail "list deleted $path"
  done
  assert_contains "$out" "; skipped 0" "list refused realistic output"
  grep -Eq 'would remove=Python virtual environment.*bytes=[0-9]' "$home/state/disk-sweep.log" || fail "no durable size or reason"
  [ -z "$(ls -A "$scratch")" ] || fail "cleanup left scratch files: $(ls -A "$scratch")"

  printf 'delete\n' > "$home/config/task-output-cleanup"
  FM_DISK_TASK_OUTPUT=list run_sweep "$dir" --clean-task-output closed >/dev/null || fail "listing proof failed after mode change"
  [ -d "$task/env" ] || fail "a listing proof authorized deletion after the mode changed"
  run_sweep "$dir" --task-output --apply >/dev/null 2>&1 && fail "listing accepted --apply"
  out=$(TMPDIR="$scratch" run_sweep "$dir" --task-output) || fail "listing failed"
  assert_contains "$out" "archived/env" "archive missed"
  assert_not_contains "$out" "unknown/env" "listing included an unknown task"
  assert_not_contains "$out" "live/env" "listing included a live task"
  [ -z "$(ls -A "$scratch")" ] || fail "listing left scratch files: $(ls -A "$scratch")"
  run_sweep "$dir" --apply --watcher >/dev/null || fail "daily sweep failed"
  [ -d "$task/env" ] && [ -d "$home/data/archived/env" ] || fail "listing or daily sweep removed task output"

  run_sweep "$dir" --cleanup-task closed "$dir/wt" >/dev/null || fail "unproven cleanup failed"
  [ -d "$task/env" ] || fail "cleanup without a merge proof removed output"
  FM_DISK_TASK_OUTPUT="secondmate task" run_sweep "$dir" --cleanup-task closed "" >/dev/null || fail "secondmate cleanup failed"
  [ -d "$task/env" ] || fail "secondmate cleanup removed output"
  assert_grep 'kept=closed	reason=secondmate task' "$home/state/disk-sweep.log" "kept output has no recorded reason"
  FM_DISK_TASK_OUTPUT=merged run_sweep "$dir" --cleanup-task closed "$dir/wt" >/dev/null || fail "merged cache cleanup failed"
  [ -d "$task/env" ] || fail "cache cleanup removed task output while teardown waits for it"

  touch "$home/state/closed.meta"
  run_sweep "$dir" --clean-task-output closed >/dev/null 2>&1 && fail "a relaunched task was cleaned"
  [ -d "$task/env" ] && [ -d "$task/build/Build" ] || fail "a relaunched task lost output"
  assert_grep 'task=closed	reason=task has a live record' "$home/state/disk-sweep.log" "relaunch refusal has no recorded reason"
  rm "$home/state/closed.meta"

  out=$(run_sweep "$dir" --clean-task-output closed) || fail "output cleanup failed"
  for path in build/Build build/SourcePackages build/Index.noindex build/ModuleCache.noindex \
    build/SDKExplicitPrecompiledModules build/SDKStatCaches.noindex build/CompilationCache.noindex \
    env app/node_modules device.logarchive pytest-of-me; do
    [ ! -e "$task/$path" ] || fail "did not remove $path: $out"
  done
  assert_contains "$out" "from 11 cache path(s); skipped 0" "totals omitted task output"
  assert_not_contains "$out" "freed 0 B" "totals omitted freed task output"
  [ -f "$task/build/Logs/Test/Run.xcresult/Info.plist" ] && [ -f "$task/build/info.plist" ] || fail "removed build evidence"
  [ -f "$dir/outside/keep" ] || fail "followed a link out of the output"
  [ -f "$task/report.md" ] && [ -f "$task/app/package.json" ] && [ -f "$task/pyvenv.cfg" ] \
    && [ -d "$task/unrelated/node_modules" ] && [ -d "$task/unrelated/CompilationCache.noindex" ] && [ -d "$task/fake.logarchive" ] && [ -d "$task/basetemp/test_a0" ] \
    && [ -f "$task/mixed/pytest-of-me/saved.db" ] || fail "removed evidence or a name-only match"
  [ -d "$home/data/archived/env" ] && [ -d "$home/data/live/env" ] && [ -d "$home/data/unknown/env" ] \
    || fail "teardown removed another task's output"
  pass "landed teardown removes only tool-owned output, and every other mode only lists it"
}

test_output_protection() {
  local dir home task name out
  dir=$(make_case protect)
  home="$dir/home"
  task="$home/data/closed"
  fm_git_init_commit "$home" || fail "home git fixture"
  printf 'delete\n' > "$home/config/task-output-cleanup"
  for name in tracked target referenced live-ref in-use command clean repo/env review-notes/env; do
    venv "$task/$name"
  done
  xcode_build "$task/used-build" "$dir/App.xcodeproj"
  xcode_build "$task/cited-build" "$dir/App.xcodeproj"
  git -C "$home" add -f data/closed/tracked/pyvenv.cfg || fail "tracked fixture"
  ln -s "$task/target/pyvenv.cfg" "$task/reference"
  mkdir -p "$dir/elsewhere"
  venv "$dir/elsewhere/env"
  ln -s "$dir/elsewhere/env" "$task/linked"
  mkdir -p "$home/data/other/sub"
  printf 'data/closed/referenced/pyvenv.cfg\n' > "$home/data/other/sub/report.md"
  printf 'compare data/closed/cited-build\n' > "$home/data/other/brief.md"
  printf 'path=%s/live-ref\n' "$task" > "$home/state/other.meta"
  fm_git_init_commit "$task/repo" || fail "repo fixture"
  out=$(FM_FAKE_PS_PATH="$task/command/pyvenv.cfg -derivedDataPath $task/used-build" \
    run_sweep "$dir" --clean-task-output closed) || fail "cleanup failed"
  [ ! -e "$task/clean" ] || fail "control was not removed: $out"
  for name in tracked target referenced live-ref in-use command repo/env review-notes/env; do
    [ -f "$task/$name/pyvenv.cfg" ] || fail "removed protected path $name"
  done
  for name in used-build cited-build; do
    [ -d "$task/$name/Build" ] && [ -d "$task/$name/SourcePackages" ] || fail "removed part of $name"
  done
  [ -L "$task/linked" ] && [ -f "$dir/elsewhere/env/pyvenv.cfg" ] || fail "removed or followed a linked candidate"
  assert_contains "$out" "tracked by Git" "missing tracked refusal"
  assert_contains "$out" "symlink target" "missing reference refusal"
  assert_contains "$out" "in use" "missing in-use refusal"
  assert_not_contains "$out" "; skipped 0" "totals omitted refusals"

  venv "$task/untested"
  FM_FAKE_LSOF_FAIL=1 run_sweep "$dir" --clean-task-output closed >/dev/null || fail "unavailable lsof"
  [ -f "$task/untested/pyvenv.cfg" ] || fail "missing process proof allowed deletion"
  printf '#!/usr/bin/env bash\nexit 124\n' > "$dir/fakebin/du"
  chmod +x "$dir/fakebin/du"
  out=$(run_sweep "$dir" --clean-task-output closed) || fail "unavailable sizing"
  [ ! -e "$task/untested" ] || fail "an unfinished size measurement blocked deletion"
  assert_contains "$out" "removed path(s) of unmeasured size" "unmeasured removal was not reported"
  pass "tool-owned output survives Git tracking, links, other tasks' references and process use"
}

# The oracle is the owner's rule: reports, notes and screenshots stay.
test_output_keeps_files_saved_beside_an_environment() {
  local dir home task out name
  dir=$(make_case venv-extras)
  home="$dir/home"
  task="$home/data/closed"
  fm_git_init_commit "$home" || fail "home git fixture"
  printf 'delete\n' > "$home/config/task-output-cleanup"
  for name in memo shot scripted late clean; do venv "$task/$name"; done
  mkdir -p "$task/clean/include" "$task/clean/share"
  ln -s lib "$task/clean/lib64"
  touch "$task/clean/.gitignore" "$task/clean/CACHEDIR.TAG" "$task/clean/.lock"
  touch "$task/memo/notes.md" "$task/shot/results.png" "$task/scripted/run.py"
  node_project "$task/scripted/web"
  # Git runs inside the final proof, after the first structure check.
  cat > "$dir/fakebin/git" <<SH
#!/usr/bin/env bash
case "\$*" in *ls-files*data/closed/late) touch "$task/late/notes.md" ;; esac
PATH=\${PATH#"$dir/fakebin:"} exec git "\$@"
SH
  chmod +x "$dir/fakebin/git"
  out=$(run_sweep "$dir" --clean-task-output closed) || fail "cleanup failed"
  [ ! -e "$task/clean" ] || fail "a clean environment was kept: $out"
  [ -f "$task/memo/notes.md" ] && [ -f "$task/shot/results.png" ] && [ -f "$task/scripted/run.py" ] \
    || fail "removed a file saved beside an environment: $out"
  [ -f "$task/late/notes.md" ] || fail "removed a note added after the listing: $out"
  for name in memo shot scripted late; do
    [ -f "$task/$name/pyvenv.cfg" ] && [ -d "$task/$name/lib" ] || fail "removed part of $name: $out"
  done
  [ -d "$task/scripted/web/node_modules" ] || fail "removed output inside a kept environment: $out"
  for name in memo/notes.md shot/results.png scripted/run.py; do
    grep "path=$task/${name%/*}	" "$home/state/disk-sweep.log" | grep -q "skipped=.*reason=.*'${name#*/}'" \
      || fail "no recorded reason for keeping $name: $(cat "$home/state/disk-sweep.log")"
  done
  pass "an environment holding anything its tool did not create is kept whole"
}

test_output_budget_records_leftovers() {
  local dir home task out name kept=0 started
  dir=$(make_case budget)
  home="$dir/home"
  task="$home/data/closed"
  printf '## Done\n- [x] closed\n' > "$home/data/backlog.md"
  printf 'delete\n' > "$home/config/task-output-cleanup"
  for name in one two three; do venv "$task/$name"; done
  cat > "$dir/fakebin/du" <<SH
#!/usr/bin/env bash
if [ -e "$dir/sized" ]; then sleep 60; fi
touch "$dir/sized"
printf '4\t%s\n' "\$2"
SH
  chmod +x "$dir/fakebin/du"
  started=$SECONDS
  out=$(FM_DISK_OUTPUT_BUDGET=8 run_sweep "$dir" --clean-task-output closed) || fail "an expired budget failed the step"
  [ $((SECONDS - started)) -lt 30 ] || fail "the step outlived its budget"
  for name in one two three; do [ ! -f "$task/$name/pyvenv.cfg" ] || kept=$((kept + 1)); done
  [ "$kept" = 2 ] || fail "expected one removal before the budget ended, kept $kept: $out"
  [ "$(grep -c 'skipped=Python virtual environment.*reason=time budget spent' "$home/state/disk-sweep.log")" = 2 ] \
    || fail "leftovers were not recorded: $(cat "$home/state/disk-sweep.log")"
  assert_grep 'removed=1	skipped=2' "$home/state/disk-sweep.log" "totals were not recorded"
  rm "$dir/sized"
  cat > "$dir/fakebin/du" <<'SH'
#!/usr/bin/env bash
printf '4\t%s\n' "$2"
SH
  out=$(run_sweep "$dir" --task-output) || fail "listing failed"
  [ "$(printf '%s\n' "$out" | grep -c '^would remove Python')" = 2 ] || fail "listing lost the leftovers: $out"
  pass "one total budget bounds a task's output step and records what it left"
}

test_output_alerts() {
  local dir home out
  dir=$(make_case sizes)
  home="$dir/home"
  mkdir -p "$home/data/big" "$home/data/small"
  cat > "$dir/fakebin/du" <<'SH'
#!/usr/bin/env bash
case "$2" in
  */home) size=${FM_HOME_KIB:-30000000} ;;
  */big) size=${FM_BIG_KIB:-6000000} ;;
  */t[1-7]) size=${FM_TASK_KIB:-100} ;;
  *) size=100 ;;
esac
[ "$size" != unknown ] || exit 1
printf '%s\t%s\n' "$size" "$2"
SH
  chmod +x "$dir/fakebin/du"
  out=$(run_sweep "$dir" --apply --watcher)
  assert_contains "$out" "wake: disk usage above limit, home 30.72 GB" "missing home size"
  assert_contains "$out" "data/big 6.14 GB" "missing largest task"
  out=$(run_sweep "$dir" --apply --watcher)
  assert_not_contains "$out" "wake:" "unchanged alert repeated"
  out=$(FM_BIG_KIB=unknown run_sweep "$dir" --apply --watcher)
  assert_contains "$out" "unknown size for data/big" "missing unknown measurement"
  out=$(run_sweep "$dir" --apply --watcher)
  assert_not_contains "$out" "wake:" "unknown cleared the alert"
  out=$(FM_BIG_KIB=8000000 run_sweep "$dir" --apply --watcher)
  assert_contains "$out" "wake:" "growth did not alert"
  out=$(FM_HOME_KIB=100 FM_BIG_KIB=100 run_sweep "$dir" --apply --watcher)
  assert_not_contains "$out" "wake:" "recovery alerted"
  out=$(FM_HOME_KIB=100 run_sweep "$dir" --apply --watcher)
  assert_contains "$out" "wake:" "task-only recurrence did not alert"
  out=$(FM_BIG_KIB=100 run_sweep "$dir" --apply --watcher)
  assert_contains "$out" "wake:" "home-only recurrence did not alert"

  out=$(FM_HOME_KIB=100 FM_BIG_KIB=100 run_sweep "$dir" --apply --watcher)
  assert_not_contains "$out" "wake:" "second recovery alerted"
  mkdir -p "$home/data/t1" "$home/data/t2" "$home/data/t3" "$home/data/t4" "$home/data/t5" "$home/data/t6" "$home/data/t7"
  out=$(FM_HOME_KIB=unknown FM_BIG_KIB=100 FM_TASK_KIB=4000000 run_sweep "$dir" --apply --watcher)
  assert_contains "$out" "wake: disk usage above limit, home at least 28.67 GB" "unmeasured home hid its measured tasks"
  out=$(FM_HOME_KIB=unknown FM_BIG_KIB=100 FM_TASK_KIB=4000000 run_sweep "$dir" --apply --watcher)
  assert_not_contains "$out" "wake:" "unchanged lower bound repeated"

  dir=$(make_case regrow)
  home="$dir/home"
  mkdir -p "$home/data/big"
  cp "$TMP_ROOT/sizes/fakebin/du" "$dir/fakebin/du"
  out=$(FM_HOME_KIB=234000000 FM_BIG_KIB=20000000 run_sweep "$dir" --apply --watcher)
  assert_contains "$out" "wake:" "large home did not alert"
  out=$(FM_HOME_KIB=30000000 FM_BIG_KIB=6000000 run_sweep "$dir" --apply --watcher)
  assert_not_contains "$out" "wake:" "shrinking alerted"
  out=$(FM_HOME_KIB=33000000 FM_BIG_KIB=6000000 run_sweep "$dir" --apply --watcher)
  assert_not_contains "$out" "wake:" "growth below 20 percent alerted"
  out=$(FM_HOME_KIB=37000000 FM_BIG_KIB=6000000 run_sweep "$dir" --apply --watcher)
  assert_contains "$out" "wake:" "home regrowth after a partial cleanup went unreported"
  out=$(FM_HOME_KIB=37000000 FM_BIG_KIB=20000000 run_sweep "$dir" --apply --watcher)
  assert_contains "$out" "wake:" "task regrowth after a partial cleanup went unreported"

  dir=$(make_case linked-home)
  mkdir -p "$dir/real"
  mv "$dir/home" "$dir/real/home"
  ln -s "$dir/real/home" "$dir/home"
  cat > "$dir/fakebin/du" <<'SH'
#!/usr/bin/env bash
if [ -L "$2" ]; then size=0; else size=40000000; fi
printf '%s\t%s\n' "$size" "$2"
SH
  chmod +x "$dir/fakebin/du"
  out=$(run_sweep "$dir" --apply --watcher)
  assert_contains "$out" "wake: disk usage above limit, home 40.96 GB" "a home reached through a link was not measured"
  pass "daily alerts track growth, unknowns and recovery independently"
}

test_output_modes
test_output_protection
test_output_keeps_files_saved_beside_an_environment
test_output_budget_records_leftovers
test_output_alerts
test_task_cleanup_rules
test_secondmate_cleanup_without_a_worktree
test_cleanup_after_the_home_is_retired_writes_nothing_back
test_unmeasurable_size_is_not_reported_as_zero
test_orphan_sweep_rules_and_default_dry_run
test_usage_cache_attributes_each_slot_to_its_own_project
test_usage_cache_never_publishes_unfinished_probes
test_low_disk_thresholds
test_watcher_wakes_once_and_collects_detached_sweep
test_size_alert_survives_a_killed_sweep
