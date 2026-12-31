#!/usr/bin/env bash
# fm-disk-sweep.sh - bounded disk and size warnings, conservative cache cleanup,
# and opt-in cleanup of merged tasks' output.
#
# Public modes:
#   fm-disk-sweep.sh                         Dry-run the orphan sweep.
#   fm-disk-sweep.sh --apply                 Apply the orphan sweep.
#   fm-disk-sweep.sh --check [--watcher]     Print only a low-disk warning.
#   fm-disk-sweep.sh --cleanup-task <id> <worktree>
#                                             Remove one landed task's caches.
#   fm-disk-sweep.sh --task-output            List closed tasks' output in this home.
#   fm-disk-sweep.sh --clean-task-output <id>
#                                             List or remove one merged task's output.
#
# config/task-output-cleanup opts in to merged ship output listing or cleanup
# (docs/configuration.md). Teardown passes its merge proof to both task modes in
# FM_DISK_TASK_OUTPUT: "merged", "list" for a listing-only proof, or a keep reason.
# --clean-task-output takes that proof as given, so only teardown calls it, for
# merged work, detached and after its last lock is released. It refuses a task
# with a live record, removes output only when the config says "delete", does
# nothing for a "list" proof unless the config still says "list", and
# stops after one total budget of 15 minutes, recording what is left as skipped.
# --task-output never removes anything. The daily watcher sweep always measures
# the home and its tasks for size warnings and never removes task data. Output
# cleanup requires python3 and git; size warnings require python3.
#
# The orphan sweep removes only two categories:
#   - structurally recognized task-named Xcode caches below the configured
#     system temporary roots, older than 24 hours, whose task is known to this
#     home but is no longer live; and
#   - Xcode DerivedData entries older than seven days whose WorkspacePath is
#     attributable to a project in this home - below `projects/<name>`, or at
#     `<treehouse-pool-root>/<slot>/<name>` - and is missing or is a Treehouse
#     slot that Treehouse reports available.
# It is a dry run unless --apply is present.
#
# Task cleanup is called only after fm-teardown.sh's landed-work gates and
# process reap. It removes recognized task-named temp caches, the exact recorded
# task temp root, this home's per-launch temp namespace, and DerivedData whose
# WorkspacePath is the returned worktree or lies inside it. Nothing inside a
# task worktree is ever removed. The temp root and the launch namespace are
# created by this fleet for this task alone and are named exactly, so teardown
# removes them on its own authority; every other candidate is inferred from a
# path this script did not create and carries the full proof below.
#
# Safety contract:
#   - every candidate is proved below an allowed root before rm, with a fresh
#     proof after all other probes for task output;
#   - a task id matches a temp entry's or its parent's name only as a whole
#     token delimited by start/end or one of - _ . +; teardown skips a cache
#     also named for another live task, and the sweep requires every task id
#     the name carries to be known here and not live;
#   - symlinks, root directories, malformed globs, and candidates without
#     structural or plist provenance are skipped;
#   - for an inferred candidate, lsof and ps must both complete and prove no
#     running process has the path (or anything below it) open or in its
#     command line; a missing tool, timeout, or read error skips. One
#     whole-system lsof listing is reused for at most ten seconds, because a
#     per-tree `lsof +D` walk of a multi-GiB DerivedData entry is slower than
#     any useful bound;
#   - temp candidates require a DerivedData layout (Build/ plus info.plist),
#     whose WorkspacePath must identify the task worktree (teardown) or one of
#     this home's projects (sweep);
#   - simulator runtimes and Treehouse pool slots are never deleted here.
#
# Durable local records. Task cleanup never creates the state directory it
# writes into: a remote secondmate's retirement runs this cleanup after
# removing the home whose own state directory it was told to record in
# (bin/fm-remote-secondmate-control.sh retire), and a record must not
# resurrect that retired home.
#   state/disk-sweep.log      One totals row per sweep or task cleanup, plus one
#                             row per removed path, task output result, or
#                             reason for keeping task output.
#   state/disk-usage.cache    Best-effort current-home consumer attribution.
#   state/.disk-space-critical-woke
#                             Throttles the critical wake to one per six hours
#                             while space stays critical; removed on recovery.
#   state/.disk-output-alert  Size alert baseline for each over-limit folder.
#
# Test-only path seams:
#   FM_DISK_TEMP_ROOTS         Colon-separated temporary roots.
#   FM_DISK_DERIVED_DATA_ROOT  Xcode DerivedData root.
#   FM_DISK_IN_USE_TIMEOUT     Bound for each lsof or ps listing (default 10 seconds).
#   FM_DISK_SCAN_TIMEOUT       Per-size/treehouse probe bound (default 3 seconds;
#                              the watcher's detached daily sweep raises it).
#                              Task output size and file probes use a fixed
#                              120 second bound instead.
#   FM_DISK_OUTPUT_BUDGET      Total --clean-task-output bound (default 900 seconds).
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
OUTPUT_CONFIG="$CONFIG/task-output-cleanup"
OUTPUT_MODE=
PROJECTS="${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}"
TEMP_ROOTS=${FM_DISK_TEMP_ROOTS:-/tmp:/private/tmp}
DERIVED_ROOT=${FM_DISK_DERIVED_DATA_ROOT:-$HOME/Library/Developer/Xcode/DerivedData}
IN_USE_TIMEOUT=${FM_DISK_IN_USE_TIMEOUT:-10}
SCAN_TIMEOUT=${FM_DISK_SCAN_TIMEOUT:-3}
OUTPUT_TIMEOUT=120
OUTPUT_BUDGET=${FM_DISK_OUTPUT_BUDGET:-900}
WARN_GB=20
WAKE_GB=10
APPLY=0
WATCHER=0
MODE=sweep
TASK_ID=
TASK_WORKTREE=
TASK_TMP=${FM_DISK_TASK_TMP:-}
SAFE_FREED=0
SAFE_UNSIZED=0
SAFE_REMOVED=0
SAFE_SKIPPED=0
SWEEP_CANDIDATES=0
AVAILABLE_WORKTREES=
ALL_WORKTREES=
KNOWN_IDS=
LIVE_IDS=
OPEN_FILES=
OPEN_FILES_AT=0
USAGE_CACHE_TMP=
USAGE_PARTIAL_MARK='#partial'

# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

cleanup_scratch() {
  rm -f "$OPEN_FILES" "$KNOWN_IDS" "$LIVE_IDS" "$AVAILABLE_WORKTREES" "$ALL_WORKTREES" \
    "$USAGE_CACHE_TMP" "${USAGE_CACHE_TMP:+$USAGE_CACHE_TMP.sum}" \
    2>/dev/null || true
}
# The watcher's detached sweep is bounded by a process-group TERM then KILL
# (bin/fm-timeout-lib.sh), so the scratch cleanup cannot rely on EXIT alone.
trap cleanup_scratch EXIT
trap 'cleanup_scratch; exit 130' INT
trap 'cleanup_scratch; exit 143' TERM
trap 'cleanup_scratch; exit 129' HUP

usage() {
  sed -n '2,/^set -u$/p' "$0" | sed 's/^# \{0,1\}//; $d'
}

case "${1:-}" in
  '') ;;
  --apply) APPLY=1; shift ;;
  --check) MODE=check; shift ;;
  --task-output) MODE=task-output; shift ;;
  --clean-task-output)
    MODE=clean-task-output
    shift
    TASK_ID=${1:-}
    shift "$(( $# < 1 ? $# : 1 ))"
    ;;
  --cleanup-task)
    MODE=cleanup-task
    shift
    TASK_ID=${1:-}
    TASK_WORKTREE=${2:-}
    shift "$(( $# < 2 ? $# : 2 ))"
    ;;
  -h|--help) usage; exit 0 ;;
  *) echo "fm-disk-sweep: unknown argument: $1" >&2; usage >&2; exit 2 ;;
