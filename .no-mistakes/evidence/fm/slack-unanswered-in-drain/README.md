# Unanswered Slack DMs stay listed in every drain

Replay of the reported incident (owner DMs 45 and 46 saved, delivered as
`check: slack-message` wakes, acknowledged without being read) against both
trees, using a firstmate main home with the bridge enabled and paired and a
loopback Slack API. `bin/fm-wake-drain.sh` is what firstmate runs when it
"checks notifications", so its stdout is the end-user surface here.

- `incident-replay-harness.py` - the harness; `python3 -I <harness> <bin dir>`.
- `drain-transcript-before-fix.txt` - base commit 0fe93ec0. After the agent
  acknowledges the wakes without reading, every later drain prints nothing:
  both owner DMs are silently dropped, which is the incident.
- `drain-transcript-after-fix.txt` - target commit 4ac08649. The same drains
  print `UNANSWERED SLACK DMS:` with DM 46 and DM 45, newest first, and keep
  printing them after the wake is acknowledged. DM 45 leaves the section only
  once a reply finishes posting; DM 46 only after it was collected with `read`
  and then checked. Part 2 shows a `check` on a never-collected DM 47 failing
  to clear it, DM 48's 503-queued reply listed as `read, reply queued`, and
  the whole section disappearing when the bridge marker is removed.
