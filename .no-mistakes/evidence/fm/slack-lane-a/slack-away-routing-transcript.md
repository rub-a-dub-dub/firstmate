# Lane A proof: an away Slack DM wake reaches the main session

Fixture: real `bin/fm-supervision-host.sh` parked in away mode in a scratch home,
real watcher / wake-grant / drain, a stub engine standing in for the away branch
model. A Slack DM is simulated by appending the row the Lane B listener will
append: `fm_wake_append check slack-push "check: slack-message 42"`.

`host.out` is what the captain's own terminal session is rung with.
`.supervision-host.log` is the host's operator ledger.
`.wake-queue` is the durable queue `read <n>` collects from.
`engine-call-count` is how many times the away branch engine ran.

--------------------------------------------------------------------------------
## BEFORE the change (production files at base 458e450a, same new test)

    $ cat host.out                  # the captain's terminal: nothing about the DM
    watcher: started pid=67017 (beacon fresh)

    $ cat .supervision-host.log
    1796707393  start     gen=host-66857-1796707392  primary=claude
    1796707399  handled   turn=host-66857-1796707392.1  posture=away  rc=0  reports=1 ...  check: rearm-resurface

    $ cat .wake-queue               # empty: the away branch consumed the DM row
    $ cat engine-call-count
    1

The away engine took the Slack row and acknowledged it. The DM never reached
main and is gone from the queue, so collection could never read as the
captain's return.

--------------------------------------------------------------------------------
## AFTER the change (HEAD 3939372) - wake arriving while parked

    $ cat host.out                  # the captain's terminal is rung with the DM wake
    watcher: started pid=12092 (beacon fresh)
    check: slack-message 42

    $ cat .supervision-host.log
    1796707238  start         gen=host-11933-1796707238  primary=claude
    1796707243  pass-through  away  main-only  check: slack-message 42

    $ cat .wake-queue               # still durable for main's `read <n>`
    1796707239  1  check  slack-push  check: slack-message 42

    $ cat engine-call-count
    0

--------------------------------------------------------------------------------
## AFTER the change - row queued before the close, payload the adapter chose

Routing reads the queue key alone, so a payload the listener wrote however it
likes still goes to main (the settled key-only contract).

    $ cat host.out
    watcher: started pid=14939 (beacon fresh)
    check: slack-message 42 (thread 1733)

    $ cat .supervision-host.log
    1796707244  start         gen=host-14653-1796707243  primary=claude
    1796707246  pass-through  away  main-only  check: slack-message 42 (thread 1733)

    $ cat .wake-queue
    1796707243  1  check  slack-push  check: slack-message 42 (thread 1733)

    $ cat engine-call-count
    0

--------------------------------------------------------------------------------
## Slack off is a no-op: ordinary away handling is unchanged

Same host, same away posture, no `slack-push` row ever queued (the state with
Slack disabled, since nothing on this lane appends that key).

    $ cat host.out                  # main stays parked, as before
    watcher: started pid=17961 (beacon fresh)

    $ cat .supervision-host.log
    1796707531  start    gen=host-17795-1796707531  primary=claude
    1796707541  handled  turn=...1  posture=away  rc=0  reports=1 ...  signal: .../state/demo.status
    1796707548  handled  turn=...2  posture=away  rc=0  reports=1 ...  signal: .../state/demo.status

    $ cat engine-call-count
    2

Two away wakes, both handled on the engine, none passed through to main.