esac
if [ "${1:-}" = --watcher ]; then WATCHER=1; shift; fi
[ "$#" -eq 0 ] || { echo "fm-disk-sweep: unexpected argument: $1" >&2; exit 2; }

case "$MODE" in
  cleanup-task|clean-task-output)
    case "$TASK_ID" in ''|*[!A-Za-z0-9._-]*) echo "fm-disk-sweep: invalid task id" >&2; exit 2 ;; esac
    ;;
esac
case "$MODE" in cleanup-task|task-output|clean-task-output) READ_OUTPUT_CONFIG=1 ;; *) READ_OUTPUT_CONFIG=0 ;; esac
if [ "$READ_OUTPUT_CONFIG" = 1 ] && { [ -e "$OUTPUT_CONFIG" ] || [ -L "$OUTPUT_CONFIG" ]; }; then
  if [ -f "$OUTPUT_CONFIG" ] && [ ! -L "$OUTPUT_CONFIG" ]; then
    for value in list delete; do
      if printf '%s\n' "$value" | cmp -s - "$OUTPUT_CONFIG" || printf '%s' "$value" | cmp -s - "$OUTPUT_CONFIG"; then
        OUTPUT_MODE=$value
        break
      fi
    done
  fi
  if [ -z "$OUTPUT_MODE" ]; then
    echo "fm-disk-sweep: task output cleanup is off: set $OUTPUT_CONFIG to list or delete, or remove it to opt out" >&2
  fi
fi
if [ "$READ_OUTPUT_CONFIG" = 1 ] && [ "$MODE" != cleanup-task ] && [ -z "$OUTPUT_MODE" ]; then
  echo "fm-disk-sweep: enable $OUTPUT_CONFIG with list or delete" >&2
  exit 2
fi

case "$IN_USE_TIMEOUT" in ''|*[!0-9]*|0) IN_USE_TIMEOUT=10 ;; esac
case "$SCAN_TIMEOUT" in ''|*[!0-9]*|0) SCAN_TIMEOUT=3 ;; esac
case "$OUTPUT_BUDGET" in ''|*[!0-9]*|0) OUTPUT_BUDGET=900 ;; esac

epoch_now() { date +%s; }

real_dir() {  # <directory>
  [ -d "$1" ] || return 1
  CDPATH='' cd -- "$1" 2>/dev/null && pwd -P
}

path_under() {  # <path> <root>, strict descendant
  local path=$1 root=$2
  [ -n "$path" ] && [ -n "$root" ] || return 1
  case "$path" in "$root"/*) return 0 ;; esac
  return 1
}

path_at_or_under() {  # <path> <root>, the root itself or a descendant
  local path=$1 root=$2
  [ -n "$path" ] && [ -n "$root" ] || return 1
  [ "$path" = "$root" ] && return 0
  path_under "$path" "$root"
}

stat_mtime() {
  if [ "$(uname)" = Darwin ]; then
    /usr/bin/stat -f %m "$1" 2>/dev/null
  else
    stat -c %Y "$1" 2>/dev/null
  fi
}

older_than() {  # <path> <seconds>
  local mtime now age
  mtime=$(stat_mtime "$1") || return 1
  case "$mtime" in ''|*[!0-9]*) return 1 ;; esac
  now=$(epoch_now)
  age=$((now - mtime))
  [ "$age" -ge "$2" ]
}

human_bytes() {
  awk -v n="${1:-0}" 'BEGIN {
    split("B KiB MiB GiB TiB", u, " "); i=1;
    while (n >= 1024 && i < 5) { n /= 1024; i++ }
    if (i == 1) printf "%d %s", n, u[i]; else printf "%.1f %s", n, u[i]
  }'
}

size_bytes() {  # <path>, best effort and bounded
  local out rc=0
  out=$(fm_run_timed "$SCAN_TIMEOUT" du -sk "$1" 2>/dev/null) || rc=$?
  [ "$rc" -eq 0 ] || { printf '0\n'; return 1; }
  out=${out%%[[:space:]]*}
  case "$out" in ''|*[!0-9]*) printf '0\n'; return 1 ;; esac
  printf '%s\n' "$((out * 1024))"
}

plist_workspace() {  # <entry>
  local plist value
  for plist in "$1/info.plist" "$1/Info.plist"; do
    [ -f "$plist" ] && [ ! -L "$plist" ] || continue
    if command -v plutil >/dev/null 2>&1; then
      value=$(plutil -extract WorkspacePath raw -o - "$plist" 2>/dev/null || true)
      [ -n "$value" ] && { printf '%s\n' "$value"; return 0; }
    fi
    value=$(perl -0777 -ne '
      if (m{<key>\s*WorkspacePath\s*</key>\s*<string>(.*?)</string>}s) {
        $v=$1; $v =~ s/&amp;/&/g; $v =~ s/&lt;/</g; $v =~ s/&gt;/>/g;
        print $v; exit 0;
      }
    ' "$plist" 2>/dev/null || true)
    [ -n "$value" ] && { printf '%s\n' "$value"; return 0; }
  done
  return 1
}

recognized_xcode_cache() {  # <directory>
  local dir=$1
  [ -d "$dir" ] && [ ! -L "$dir" ] || return 1
  [ -d "$dir/Build" ] && [ ! -L "$dir/Build" ] \
    && [ -f "$dir/info.plist" ] && [ ! -L "$dir/info.plist" ]
}

temp_cache_candidates() {  # <real-temp-root>; prints outermost recognized caches
  local root=$1 hit dir
  # Locate cache structure directly instead of testing every temp directory.
  find "$root" -xdev -mindepth 1 -maxdepth 5 \
    -type d -name Build -prune -print0 2>/dev/null \
    | while IFS= read -r -d '' hit; do
        case "$hit" in *$'\n'*|*$'\r'*) continue ;; esac
        dir=${hit%/Build}
        recognized_xcode_cache "$dir" && printf '%s\n' "$dir"
      done \
    | LC_ALL=C sort -u \
    | awk '{
        for (i = 1; i <= n; i++) if (index($0, kept[i] "/") == 1) next
        kept[++n] = $0; print
      }'
}

workspace_project() {  # <WorkspacePath>; prints a current-home project name
  local workspace=$1 project name root slot pool rest
  [ -n "$workspace" ] || return 1
  root=$(real_dir "$PROJECTS" 2>/dev/null || true)
  if [ -n "$root" ]; then
    for project in "$PROJECTS"/*; do
      [ -d "$project" ] && [ ! -L "$project" ] || continue
      name=$(basename "$project")
      if path_under "$workspace" "$root/$name"; then
        printf '%s\n' "$name"
        return 0
      fi
    done
  fi
  # A Treehouse slot path this home knows proves its own pool root; only
  # <pool-root>/<slot>/<project> below one of those roots is attributable.
  [ -n "$ALL_WORKTREES" ] && [ -f "$ALL_WORKTREES" ] || return 1
  while IFS= read -r slot; do
    [ -n "$slot" ] || continue
    pool=$(dirname "$(dirname "$slot")")
    case "$pool" in ''|.|/) continue ;; esac
    path_under "$workspace" "$pool" || continue
    rest=${workspace#"$pool"/}
    case "$rest" in */*) ;; *) continue ;; esac
    name=${rest#*/}; name=${name%%/*}
    [ -n "$name" ] || continue
    [ -d "$PROJECTS/$name" ] && [ ! -L "$PROJECTS/$name" ] || continue
    printf '%s\n' "$name"
    return 0
  done < "$ALL_WORKTREES"
  return 1
}

