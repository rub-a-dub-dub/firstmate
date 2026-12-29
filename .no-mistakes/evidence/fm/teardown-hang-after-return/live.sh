#!/bin/bash
# live.sh <label> <code-root> <stale|followup> <list|delete> <archive yes|no>
S=$(cd "$(dirname "$0")" && pwd -P); label=$1 ROOT=$2 kind=$3 mode=$4 arch=$5
unset TMUX TMUX_PANE FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
LAB=$S/$label; id=live-x1
"$ROOT/bin/fm-lab-home.sh" create "$LAB" >/dev/null || exit 9
export FM_HOME=$LAB TREEHOUSE_ROOT=$LAB/pool FM_SUPERVISION_ACTOR=main
T=$("$ROOT/bin/fm-lab-home.sh" tmux-dir "$LAB"); export TMUX_TMPDIR=$T
sock=$T/tmux-$(id -u)/default; mkdir -m 700 "$T/tmux-$(id -u)"
trap '[ -S "$sock" ] && tmux -S "$sock" kill-server; "$ROOT/bin/fm-lab-home.sh" teardown "$LAB"' EXIT
mkdir "$LAB/fakebin"; printf '#!/bin/bash\nexit 0\n' > "$LAB/fakebin/no-mistakes"; chmod +x "$LAB/fakebin/no-mistakes"
export PATH=$LAB/fakebin:$PATH   # only no-mistakes is stubbed, to keep the real pipeline untouched
P=$LAB/projects/firstmate
git clone -q "$S/seed" "$P"; git -C "$P" remote set-url origin https://github.com/rub-a-dub-dub/firstmate; git -C "$P" fetch -q origin
wt=$(cd "$P" && treehouse get --lease --lease-holder $id -b fm/$id 2>"$LAB/get.err") || { cat "$LAB/get.err"; exit 9; }
g() { git -C "$wt" -c user.name=t -c user.email=t@example.invalid "$@"; }
# A pre-rebase copy: PR #98's change on main as it stood two merges earlier.
g reset -q --hard 3319d0c9^ ; g cherry-pick 6f45ddb0 >/dev/null || exit 9
if [ $kind = followup ]; then
  echo unmerged > "$wt/followup.txt"; g add followup.txt; g commit -qm "follow-up, pushed but never merged"
  git init -q --bare "$LAB/fork.git"; g remote add fork "$LAB/fork.git"; g push -q fork fm/$id; g fetch -q fork
fi
tmux -S "$sock" new-session -d -s firstmate -n main 'sleep 600'
tmux -S "$sock" new-window -d -t firstmate -n fm-$id 'sleep 600'
printf '%s\n' window=firstmate:fm-$id endpoint_task_id=$id worktree="$wt" project="$P" kind=ship mode=no-mistakes spawn_gen=live-$id \
  pr=https://github.com/rub-a-dub-dub/firstmate/pull/98 > "$LAB/state/$id.meta"
printf 'done: merged\n' > "$LAB/state/$id.status"; touch "$LAB/state/.last-watcher-beat"
printf '# Backlog\n\n## In flight\n\n## Queued\n\n## Done\n' > "$LAB/data/backlog.md"
tasks-axi add $id "live teardown" --kind ship --file "$LAB/data/backlog.md" >/dev/null
tasks-axi start $id --file "$LAB/data/backlog.md" >/dev/null
echo $mode > "$LAB/config/task-output-cleanup"
mkdir -p "$LAB/data/$id/env"; touch "$LAB/data/$id/env/pyvenv.cfg"
if [ $arch = yes ]; then touch "$LAB/config/status-archive"; mkdir -p "$LAB"/data/job-{1..300}; touch -t 200001010000 "$LAB/data/job-99/status.log"; fi
echo "## $label: code=$(basename "$ROOT") checkout=$(g log --oneline -1)"
echo "PR per GitHub: $(gh pr view 98 -R rub-a-dub-dub/firstmate --json state,headRefOid --jq '.state+" "+.headRefOid')"
. "$ROOT/bin/fm-timeout-lib.sh"
echo "windows before: $(tmux -S "$sock" list-windows -t firstmate -F "#W" | tr "\n" " ")"; s=$SECONDS; echo "\$ fm-teardown.sh $id"
fm_run_timed 60 /bin/bash "$ROOT/bin/fm-teardown.sh" $id 2>&1; echo "exit=${PIPESTATUS[0]} seconds=$((SECONDS-s))"
if [ ! -e "$LAB/state/$id.meta" ]; then for i in {1..200}; do grep -q 'mode=clean-task-output\|reason=' "$LAB/state/disk-sweep.log" 2>/dev/null && break; sleep .1; done; sleep 1; fi
echo "--- disk-sweep.log"; cat "$LAB/state/disk-sweep.log" 2>/dev/null
echo "--- after"
for f in "state/$id.meta" "data/$id/env/pyvenv.cfg" data/job-99/status.log; do [ -e "$LAB/$f" ] && echo "present $f" || echo "absent  $f"; done
echo "leftover locks: $(find "$LAB/state" -name '*.lock' | xargs -n1 basename 2>/dev/null | tr '\n' ' ')"
tasks-axi show $id --file "$LAB/data/backlog.md" | grep state:
(cd "$P" && treehouse status 2>&1); tmux -S "$sock" list-windows -t firstmate -F "window after: #W"
