#!/bin/bash
# usage: drive-scenario.sh <repo> <fixed|base> <s1..s5>  -- real entrypoint + worker, disposable state, real signals
REPO=$1; V=$2; ONLY=$3; exec </dev/null; T=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/fm-lock.XXXXXX")" && pwd -P)
R=$T/root; mkdir -p $R/bin $T/home $T/shim
for f in fm-remote-entrypoint.sh fm-remote-job-lib.sh fm-remote-job-worker.sh; do
  if [ $V = base ]; then git -C $REPO show 81675db2:bin/$f > $R/bin/$f; else cp $REPO/bin/$f $R/bin/$f; fi; done
echo fixture > $R/AGENTS.md; printf '#!/bin/bash\necho "remote says: $1"\n' > $R/bin/fm-hello.sh; chmod +x $R/bin/*.sh
git init -q $R; git -C $R add -A
export FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux
# chmod shim: when armed, delivers a real signal to the worker at the instant its temp files exist
cat > $T/shim/chmod <<S
#!/bin/bash
for a in "\$@"; do case "\$a" in *worker.lock/.\${KIND}.*)
 if [ -e "$T/armed" ]; then rm "$T/armed"; kill -\$SIG \$PPID; sleep 0.3; [ \$SIG = KILL ] && exit 1; fi;; esac; done
exec /bin/chmod "\$@"
S
/bin/chmod +x $T/shim/chmod
serve() { PATH=$T/shim:$PATH KIND=$1 SIG=$2 FM_ROOT_OVERRIDE=$R $R/bin/fm-remote-job-worker.sh --serve & W=$!; }
b() { printf %s "$1" | base64 | tr -d '\n'; }
remote() { local s=$SECONDS; $R/bin/fm-remote-entrypoint.sh 1 "$(b $R)" "$(b $T/home)" "$(printf '%s\0' fm-hello.sh "$1" | base64 | tr -d '\n')"; echo "   exit=$? after $((SECONDS-s))s"; }
lock() { echo "   lock: $(ls -A $L 2>/dev/null | tr '\n' ' ')$([ -d $L ] || echo '(absent)')"; }
stopall() { ps -eo pid=,command= | awk -v w="$R/bin/" 'index($0,w){print $1}' | while read p; do [ $p != $$ ] && kill -KILL $p 2>/dev/null; done; sleep .5; }
new() { stopall; export FM_REMOTE_JOB_STATE_ROOT=$T/$1; L=$T/$1/worker.lock; echo; echo "== [$V] $2"; }
trap 'stopall; rm -rf "$T"' EXIT

if [ $ONLY = s1 ]; then
new s1 "SIGKILL worker while publishing lock owner, wait past 10s, run a remote command"
touch $T/armed; serve pid KILL; wait $W 2>/dev/null; echo "   worker exit=$?"; lock; sleep 12; remote first; remote second; lock
tail -2 $T/s1/logs/*.log 2>/dev/null | sed 's/^/   log: /'
fi
if [ $ONLY = s2 ]; then
new s2 "SIGKILL worker while publishing quarantine during shutdown, then run a remote command"
serve quarantine KILL; sleep 2; touch $T/armed; kill -TERM $W; wait $W 2>/dev/null; echo "   worker exit=$?"; lock; sleep 12; remote after-quarantine; lock
fi
if [ $ONLY = s3 ]; then
new s3 "SIGTERM worker while publishing lock owner: it releases its own lock"
touch $T/armed; serve pid TERM; wait $W 2>/dev/null; echo "   worker exit=$?"; lock
fi
if [ $ONLY = s4 ]; then
new s4 "guard: a fresh (under 10s) lock with temp files is not reclaimed early"
touch $T/armed; serve pid KILL; wait $W 2>/dev/null; before=$(ls -A $L); s=$SECONDS; serve none KILL
sleep 6; echo "   at +6s: unchanged=$([ "$before" = "$(ls -A $L)" ] && echo yes || echo NO)"; lock
while [ "$(cat $L/pid 2>/dev/null)" != $W ] && [ $((SECONDS-s)) -lt 20 ]; do sleep .2; done
echo "   taken over at +$((SECONDS-s))s by new worker: $([ "$(cat $L/pid)" = $W ] && echo yes || echo NO)"; lock
fi
if [ $ONLY = s5 ]; then
new s5 "guard: live owner's old lock with in-flight temp files is untouched by a second worker"
serve none KILL; O=$W; sleep 2; for k in pid start command quarantine; do : > $L/.$k.a1B2c3; done; touch -t 200001010000 $L
before=$(ls -A $L); serve none KILL; wait $W; echo "   second worker exit=$?"
echo "   unchanged=$([ "$before" = "$(ls -A $L)" ] && echo yes || echo NO) owner alive=$(kill -0 $O && echo yes) still owner=$([ "$(cat $L/pid)" = $O ] && echo yes)"; lock
remote live-owner
fi