cache_matches_worktree() {  # <cache> <worktree>
  local workspace
  workspace=$(plist_workspace "$1") || return 1
  path_at_or_under "$workspace" "$2"
}

command_line_uses_path() {  # <path> [alias]; 0 means in use, 1 means clean, 2 unknown
  local out rc=0
  out=$(fm_run_timed "$IN_USE_TIMEOUT" ps -axo pid=,command= 2>/dev/null) || rc=$?
  [ "$rc" -eq 0 ] || return 2
  printf '%s\n' "$out" | awk -v self="$$" -v parent="$PPID" -v p="$1" -v q="${2:-$1}" '
    {
      pid=$1; sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "", $0)
      if (pid != self && pid != parent && (index($0, p) != 0 || index($0, q) != 0)) found=1
    }
    END { exit(found ? 0 : 1) }
  '
}

open_files_snapshot() {  # refreshes the whole-system lsof name listing
  local now rc=0
  now=$(epoch_now)
  if [ -n "$OPEN_FILES" ] && [ -s "$OPEN_FILES" ] && [ $((now - OPEN_FILES_AT)) -lt 10 ]; then
    return 0
  fi
  command -v lsof >/dev/null 2>&1 || return 1
  if [ -z "$OPEN_FILES" ]; then
    OPEN_FILES=$(mktemp "${TMPDIR:-/tmp}/fm-disk-open.XXXXXX") || { OPEN_FILES=; return 1; }
  fi
  fm_run_timed "$IN_USE_TIMEOUT" lsof -nP -w -Fn > "$OPEN_FILES" 2>/dev/null || rc=$?
  # An empty listing proves nothing: something always has files open.
  if [ "$rc" -ne 0 ] || [ ! -s "$OPEN_FILES" ]; then
    : > "$OPEN_FILES"
    return 1
  fi
  OPEN_FILES_AT=$now
}

path_is_open() {  # <real-path>; 0 means in use, 1 means clean, 2 unknown
  open_files_snapshot || return 2
  awk -v p="$1" '
    /^n/ { name = substr($0, 2); if (name == p || index(name, p "/") == 1) { found = 1; exit } }
    END { exit(found ? 0 : 1) }
  ' "$OPEN_FILES"
}

canonical_path() {  # <existing non-symlink path>; resolves its parent
  local base parent
  base=$(basename "$1")
  parent=$(real_dir "$(dirname "$1")") || return 1
  printf '%s/%s\n' "$parent" "$base"
}

allowed_candidate() {  # <path> <colon-separated-roots>
  local path=$1 roots=$2 resolved root root_real old_ifs data_real
  [ -e "$path" ] && [ ! -L "$path" ] || return 1
  case "$path" in *$'\n'*|*$'\r'*|*$'\t'*) return 1 ;; esac
  resolved=$(canonical_path "$path") || return 1
  # Even a misconfigured temp root must never give the daily sweep authority
  # over task data or a parent containing it.
  data_real=$(real_dir "$DATA" 2>/dev/null || true)
  if [ -n "$data_real" ] && { path_at_or_under "$resolved" "$data_real" || path_under "$data_real" "$resolved"; }; then
    return 1
  fi
  old_ifs=$IFS
  IFS=:
  for root in $roots; do
    [ -n "$root" ] || continue
    root_real=$(real_dir "$root" 2>/dev/null || true)
    [ -n "$root_real" ] || continue
    if path_under "$resolved" "$root_real"; then
      IFS=$old_ifs
      return 0
    fi
  done
  IFS=$old_ifs
  return 1
}

safe_remove() {  # <path> <allowed-roots> <label>
  local path=$1 roots=$2 label=$3
  [ -e "$path" ] || return 0
  if ! allowed_candidate "$path" "$roots"; then
    printf 'skip unsafe path outside allowed roots: %s\n' "$path" >&2
    SAFE_SKIPPED=$((SAFE_SKIPPED + 1))
    return 1
  fi
  unused_candidate "$path" "$label" || return 1
  commit_remove "$path" "$label"
}

unused_candidate() {  # <path> <label>
  local path=$1 label=$2 rc real
  # lsof reports resolved paths (/private/tmp, not /tmp), so prove against
  # the canonical spelling and match command lines under either spelling.
  real=$(canonical_path "$path") || real=$path
  if path_is_open "$real"; then
    printf 'skip in-use %s: %s\n' "$label" "$path" >&2
    SAFE_SKIPPED=$((SAFE_SKIPPED + 1))
    return 1
  else
    rc=$?
    if [ "$rc" -ne 1 ]; then
      printf 'skip unprovable-open-state %s: %s\n' "$label" "$path" >&2
      SAFE_SKIPPED=$((SAFE_SKIPPED + 1))
      return 1
    fi
  fi
  if command_line_uses_path "$path" "$real"; then
    printf 'skip command-line-in-use %s: %s\n' "$label" "$path" >&2
    SAFE_SKIPPED=$((SAFE_SKIPPED + 1))
    return 1
  else
    rc=$?
    if [ "$rc" -ne 1 ]; then
      printf 'skip unprovable-process-state %s: %s\n' "$label" "$path" >&2
      SAFE_SKIPPED=$((SAFE_SKIPPED + 1))
      return 1
    fi
  fi
  return 0
}

commit_remove() {  # <path> <label>; the candidate is already proved
  local path=$1 label=$2 bytes sized=1 shown
  # The size probe is bounded and the walk of a multi-GiB tree can outrun it.
  # An unfinished walk is not a measured zero, so it is reported and logged as
  # unknown rather than folded into the freed total.
  bytes=$(size_bytes "$path" 2>/dev/null) || sized=0
  case "$bytes" in ''|*[!0-9]*) bytes=0; sized=0 ;; esac
  if [ "$sized" -eq 1 ]; then shown=$(human_bytes "$bytes"); else shown=unknown; fi
  SWEEP_CANDIDATES=$((SWEEP_CANDIDATES + 1))
  if [ "$APPLY" -eq 0 ]; then
    printf 'would remove %s: %s (%s)\n' "$label" "$path" "$shown"
    return 0
  fi
  if rm -rf -- "$path"; then
    if [ "$sized" -eq 1 ]; then
      SAFE_FREED=$((SAFE_FREED + bytes))
    else
      SAFE_UNSIZED=$((SAFE_UNSIZED + 1))
    fi
    SAFE_REMOVED=$((SAFE_REMOVED + 1))
    printf '%s\tmode=%s\tremoved=%s\tbytes=%s\tpath=%s\n' \
      "$(epoch_now)" "$MODE" "$label" "$shown" "$path" >> "$STATE/disk-sweep.log" 2>/dev/null || true
    return 0
  fi
  printf 'skip removal-failed %s: %s\n' "$label" "$path" >&2
  SAFE_SKIPPED=$((SAFE_SKIPPED + 1))
  return 1
}

unsized_note() {
  [ "$SAFE_UNSIZED" -gt 0 ] || return 0
  printf ' (%s removed path(s) of unmeasured size)' "$SAFE_UNSIZED"
}

