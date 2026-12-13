# Slack ask thread placement — end-to-end evidence

Scenario from the report: Firstmate answered the owner in DM thread `1797131686.646359`
with three decisions, then registered two of them as captain holds. Every
`chat.postMessage` the Slack bridge sends is captured from a loopback Slack API,
driving the real `bin/fm-captain-hold.sh` → `bin/fm-slack.sh` → `bin/fm-slack-post.py`.

## BEFORE (base a1200e7d) — the reported duplication

```
==============================================================
 BEFORE
 Slack DM channel D0CQCKRL2JJ, owner thread root 1797131686.646359
 Firstmate already answered the owner IN THAT THREAD with three
 decisions, and now registers two of them as captain holds.
==============================================================

$ fm-captain-hold.sh hold sri-682-home-mail-table --reason "Which table for the home mail?"
sri-682-home-mail-table
$ fm-captain-hold.sh hold refine-build-batch-dec12 --reason "Refine or batch the Dec 12 build?"
refine-build-batch-dec12

--------------------------------------------------------------
 What Slack actually received (every chat.postMessage sent):
--------------------------------------------------------------
  [1] NEW TOP-LEVEL DM
      channel: D0CQCKRL2JJ
      | *Home mail table*
      | 
      | Which table should the home mail land on?
  [2] NEW TOP-LEVEL DM
      channel: D0CQCKRL2JJ
      | *Dec 12 build*
      | 
      | Refine the build or batch it?

  top-level DMs: 2   thread replies: 0
```

## AFTER (de8aedc8) — same scenario

```
==============================================================
 AFTER
 Slack DM channel D0CQCKRL2JJ, owner thread root 1797131686.646359
 Firstmate already answered the owner IN THAT THREAD with three
 decisions, and now registers two of them as captain holds.
==============================================================

# 1. A question that is ALREADY in the thread binds, it is not restated.
$ fm-captain-hold.sh hold sri-682-home-mail-table --reason ... --slack-thread 1797131686.646359 --already-posted
sri-682-home-mail-table
$ fm-captain-hold.sh hold refine-build-batch-dec12 --reason ... --slack-thread 1797131686.646359 --already-posted
refine-build-batch-dec12

# 2. A NEW question from that conversation is asked as a reply in the thread.
$ fm-captain-hold.sh hold berth-choice-dec12 --reason ... --slack-thread 1797131686.646359
berth-choice-dec12

# 3. Placement is never inferred: a hold that states none is refused.
$ fm-captain-hold.sh hold unplaced-decision --reason "East or west?"
fm-captain-hold: this home mirrors owner asks to Slack: pass --slack-thread <root-ts> for the DM thread that produced this decision, or --top-level to start a new DM
  (exit status 1)

# 4. A deferred hold cannot adopt a question the owner is never asked again.
$ FM_CAPTAIN_HOLD_NOW=2099-01-01... hold deferred-posted --until 2099-02-01 --slack-thread ... --already-posted
fm-captain-hold: --already-posted cannot carry a future --until: the owner is asked on 2099-02-01, so defer with --slack-thread alone

--------------------------------------------------------------
 What Slack actually received (every chat.postMessage sent):
--------------------------------------------------------------
  [1] REPLY in thread 1797131686.646359
      channel: D0CQCKRL2JJ
      | *Berth choice*
      | 
      | East or west berth?

  top-level DMs: 0   thread replies: 1
```
