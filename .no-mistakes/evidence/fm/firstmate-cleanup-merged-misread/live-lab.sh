#!/bin/bash
# live-lab.sh <case> <code-root> : one real spawn -> merge -> teardown in a disposable lab.
# Real treehouse, tmux, git, lsof, tasks-axi and firstmate scripts. The worker is a plain bash shell.
set -u
CASE=$1; CODE=$(cd "$2" && pwd -P); EV=$(cd "$(dirname "$0")" && pwd -P)
R=$(cd "$(mktemp -d /tmp/fmout.XXXXXX)" && pwd -P); H=$R/home; ID=out-$CASE-$$
"$CODE/bin/fm-lab-home.sh" create "$H" >/dev/null || exit 1
T=$("$CODE/bin/fm-lab-home.sh" tmux-dir "$H"); S=$T/tmux-$(id -u)/default
run() { env -i HOME="$HOME" USER="$USER" LOGNAME="$USER" PATH="$PATH" SHELL=/bin/bash TERM=xterm-256color LANG=en_US.UTF-8 \
  TMUX_TMPDIR="$T" TREEHOUSE_ROOT="$R/treehouse" FM_BACKEND=tmux FM_HOME="$H" NO_MISTAKES_GATE="${NO_MISTAKES_GATE:-}" "$@"; }
tm() { env -u TMUX tmux -S "$S" "$@"; }
cleanup() { chmod -R u+w "$R"; [ ! -S "$S" ] || tm kill-server 2>/dev/null; "$CODE/bin/fm-lab-home.sh" teardown "$H" >/dev/null 2>&1; rm -rf "$R" "/tmp/fm-$ID"; }
trap cleanup EXIT
echo "### case=$CASE code=$(basename "$CODE") id=$ID"
mode=list; case $CASE in delete*) mode=delete;; esac
printf '%s\n' "$mode" > "$H/config/task-output-cleanup"
delivery=local-only; forge=; case $CASE in pr*) forge=1;; esac  # PR case: local-only never publishes
if [ -n "$forge" ]; then
  git clone -q https://github.com/rub-a-dub-dub/firstmate "$H/projects/notes" || exit 1
  git -C "$H/projects/notes" remote set-url --push origin "$R/no-push"
else
  git init -q -b main "$R/seed"; echo hi > "$R/seed/README.md"; git -C "$R/seed" add -A
  git -C "$R/seed" -c user.name=lab -c user.email=lab@example.invalid commit -qm seed
  git clone -q --bare "$R/seed" "$R/origin.git"; git clone -q "$R/origin.git" "$H/projects/notes"
fi
P=$H/projects/notes; git -C "$P" config user.name lab; git -C "$P" config user.email lab@example.invalid
printf '# Projects\n\n- notes [%s +yolo] - lab project\n' $delivery > "$H/data/projects.md"
printf '# Backlog\n\n## In flight\n\n## Queued\n\n## Done\n' > "$H/data/backlog.md"
cd "$H"
run "$CODE/bin/fm-brief.sh" "$ID" notes --mode $delivery >/dev/null || exit 1
python3 - "$H/data/$ID/brief.md" <<'PY'
import sys;p=sys.argv[1];s=open(p).read()
s=s.replace("{TASK}","Add a feature file.").replace("{FIRSTMATE_SPEC}","Add feature.txt.");open(p,"w").write(s)
PY
run "$CODE/bin/fm-tasks-axi.sh" add "$ID" "lab task" --kind ship --repo notes >/dev/null || exit 1
run "$CODE/bin/fm-tasks-axi.sh" start "$ID" >/dev/null
run tmux -S "$S" -f /dev/null new-session -d -s firstmate -x 200 -y 50 -c "$H" /bin/bash
for kv in TMUX_TMPDIR="$T" TREEHOUSE_ROOT="$R/treehouse" SHELL=/bin/bash FM_HOME="$H"; do tm set-environment -g "${kv%%=*}" "${kv#*=}"; done
run "$CODE/bin/fm-spawn.sh" "$ID" "$P" --mode $delivery --yolo on --backend tmux --harness "/bin/bash --norc -i" > "$R/spawn.log" 2>&1 || { echo SPAWN FAILED; tail -20 "$R/spawn.log"; exit 1; }
META=$H/state/$ID.meta; WT=$(sed -n 's/^worktree=//p' "$META"); W=$(sed -n 's/^window=//p' "$META")
sleep 2
say() { tm send-keys -t "$W" -l "$1"; tm send-keys -t "$W" Enter; }
if [ -n "$forge" ]; then
  say "git fetch -q origin pull/104/head:refs/remotes/origin/pr104 && git checkout -q --no-track -B fm/$ID origin/pr104 && touch $R/ready"
else
  say "git checkout -q -B fm/$ID && echo feature > feature.txt && git add feature.txt && git commit -qm feature && touch $R/ready"
fi
if [ "$CASE" = moved ]; then
  # Worker shell moves its own branch back to main when it is told to exit.
  say "trap 'cd $WT; git checkout -q --detach origin/main; git branch -f fm/$ID origin/main; touch $R/moved; exit' TERM HUP EXIT"
fi
for i in $(seq 100); do [ -e "$R/ready" ] && break; sleep .2; done; sleep 1
[ -e "$R/ready" ] || { echo WORKER NOT READY; tm capture-pane -p -t "$W"; exit 1; }
if [ -n "$forge" ]; then echo "pr=https://github.com/rub-a-dub-dub/firstmate/pull/104" >> "$META"
elif [ "$CASE" != unmerged ]; then git -C "$P" merge -q --ff-only "fm/$ID"; fi
python3 -m venv --without-pip "$H/data/$ID/env"   # the leftover: a real virtual environment
touch "$H/state/.last-watcher-beat"
echo "config/task-output-cleanup: $mode"
echo "before: slot HEAD=$(git -C "$WT" symbolic-ref -q HEAD || echo detached) tip=$(git -C "$WT" rev-parse --short HEAD)"
echo "\$ fm-teardown.sh $ID"
run "$CODE/bin/fm-teardown.sh" "$ID" > "$R/td.log" 2>&1; rc=$?
sed "s#$R#LAB#g" "$R/td.log"; echo "exit=$rc"
echo "after: slot HEAD=$(git -C "$WT" symbolic-ref -q HEAD || echo detached) task-branch=$(git -C "$P" rev-parse --short "fm/$ID" 2>/dev/null || echo gone)"
if [ "$CASE" = moved ]; then [ -e "$R/moved" ] && echo "worker moved its branch during reap: yes"; fi
for i in $(seq 75); do grep -q mode=clean-task-output "$H/state/disk-sweep.log" 2>/dev/null && break; sleep .2; done
echo "--- state/disk-sweep.log"; sed "s#$R#LAB#g" "$H/state/disk-sweep.log" 2>/dev/null || echo "(none)"
echo "leftover env present: $([ -e "$H/data/$ID/env/pyvenv.cfg" ] && echo yes || echo no)"
if [ "$CASE" = delete ]; then
  echo "--- stale 'list' proof handed to the background step while config says delete"
  run FM_DISK_TASK_OUTPUT=list "$CODE/bin/fm-disk-sweep.sh" --clean-task-output "$ID"; echo "exit=$?"
  echo "leftover env present: $([ -e "$H/data/$ID/env/pyvenv.cfg" ] && echo yes || echo no)"
fi