# A path this fleet created for exactly this task, named exactly, and handed to
# teardown to retire. Teardown's landed-work gates and process reap are its
# authority, so it carries the allowed-root and symlink re-proof but not the
# whole-system in-use listings, which fail closed and would leak it forever.
remove_owned_root() {  # <path> <allowed-roots> <label>
  local path=$1 roots=$2 label=$3
  [ -e "$path" ] || return 0
  if ! allowed_candidate "$path" "$roots"; then
    printf 'skip unsafe path outside allowed roots: %s\n' "$path" >&2
    SAFE_SKIPPED=$((SAFE_SKIPPED + 1))
    return 1
  fi
  commit_remove "$path" "$label"
}

df_free_record() {  # <path> -> device<TAB>free-kib
  df -Pk "$1" 2>/dev/null | awk 'NR == 2 { print $1 "\t" $4 }'
}

print_cached_consumers() {
  local cache="$STATE/disk-usage.cache" bytes kind label shown=0 partial=0
  [ -f "$cache" ] && [ ! -L "$cache" ] || return 0
  grep -Fxq "$USAGE_PARTIAL_MARK" "$cache" 2>/dev/null && partial=1
  while IFS=$'\t' read -r bytes kind label; do
    case "$bytes" in ''|*[!0-9]*) continue ;; esac
    [ "$bytes" -gt 0 ] || continue
    if [ "$shown" -eq 0 ]; then
      if [ "$partial" -eq 1 ]; then
        printf 'Top attributed consumers for this home (partial: some sizes could not be measured in time):\n'
      else
        printf 'Top attributed consumers for this home:\n'
      fi
    fi
    printf '  %s: %s (%s)\n' "$kind" "$label" "$(human_bytes "$bytes")"
    shown=$((shown + 1))
    [ "$shown" -lt 5 ] || break
  done < <(awk -F '\t' 'NF == 3 && $1 ~ /^[0-9]+$/ { print }' "$cache" | sort -t $'\t' -k1,1nr)
  if [ "$shown" -eq 0 ] && [ "$partial" -eq 1 ]; then
    printf 'No consumer attribution for this home: every size probe exceeded its bound.\n'
  fi
}

shell_quote() { printf '%q' "$1"; }

check_space() {
  local seen_devices='' record device free_kib free_bytes warn_bytes wake_bytes path label low=0 critical=0
  warn_bytes=$((WARN_GB * 1024 * 1024 * 1024))
  wake_bytes=$((WAKE_GB * 1024 * 1024 * 1024))
  for label in home temp; do
    if [ "$label" = home ]; then path=$FM_HOME; else path=${TEMP_ROOTS%%:*}; fi
    [ -d "$path" ] || continue
    record=$(df_free_record "$path") || record=
    [ -n "$record" ] || continue
    device=${record%%$'\t'*}; free_kib=${record#*$'\t'}
    case "$free_kib" in ''|*[!0-9]*) continue ;; esac
    case " $seen_devices " in *" $device "*) continue ;; esac
    seen_devices="$seen_devices $device"
    free_bytes=$((free_kib * 1024))
    if [ "$free_bytes" -lt "$warn_bytes" ]; then
      low=1
      printf 'warning: low disk on %s volume %s: %s free (warn below %s GiB; critical below %s GiB)\n' \
        "$label" "$device" "$(human_bytes "$free_bytes")" "$WARN_GB" "$WAKE_GB"
      [ "$free_bytes" -ge "$wake_bytes" ] || critical=1
    fi
  done
  if [ "$low" -eq 1 ]; then
    print_cached_consumers
    printf 'Reclaim orphaned caches safely: FM_HOME=%s %s --apply\n' \
      "$(shell_quote "$FM_HOME")" "$(shell_quote "$SCRIPT_DIR/fm-disk-sweep.sh")"
  fi
  [ "$WATCHER" -eq 1 ] || return 0
  # A persisting critical condition re-wakes at most every six hours rather
  # than on every watcher check; recovering above the threshold re-arms it.
  if [ "$critical" -eq 0 ]; then
    rm -f "$STATE/.disk-space-critical-woke" 2>/dev/null || true
  elif [ ! -e "$STATE/.disk-space-critical-woke" ] \
    || older_than "$STATE/.disk-space-critical-woke" 21600; then
    touch "$STATE/.disk-space-critical-woke" 2>/dev/null || true
    printf 'wake: disk space is below the %s GiB critical threshold for this home\n' "$WAKE_GB"
  fi
}

home_hash() {
  local root hash
  root=$(real_dir "$FM_HOME" 2>/dev/null || printf '%s' "$FM_HOME")
  if command -v shasum >/dev/null 2>&1; then
    hash=$(printf '%s' "$root" | shasum -a 256 | awk '{print $1}')
  elif command -v sha256sum >/dev/null 2>&1; then
    hash=$(printf '%s' "$root" | sha256sum | awk '{print $1}')
  else
    return 1
  fi
  case "$hash" in ''|*[!0-9a-fA-F]*) return 1 ;; esac
  printf '%s\n' "$hash"
}

unique_temp_roots() {
  local old_ifs root resolved seen=''
  old_ifs=$IFS; IFS=:
  for root in $TEMP_ROOTS; do
    resolved=$(real_dir "$root" 2>/dev/null || true)
    [ -n "$resolved" ] || continue
    case " $seen " in *" $resolved "*) continue ;; esac
    seen="$seen $resolved"
    printf '%s\n' "$resolved"
  done
  IFS=$old_ifs
}

name_has_id() {  # <name> <id>; the id must be a whole delimited token run
  case "$1" in
    "$2"|"$2"[-_.+]*|*[-_.+]"$2"|*[-_.+]"$2"[-_.+]*) return 0 ;;
  esac
  return 1
}

path_has_id() {  # <path> <id>; checks the entry and its parent directory names
  local base parent
  base=${1##*/}
  parent=${1%/*}; parent=${parent##*/}
  name_has_id "$base" "$2" || name_has_id "$parent" "$2"
}

other_live_ids() {  # <id>; this home's other live task ids
  local meta other
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] || continue
    other=${meta##*/}; other=${other%.meta}
    [ "$other" = "$1" ] || printf '%s\n' "$other"
  done
}

cleanup_temp_for_task() {  # <id> <worktree>
  local id=$1 worktree=$2 root candidate hash launch other others
  others=$(other_live_ids "$id")
  while IFS= read -r root; do
    [ -n "$root" ] || continue
    # Teardown is latency-sensitive and already knows the exact task id. Probe
    # only task-id-bearing directory names at the two layouts build tools use
    # here (a temp-root child or one attempt-group child), rather than walking
    # the whole shared temp volume on every teardown.
    while IFS= read -r candidate; do
      [ -d "$candidate" ] && [ ! -L "$candidate" ] || continue
      path_has_id "$candidate" "$id" || continue
      recognized_xcode_cache "$candidate" || continue
      # A live sibling whose id extends this one (task-a vs task-a-ui) owns
      # any cache its name also matches.
      while IFS= read -r other; do
        [ -n "$other" ] || continue
        if path_has_id "$candidate" "$other"; then
          printf 'skip cache also named for live task %s: %s\n' "$other" "$candidate" >&2
          SAFE_SKIPPED=$((SAFE_SKIPPED + 1))
          continue 2
        fi
      done <<EOF
$others
EOF
      if [ -z "$worktree" ] || ! cache_matches_worktree "$candidate" "$worktree"; then
        continue
      fi
      safe_remove "$candidate" "$TEMP_ROOTS" "task temp cache" || true
    done < <(
      compgen -G "$root/*$id*" || true
      compgen -G "$root/*/*$id*" || true
    )
  done < <(unique_temp_roots)

  if [ -n "$TASK_TMP" ]; then
    case "$TASK_TMP" in *"$id"*) remove_owned_root "$TASK_TMP" "$TEMP_ROOTS" "recorded task temp root" || true ;; esac
  fi
  hash=$(home_hash 2>/dev/null || true)
  if [ -n "$hash" ]; then
    while IFS= read -r root; do
      launch="$root/fm-$id+$hash"
      [ -e "$launch" ] || continue
      remove_owned_root "$launch" "$TEMP_ROOTS" "task launch temp root" || true
    done < <(unique_temp_roots)
  fi
}

cleanup_derived_for_task() {  # <worktree>
  local worktree=$1 entry workspace derived_real plist
  [ -n "$worktree" ] || return 0
  derived_real=$(real_dir "$DERIVED_ROOT" 2>/dev/null || true)
  [ -n "$derived_real" ] || return 0
  for entry in "$derived_real"/*; do
    [ -d "$entry" ] && [ ! -L "$entry" ] || continue
    plist="$entry/info.plist"
    [ -f "$plist" ] && [ ! -L "$plist" ] || plist="$entry/Info.plist"
    [ -f "$plist" ] && [ ! -L "$plist" ] || continue
    # The common nonmatching case stays one fixed-string grep. Parse the plist
    # only after its bytes mention this exact worktree.
    grep -Fq -- "$worktree" "$plist" 2>/dev/null || continue
    workspace=$(plist_workspace "$entry" 2>/dev/null || true)
    if [ -z "$workspace" ] || ! path_at_or_under "$workspace" "$worktree"; then
      continue
    fi
    safe_remove "$entry" "$derived_real" "task DerivedData" || true
  done
}

log_totals() {  # <mode>
  printf '%s\tmode=%s\tapply=%s\tcandidates=%s\tremoved=%s\tskipped=%s\tfreed_bytes=%s\tunsized=%s\n' \
    "$(epoch_now)" "$1" "$APPLY" "$SWEEP_CANDIDATES" "$SAFE_REMOVED" "$SAFE_SKIPPED" "$SAFE_FREED" \
    "$SAFE_UNSIZED" \
    >> "$STATE/disk-sweep.log" 2>/dev/null || true
}

task_totals() {
  log_totals "$MODE"
  printf 'disk cleanup %s: freed %s from %s cache path(s)%s; skipped %s\n' \
    "$TASK_ID" "$(human_bytes "$SAFE_FREED")" "$SAFE_REMOVED" "$(unsized_note)" "$SAFE_SKIPPED"
}

clean_task_output() {
  local rc=0
  # A listing-only proof must never authorize removal if the config changes
  # between teardown and the detached process reading it.
  if [ "${FM_DISK_TASK_OUTPUT:-}" = list ] && [ "$OUTPUT_MODE" != list ]; then return 0; fi
  if [ "$OUTPUT_MODE" = delete ]; then APPLY=1; fi
  task_output "$TASK_ID" || rc=1
  task_totals
  return "$rc"
}

cleanup_task() {
  local worktree_real reason
  APPLY=1
  worktree_real=$(real_dir "$TASK_WORKTREE" 2>/dev/null || true)
  cleanup_temp_for_task "$TASK_ID" "$worktree_real"
  cleanup_derived_for_task "$worktree_real"
  if [ -n "$OUTPUT_MODE" ] && [ "${FM_DISK_TASK_OUTPUT:-}" != merged ] \
    && [ "${FM_DISK_TASK_OUTPUT:-}:$OUTPUT_MODE" != list:list ]; then
    reason=${FM_DISK_TASK_OUTPUT:-no merge proof from teardown}
    printf '%s\tmode=task-output\tkept=%s\treason=%s\n' "$(epoch_now)" "$TASK_ID" "$reason" \
      2>/dev/null >> "$STATE/disk-sweep.log" || true
    printf 'task output kept for %s: %s\n' "$TASK_ID" "$reason"
  fi
  task_totals
}

collect_task_ids() {
  local file id
  KNOWN_IDS=$(mktemp "${TMPDIR:-/tmp}/fm-disk-known.XXXXXX") || exit 1
  LIVE_IDS=$(mktemp "${TMPDIR:-/tmp}/fm-disk-live.XXXXXX") || { rm -f "$KNOWN_IDS"; exit 1; }
  for file in "$STATE"/*.meta "$STATE"/*.status; do
    [ -f "$file" ] || continue
    id=$(basename "$file"); id=${id%.meta}; id=${id%.status}
    printf '%s\n' "$id" >> "$KNOWN_IDS"
    case "$file" in *.meta) printf '%s\n' "$id" >> "$LIVE_IDS" ;; esac
  done
  if [ -f "$DATA/backlog.md" ] && [ ! -L "$DATA/backlog.md" ]; then
    awk '
      /^##[[:space:]]+/ {
        section=$0
        sub(/^##[[:space:]]+/, "## ", section)
        sub(/[[:space:]]+$/, "", section)
        next
      }
      /^- \[[ x]\] / {
        rest=$0; sub(/^- \[[ x]\] +/, "", rest); id=rest; sub(/[ \t].*/, "", id)
        if (id == "") next
        print id >> known
        if (section == "## In flight") print id >> live
      }
    ' known="$KNOWN_IDS" live="$LIVE_IDS" "$DATA/backlog.md"
  fi
  LC_ALL=C sort -u "$KNOWN_IDS" -o "$KNOWN_IDS"
  LC_ALL=C sort -u "$LIVE_IDS" -o "$LIVE_IDS"
}

task_ids_for_path() {  # <path>; every current-home known id its names carry
  local path=$1 id found=1
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    if path_has_id "$path" "$id"; then
      printf '%s\n' "$id"
      found=0
    fi
  done < "$KNOWN_IDS"
  return "$found"
}

task_is_live() { grep -Fxq -- "$1" "$LIVE_IDS" 2>/dev/null; }

collect_available_worktrees() {
  local project json
  AVAILABLE_WORKTREES=$(mktemp "${TMPDIR:-/tmp}/fm-disk-available.XXXXXX") || exit 1
  ALL_WORKTREES=$(mktemp "${TMPDIR:-/tmp}/fm-disk-all-worktrees.XXXXXX") \
    || { rm -f "$AVAILABLE_WORKTREES"; exit 1; }
  command -v treehouse >/dev/null 2>&1 || return 0
  command -v jq >/dev/null 2>&1 || return 0
  for project in "$PROJECTS"/*; do
    [ -d "$project" ] && [ ! -L "$project" ] || continue
    # shellcheck disable=SC2016  # $1 must reach the inner bash, not expand here
    json=$(fm_run_timed "$SCAN_TIMEOUT" bash -c 'cd "$1" 2>/dev/null && exec treehouse status --json' _ "$project" 2>/dev/null || true)
    [ -n "$json" ] || continue
    printf '%s\n' "$json" | jq -r '.[] | .path' 2>/dev/null >> "$ALL_WORKTREES" || true
    printf '%s\n' "$json" | jq -r '.[] | select(.status == "available") | .path' 2>/dev/null >> "$AVAILABLE_WORKTREES" || true
  done
  LC_ALL=C sort -u "$AVAILABLE_WORKTREES" -o "$AVAILABLE_WORKTREES"
  LC_ALL=C sort -u "$ALL_WORKTREES" -o "$ALL_WORKTREES"
}

workspace_top() {  # <WorkspacePath>
  local path=$1 dir top
  if [ -d "$path" ]; then dir=$path; else dir=$(dirname "$path"); fi
  [ -d "$dir" ] || return 1
  top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || return 1
  real_dir "$top"
}

workspace_is_orphaned() {  # <WorkspacePath>
  local workspace=$1 top
  workspace_project "$workspace" >/dev/null || return 1
  if [ ! -e "$workspace" ]; then return 0; fi
  top=$(workspace_top "$workspace" 2>/dev/null || true)
  [ -n "$top" ] || return 1
  grep -Fxq -- "$top" "$AVAILABLE_WORKTREES" 2>/dev/null
}

workspace_has_live_task() {  # <WorkspacePath>
  local workspace=$1 meta wt
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] || continue
    wt=$(sed -n 's/^worktree=//p' "$meta" | tail -n 1)
    [ -n "$wt" ] || continue
    path_at_or_under "$workspace" "$wt" && return 0
  done
  return 1
}

sweep_temp() {
  local root candidate id ids live workspace
  while IFS= read -r root; do
    [ -n "$root" ] || continue
    while IFS= read -r candidate; do
      [ -n "$candidate" ] || continue
      older_than "$candidate" 86400 || continue
      # Every task the name could belong to must be known here and not live.
      ids=$(task_ids_for_path "$candidate" 2>/dev/null || true)
      [ -n "$ids" ] || continue
      live=0
      while IFS= read -r id; do
        task_is_live "$id" && live=1
      done <<EOF
$ids
EOF
      [ "$live" -eq 0 ] || continue
      id=$(printf '%s\n' "$ids" | awk '{ print length($0) "\t" $0 }' | sort -rn | head -n 1 | cut -f2)
      # The layout must also record a workspace in one of this home's
      # projects; its slot may since serve another task, so slot state is not
      # consulted.
      workspace=$(plist_workspace "$candidate" 2>/dev/null || true)
      if [ -z "$workspace" ] || ! workspace_project "$workspace" >/dev/null; then
        continue
      fi
      safe_remove "$candidate" "$TEMP_ROOTS" "orphan task temp cache ($id)" || true
    done < <(temp_cache_candidates "$root")
  done < <(unique_temp_roots)
}

sweep_derived() {
  local root entry workspace
  root=$(real_dir "$DERIVED_ROOT" 2>/dev/null || true)
  [ -n "$root" ] || return 0
  for entry in "$root"/*; do
    [ -d "$entry" ] && [ ! -L "$entry" ] || continue
    older_than "$entry" 604800 || continue
    workspace=$(plist_workspace "$entry" 2>/dev/null || true)
    [ -n "$workspace" ] || continue
    workspace_has_live_task "$workspace" && continue
    workspace_is_orphaned "$workspace" || continue
    safe_remove "$entry" "$root" "orphan DerivedData" || true
  done
}

cache_add() {  # <file> <bytes> <kind> <label>
  case "$2" in ''|*[!0-9]*) return 0 ;; esac
  printf '%s\t%s\t%s\n' "$2" "$3" "$4" >> "$1"
}

refresh_usage_cache() {
  local tmp root candidate bytes id entry workspace project partial=0
  mkdir -p "$STATE" 2>/dev/null || return 0
  USAGE_CACHE_TMP=$(mktemp "$STATE/.disk-usage.cache.XXXXXX" 2>/dev/null) || return 0
  tmp=$USAGE_CACHE_TMP
  while IFS= read -r root; do
    while IFS= read -r candidate; do
      [ -n "$candidate" ] || continue
      id=$(task_ids_for_path "$candidate" 2>/dev/null \
        | awk '{ print length($0) "\t" $0 }' | sort -rn | head -n 1 | cut -f2)
      [ -n "$id" ] || continue
      bytes=$(size_bytes "$candidate" 2>/dev/null) || { partial=1; continue; }
      cache_add "$tmp" "$bytes" temp "$id"
    done < <(temp_cache_candidates "$root")
  done < <(unique_temp_roots)
  root=$(real_dir "$DERIVED_ROOT" 2>/dev/null || true)
  if [ -n "$root" ]; then
    for entry in "$root"/*; do
      [ -d "$entry" ] && [ ! -L "$entry" ] || continue
      workspace=$(plist_workspace "$entry" 2>/dev/null || true)
      project=$(workspace_project "$workspace" 2>/dev/null || true)
      [ -n "$project" ] || continue
      bytes=$(size_bytes "$entry" 2>/dev/null) || { partial=1; continue; }
      cache_add "$tmp" "$bytes" DerivedData "$project"
    done
  fi
  if [ -n "$ALL_WORKTREES" ] && [ -f "$ALL_WORKTREES" ]; then
    # Each slot is sized and attributed on its own, so projects sharing a pool
    # root each keep their own row and one unattributable slot hides nobody.
    while IFS= read -r entry; do
      [ -n "$entry" ] || continue
      project=$(workspace_project "$entry" 2>/dev/null || true)
      [ -n "$project" ] || continue
      bytes=$(size_bytes "$entry" 2>/dev/null) || { partial=1; continue; }
      cache_add "$tmp" "$bytes" treehouse "$project"
    done < "$ALL_WORKTREES"
  fi
  awk -F '\t' '
    NF == 3 { key=$2 FS $3; total[key]+=$1 }
    END { for (key in total) print total[key] FS key }
  ' "$tmp" | sort -t $'\t' -k1,1nr > "$tmp.sum"
  # A refresh whose probes all failed knows nothing, so the previous record
  # stays the best answer this home has rather than being published over.
  if [ -s "$tmp.sum" ] || [ ! -s "$STATE/disk-usage.cache" ]; then
    [ "$partial" -eq 0 ] || printf '%s\n' "$USAGE_PARTIAL_MARK" >> "$tmp.sum"
    mv "$tmp.sum" "$STATE/disk-usage.cache"
  fi
  rm -f "$tmp" "$tmp.sum"
  USAGE_CACHE_TMP=
}

# The safety walk is bounded independently of the existing cache sweep.
# Discovery emits only outermost candidates. The second walk repeats the
# ownership, shape, record and Git checks after the process-use checks.
output_probe() {  # <discover|prove> <landed-id> [candidate] [reason]
  fm_run_timed "$SCAN_TIMEOUT" python3 -I - "$FM_HOME" "$DATA" "$STATE" \
    "$OUTPUT_CONFIG" "$OUTPUT_MODE" "$@" <<'PY'
import json
import os
import plistlib
import re
import stat
import subprocess
import sys
from itertools import chain
from pathlib import Path

home, data, state, config = map(Path, sys.argv[1:5])
mode, action, landed = sys.argv[5:8]
original_home = home
home = home.resolve(strict=True)
if data.is_symlink() or state.is_symlink():
    sys.exit("unsafe data or state root")
data = data.resolve(strict=True)
state = state.resolve(strict=True)
if data != home / "data" or state != home / "state":
    sys.exit("unsafe data or state root")
if config.is_symlink() or config.read_bytes() not in (mode.encode(), (mode + "\n").encode()):
    sys.exit("cleanup mode changed")

VENV = "Python virtual environment"

def valid_id(name):
    return re.fullmatch(r"[A-Za-z0-9_-][A-Za-z0-9_.-]*", name)

def entries(path):
    if path.is_symlink():
        sys.exit("symlinked backlog")
    try:
        return path.read_text().splitlines()
    except FileNotFoundError:
        return []

def recorded_tasks():
    done, active = set(), set()
    for file in (data / "backlog.md", data / "done-archive.md"):
        section = ""
        for line in entries(file):
            if line.startswith("#"):
                section = line.strip()
            item = re.match(r"- \[([ x])\]\s+(\S+)", line)
            if item:
                archived = file.name == "done-archive.md" and section.startswith("## Archived ")
                target = done if (section == "## Done" or archived) and item[1] == "x" else active
                target.add(item[2])
    for record in state.iterdir():
        if record.suffix in (".meta", ".status", ".inbox"):
            active.add(record.stem)
    return done, active

def protected(path):
    name = path.name.lower()
    return (name in (".git", ".gitmodules") or
            name.endswith((".xcresult", ".md", ".markdown", ".patch", ".diff",
                           ".png", ".jpg", ".jpeg", ".heic", ".gif", ".webp",
                           ".tiff", ".bmp", ".svg", ".pdf", ".rtf", ".txt")) or
            re.search(r"brief|report|notes?|findings?|screenshots?|patch", name))

def regular(path):
    try:
        return stat.S_ISREG(path.lstat().st_mode)
    except FileNotFoundError:
        return False

def derived_data(path):
    build = path / "Build"
    if (build / "Products").is_dir() and (build / "Intermediates.noindex").is_dir():
        return True
    info = path / "info.plist"
    if not regular(info):
        return False
    try:
        plist = plistlib.loads(info.read_bytes())
    except (ValueError, TypeError, OverflowError):
        return False
    return isinstance(plist, dict) and bool(plist.get("WorkspacePath"))

def pytest_root(path):
    if not re.fullmatch(r"pytest-of-.+", path.name):
        return False
    runs = 0
    for child in path.iterdir():
        directory = child.is_dir() and not child.is_symlink()
        if directory and re.fullmatch(r"pytest-[0-9]+", child.name):
            runs += 1
        elif not (directory and child.name.startswith("garbage-") or
                  child.is_symlink() and child.name == "pytest-current"):
            return False
    return runs > 0

# People save files beside an in-place environment, so only the top-level entries
# that venv, virtualenv and uv create are accepted.
def is_venv(path):
    return regular(path / "pyvenv.cfg")

def venv_extra(path):
    created = {"bin", "include", "lib", "lib64", "share", "pyvenv.cfg",
               ".gitignore", "CACHEDIR.TAG", ".lock"}
    return min(set(os.listdir(path)) - created, default=None)

# A match is wholly owned by its tool, so its contents carry no evidence. The
# second value is the tree a process or record would name when using it.
def shape(path, task):
    if (path.name in ("Build", "SourcePackages", "Index.noindex", "ModuleCache.noindex",
                      "SDKExplicitPrecompiledModules", "SDKStatCaches.noindex", "CompilationCache.noindex")
            and path.parent != task and derived_data(path.parent)):
        return "Xcode build output", path.parent
    if path.name == "node_modules":
        for parent in path.parents:
            manifest = parent / "package.json"
            if regular(manifest):
                try:
                    if isinstance(json.loads(manifest.read_bytes()), dict):
                        return "node_modules", path
                except ValueError:
                    return None
            if parent == task:
                break
    if is_venv(path) and venv_extra(path) is None:
        return VENV, path
    if (path.name.lower().endswith(".logarchive") and regular(path / "Info.plist")
            and any(regular(f) for f in path.glob("Persist/*.tracev3"))):
        return "Apple logarchive", path
    if pytest_root(path):
        return "pytest temporary directory", path
    return None

def walk(root):
    def fail(error):
        if not isinstance(error, FileNotFoundError):
            raise error
    return os.walk(root, onerror=fail, followlinks=False)

def checkout(path):
    return (os.path.lexists(path / ".git") or
            (regular(path / "HEAD") and (path / "objects").is_dir()))

def candidates(task):
    if task.is_symlink() or not task.is_dir():
        return
    for root, dirs, _ in walk(task):
        path = Path(root)
        if checkout(path) or (path != task and protected(path)):
            dirs.clear()
            continue
        found = shape(path, task) if path != task else None
        if path != task and not found and is_venv(path):
            found = VENV, path  # the proof refuses it and names the extra entry
        if found:
            dirs.clear()
            if any(c in str(path) for c in "\r\n\t"):
                print("skip unsafe output name", file=sys.stderr)
            else:
                print(*found, path, sep="\t")
        # Build can be the only proof of its DerivedData layout, so it goes last.
        dirs.sort(key=lambda name: name == "Build")

def overlaps(left, right):
    return left == right or left in right.parents or right in left.parents

def check_git(path):
    # A nested checkout is protected wholesale, including clean checkouts:
    # an apparently clean branch can still contain unpublished commits.
    for parent in (path, *path.parents):
        if parent == home:
            break
        if checkout(parent):
            sys.exit("inside Git checkout")
    # The home itself normally is a Git checkout with ignored task data.
    # Check its index explicitly, including force-added files and gitlinks.
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    for parent in (home, *home.parents):
        if checkout(parent):
            result = subprocess.run(["git", "-C", str(parent), "ls-files", "-z",
                                     "--", str(path.relative_to(parent))],
                                    env=env, check=True, stdout=subprocess.PIPE)
            if result.stdout:
                sys.exit("tracked by Git")
            break

def check_mounts(path):
    device = path.lstat().st_dev
    for root, _, _ in walk(path):
        if os.lstat(root).st_dev != device:
            sys.exit("contains a mount")

def check_records(path, owner):
    # Check other tasks' records, including references to descendants. Exclude
    # this sweep's own log, the closed task's own records and tool-owned output.
    relative = owner.relative_to(home)
    name = path.relative_to(data).parts[0]
    needles = [os.fsencode(str(p)) for p in (owner, original_home / relative, relative)]
    tail = max(map(len, needles))
    for root, dirs, files in chain(walk(state), walk(data)):
        base = Path(root)
        own = False
        if base == state:
            dirs[:] = [d for d in dirs if Path(d).stem != name]
            files = [f for f in files if Path(f).stem != name]
        elif data in base.parents:
            task = data / base.relative_to(data).parts[0]
            own = task.name == name
            if base != task and shape(base, task):
                dirs.clear()
                continue
        for entry in dirs + files:
            item = base / entry
            if item.is_symlink():
                if overlaps(Path(os.path.realpath(item)), path):
                    sys.exit("symlink target")
                continue
            if own or entry in dirs or item == state / "disk-sweep.log":
                continue
            # Task records are top-level files or named evidence in nested
            # directories. Other output can be many GiB of binary data.
            is_record = state in item.parents or (data in item.parents and
                        (base == data or base.parent == data or protected(item)))
            if not is_record:
                continue
            if not regular(item):
                continue
            with item.open("rb") as stream:
                previous = b""
                while True:
                    chunk = stream.read(65536)
                    if not chunk:
                        break
                    block = previous + chunk
                    if any(key in block for key in needles):
                        sys.exit("referenced by " + repr(str(item)))
                    previous = block[-tail:]

done, active = recorded_tasks()
if landed in active:
    print("task has a live record", file=sys.stderr)
    sys.exit(3)
if action == "discover":
    for name in ([landed] if landed else sorted(done - active)):
        if valid_id(name):
            candidates(data / name)
else:
    path, reason = Path(sys.argv[8]), sys.argv[9]
    relative = path.relative_to(data)
    name = relative.parts[0]
    task = data / name
    if (not valid_id(name) or path == task or path.resolve(strict=True) != path
            or not path.is_dir() or name not in ({landed} if landed else done - active)):
        sys.exit("unsafe or live task path")
    if any(protected(p) for p in (path, *path.parents) if task in p.parents):
        sys.exit("protected path")
    found = shape(path, task)
    if not found and reason == VENV and is_venv(path):
        sys.exit("holds an entry its tool did not create: " + repr(venv_extra(path)))
    if not found or found[0] != reason:
        sys.exit("output structure changed")
    check_git(path)
    check_mounts(path)
    check_records(path, found[1])
    if path.resolve(strict=True) != path or shape(path, task) != found:
        sys.exit("path or output structure changed")
PY
}

output_time_left() {  # caps task_output's next probe; fails once its budget is spent
  [ -n "$id" ] || return 0
  left=$((deadline - SECONDS))
  [ "$left" -gt 0 ] || return 1
  SCAN_TIMEOUT=$((left < OUTPUT_TIMEOUT ? left : OUTPUT_TIMEOUT))
  IN_USE_TIMEOUT=$((left < listing_timeout ? left : listing_timeout))
}

task_output() {  # <merged task id, or empty to list closed tasks without a budget>
  local id=$1 candidates label owner path bytes size result reason log="$STATE/disk-sweep.log"
  local rc=0 left=0 deadline=$((SECONDS + OUTPUT_BUDGET)) spent="time budget spent"
  local listing_timeout=$IN_USE_TIMEOUT SCAN_TIMEOUT=$OUTPUT_TIMEOUT
  local IN_USE_TIMEOUT=$listing_timeout
  [ -d "$DATA" ] && [ -d "$STATE" ] || return 0
  [ ! -L "$log" ] || return 1
  output_time_left || true
  candidates=$(output_probe discover "$id") || rc=$?
  if [ "$rc" -ne 0 ]; then
    reason="proof unavailable or timed out"
    [ "$rc" -ne 3 ] || reason="task has a live record"
    printf '%s\tmode=task-output\tskipped=discovery\ttask=%s\treason=%s\n' "$(epoch_now)" "$id" "$reason" >> "$log"
    echo "disk sweep: skipped task output discovery, $reason" >&2
    return 1
  fi
  [ -n "$candidates" ] || return 0
  while IFS=$'\t' read -r label owner path; do
    [ -n "$path" ] || continue
    result=skipped
    reason=
    size=unknown
    if output_time_left && bytes=$(size_bytes "$path"); then size=$(human_bytes "$bytes"); fi
    # Take the listing here: a substitution would lose its scratch file.
    if ! output_time_left; then
      reason=$spent
    elif ! open_files_snapshot; then
      reason="process state unavailable"
    elif ! reason=$(unused_candidate "$owner" "$label" 2>&1); then
      reason="in use or process state unavailable: $reason"
    elif ! output_time_left; then
      reason=$spent
    elif ! reason=$(output_probe prove "$id" "$path" "$label" 2>&1); then
      reason="proof unavailable or timed out: $reason"
    elif [ "$MODE" = task-output ] || [ "$OUTPUT_MODE" = list ]; then
      result="would remove"
    elif ! output_time_left; then
      reason=$spent
    elif fm_run_timed "$left" rm -rf -- "$path"; then
      result=removed
      SAFE_REMOVED=$((SAFE_REMOVED + 1))
      if [ "$size" = unknown ]; then
        SAFE_UNSIZED=$((SAFE_UNSIZED + 1))
      else
        SAFE_FREED=$((SAFE_FREED + bytes))
      fi
    else
      reason="removal failed or ran out of time"
    fi
    if [ "$result" = skipped ]; then
      SAFE_SKIPPED=$((SAFE_SKIPPED + 1))
    else
      SWEEP_CANDIDATES=$((SWEEP_CANDIDATES + 1))
    fi
    reason=$(printf '%s' "$reason" | tr '\r\n\t' ' ')
    printf '%s\tmode=task-output\t%s=%s\tbytes=%s\tpath=%s\treason=%s\n' \
      "$(epoch_now)" "$result" "$label" "$size" "$path" "$reason" >> "$log" || return 1
    printf '%s %s: %s (%s) %s\n' "$result" "$label" "$path" "$size" "$reason"
  done <<EOF
$candidates
EOF
}

# Only the detached daily invocation calls this. Keep a separate
# baseline, the lowest size since the last alert, for each over-limit folder so
# one growing task cannot mask another.
measure_home() {
  local path bytes rows label
  if ! path=$(real_dir "$FM_HOME") || ! bytes=$(size_bytes "$path"); then bytes=unknown; fi
  rows="home $bytes"$'\n'
  for path in "$DATA"/* "$DATA"/.[!.]* "$DATA"/..?*; do
    [ -d "$path" ] && [ ! -L "$path" ] || continue
    label="data/$(printf '%s' "${path##*/}" | LC_ALL=C tr -c 'A-Za-z0-9._-' '?')"
    bytes=$(size_bytes "$path") || bytes=unknown
    rows="$rows$label $bytes"$'\n'
  done
  python3 -I - "$STATE" "$rows" <<'PY'
import json
import os
import sys
import tempfile
from pathlib import Path

HOME_LIMIT = 25 * 10**9
TASK_LIMIT = 5 * 10**9
state = Path(sys.argv[1])
marker = state / ".disk-output-alert"
if marker.is_symlink():
    sys.exit("unsafe disk alert marker")
previous = json.loads(marker.read_text()) if marker.exists() else {}
sizes = {}
tasks = []
unknown = []
for line in sys.argv[2].splitlines():
    name, value = line.split()
    if value == "unknown":
        unknown.append(name)
        continue
    sizes[name] = int(value)
    if name != "home":
        tasks.append((int(value), name))
if "home" in sizes:
    home = f"{sizes['home'] / 1e9:.2f} GB"
else:
    # The measured tasks are a lower bound for a home that was not measured.
    floor = sum(size for size, _ in tasks)
    home = f"at least {floor / 1e9:.2f} GB"
    if floor > HOME_LIMIT:
        sizes["home"] = max(floor, previous.get("home", 0))
current = {name: previous[name] for name in unknown if name in previous}
notify = False
for name, size in sizes.items():
    if size > (HOME_LIMIT if name == "home" else TASK_LIMIT):
        old = previous.get(name, 0)
        if not old or size >= old * 1.2:
            notify = True
        current[name] = min(old, size) if old else size
if unknown:
    print("disk sweep: unknown size for " + ", ".join(unknown))
if notify:
    current.update((name, sizes[name]) for name in current if name in sizes)
    summary = "home " + home
    top = [f"{name} {size / 1e9:.2f} GB" for size, name in sorted(tasks, reverse=True)[:5]]
    if top:
        summary += ", largest tasks " + ", ".join(top)
    if unknown:
        summary += ", unknown " + ", ".join(unknown[:5])
    print("wake: disk usage above limit, " + summary, flush=True)
if current != previous:
    with tempfile.NamedTemporaryFile(dir=state, delete=False) as tmp:
        tmp.write(json.dumps(current).encode())
    os.replace(tmp.name, marker)
PY
}

orphan_sweep() {
  mkdir -p "$STATE" "$DATA" 2>/dev/null || true
  if [ "$WATCHER" = 1 ]; then
    measure_home || echo "disk sweep: home and task sizes unknown" >&2
  fi
  collect_task_ids
  collect_available_worktrees
  sweep_temp
  sweep_derived
  refresh_usage_cache
  log_totals orphan-sweep
  printf 'disk sweep: %s candidate(s), removed %s, skipped %s, freed %s%s%s\n' \
    "$SWEEP_CANDIDATES" "$SAFE_REMOVED" "$SAFE_SKIPPED" "$(human_bytes "$SAFE_FREED")" \
    "$(unsized_note)" \
    "$([ "$APPLY" -eq 1 ] && printf '' || printf ' (dry run)')"
}

case "$MODE" in
  check) check_space ;;
  cleanup-task) cleanup_task ;;
  clean-task-output) clean_task_output ;;
  task-output) task_output "" ;;
  sweep) orphan_sweep ;;
esac
