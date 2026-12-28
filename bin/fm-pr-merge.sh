#!/usr/bin/env bash
# Merge a task's PR or MR after recording pr= and any available pr_head= through
# bin/fm-pr-check.sh, so teardown can verify landed work after squash merges.
# The full canonical URL is parsed by bin/fm-pr-lib.sh. A GitHub pull request is
# addressed through gh by the derived owner and repository on the derived host,
# exported as GH_HOST for the whole run, which is github.com or a GitHub
# Enterprise host this home names in config/github-hosts; a GitLab merge
# request is addressed through glab by the project URL rebuilt from the parsed
# host and path, so any instance works and no host is hardcoded; a Forgejo
# pull request is addressed through tea by the derived owner and repository
# plus a "tea login" resolved fresh from the parsed host on every run. A Gerrit
# change is refused outright: that adapter is read-only, and the refusal at the
# parse below owns why.
#
# Usage:
#   fm-pr-merge.sh <task-id> <pr-url> [--attended-override] [--update-branch]
#     [--expected-head <full-sha>]
#     [--allow-red <check>] [--allow-missing <check>] [--allow-no-pipeline]
#     [-- <forge merge flags>]
#   fm-pr-merge.sh -h | --help
#
# Merge method on GitHub defaults to --squash when the caller passes none of
# --squash, --merge, --rebase, or --method after the optional -- separator.
# With the opt-in config/pr-squash-summary presence flag, a GitHub squash merge
# whose caller passed no subject or body takes the PR title and the body's
# "## What Changed" section as its commit text; github_add_squash_summary owns it.
# On Forgejo the merge style defaults to the repository's own
# default_merge_style, read live, and a merge is refused when it cannot be read.
# A GitHub merge is refused unless every pre-merge condition holds, each read
# live at merge time rather than taken from recorded metadata: the pull request
# is open, not a draft, mergeable, free of conflicts, every unwaived check
# is green at the exact current head commit, where github_checks_not_green in bin/fm-pr-lib.sh
# owns what makes a check green and judges each one by its current run, and
# every unwaived check the forge requires for the base branch has reported at
# that head. When mergeable is the only failing condition and reads UNKNOWN,
# meaning GitHub has not finished recomputing it, the caller re-reads and
# re-checks every condition after a short bounded wait instead of refusing;
# once that bound is spent it reports mergeability still pending rather than
# unmergeable, with the same nonzero exit as any other refusal.
# A required check that never reported is absent from the checks
# list rather than red, so github_read_required_contexts (bin/fm-pr-lib.sh) reads the
# required set from classic branch protection and active rulesets. Check-run
# requirements retain their producer app binding: a same-named check run from another app cannot
# satisfy them, and a duplicate name-only entry cannot weaken that binding.
# Unbound requirements match by name. A bound requirement reported as a check
# run also needs a matching producer in the check-runs read at the verified
# head, while one reported as a commit status matches by name, because the
# status carries no app id to compare. Status-creator app binding is not verified
# here, so an attended --attended-override -- --admin merge can bypass that
# protection without a missing-check waiver when a same-named status reported.
# An unreadable producer read still refuses.
# Successfully read requirements remain checked even if another
# source fails, so known missing checks and all read errors are reported together.
# github_branch_rules_unavailable_on_plan owns the narrow plan-unavailable
# exception; every other unreadable required source refuses.
# An absent pull_request check is never read as a passing one. The rule does
# NOT look at the rollup at all - not at whether it is empty, and not at what
# it reports - because the rollup is the very surface that collapsed "no CI
# configured" and "the checks never arrived" into one green-looking string.
# The rule has two
# steps. First, per-pull-request: does any workflow's pull_request trigger
# actually apply to THIS pull request (github_repo_has_pr_ci_workflow)? A
# workflow file declaring the trigger at all is only half the question: a
# declared trigger's own base-branch and path filters are then judged against
# this pull request's base branch and changed files
# (github_workflow_applies_to_pr), because a trigger whose filters never fire
# for this pull request - a paths filter none of this pull request's files
# touch, a branches filter that excludes this pull request's base - produces
# no run by construction, and GitHub was never going to check it. An
# applicable trigger ARMS the rule; a repository with no pull_request-
# triggered workflow at all, or one where every such workflow's filters
# confirm none of them cover this pull request, genuinely has no PR CI for
# this pull request, absence of checks there is expected, and it merges
# exactly as it did before this gate existed. This is a text heuristic over
# each workflow's YAML, not a real parser, so a filter it cannot confidently
# evaluate - an unfamiliar glob form, a changed-file list it could not read -
# is never resolved toward "does not apply": it counts the pull request as
# covered instead, because refusing a mergeable pull request is recoverable
# by hand while merging an unchecked one is not. Each workflow's text is read
# at the pull request's own MERGE ref - the head merged into the base, the
# tree GitHub itself resolves a pull_request run from - and at no other ref,
# so the filters judged here are the filters GitHub evaluates: a long-lived
# base branch whose filters differ from the default branch's is judged by its
# own copy of them, and a pull request that edits .github/workflows/ is judged
# by its own edit rather than by a committed copy that no longer describes the
# run. A merge ref that cannot be established leaves the read inconclusive and
# disarms the rule, the same as any other read that never confirmed an absence.
# pull_request_target
# deliberately does NOT arm it, even though it is also a pull-request
# trigger: GitHub records such a run under the pull_request_target event and
# against the BASE branch's SHA, so it can never appear in step two's
# head-SHA-filtered pull_request count no matter how that query is widened.
# Absence is therefore expected by construction for a repository whose only
# PR trigger is pull_request_target, which is exactly what step one exists to
# exempt; arming on it would instead trap every one of that repository's pull
# requests in a refusal its green, running CI can never clear. Second,
# per-head: once a trigger is confirmed to apply, the current head must show
# at least one Actions run whose event is pull_request
# (github_check_dropped_ci_event), counted through the API's own event filter
# rather than by whether any run object exists at the SHA - a workflow_dispatch
# diagnostic run leaves a run on the same SHA without ever carrying the
# pull_request event and without ever attaching to the PR, and counting it
# would read a manual diagnostic as proof the checks arrived. A run count of
# zero refuses the merge, whatever the rollup says beside it, and the age of
# the delivery chooses the wording: "not arrived yet, re-check" while it is
# younger than the grace window, a suspected dropped event once it is older,
# because GitHub's own pull_request delivery to Actions can silently drop for a
# given push. That age also decides how the branch-update wait below treats the
# refusal: inside the grace window it is an unreported check like any other, so
# the polling budget re-checks it, while the older dropped-event verdict is a
# non-transient refusal that stops the wait at once. Older than the Actions run
# retention window, though, a zero count
# is expired evidence rather than a confirmed absence - GitHub has purged the
# runs, no retry can ever bring them back, and a refusal no retry can clear
# would leave merging outside firstmate as the operator's only route - so that
# one age disarms the check with a note instead of refusing. Every age is
# measured from the LATER of the head commit's own date and the pull request's
# createdAt, the moment a delivery could first have been expected, so an old
# branch opened as a fresh pull request is judged on its fresh delivery rather
# than exempted by a commit date that says nothing about whether any run was
# ever created; never from the pull request's updatedAt, which any comment,
# label or approval bumps and which would therefore reset the clock on the
# ordinary approve-then-merge path. A date that cannot be read therefore keeps
# the refusal: it falls back to the wording that names both delivery causes,
# never to the retention exemption. A read taken BEFORE any absence is
# confirmed - an unestablished merge ref, an unreadable workflow listing, an
# unreadable run count - leaves today's merge behavior untouched, and every
# stand-down, including a filter-confirmed one, says so on stderr, because an
# inconclusive read must never become a refusal a healthy pull request cannot
# clear and an exemption must never be granted in silence.
# Every failing condition is reported, not just the first.
# The verified head is then passed to gh as
# --match-head-commit, so a push that lands between that read and the merge
# fails the merge instead of landing commits nothing verified.
# For GitHub repositories in config/pr-macos, require a local stock Bash
# pass for the final head (including after --update-branch). Run the check
# separately via bin/fm-pr-macos.sh <pr-url>. These repositories refuse
# --auto and any base branch not proven free of a merge queue, because a
# later merge could land a head without that pass.
# An optional --expected-head <full-sha> pins the commit the caller already
# reviewed. It must be one full lowercase hex commit of 40 or 64 characters,
# given once as its own argument. The initial live head must equal it or the
# request is refused before any forge write. The forge head match receives that same
# supplied value on GitHub, GitLab, and Forgejo. A later preflight in this run
# does not replace it with a newly read head. Omitting the flag keeps the
# previous behavior: the live head read at verification is the matched value.
# Reading that state needs gh and jq, and either one absent stops the merge before any
# state is recorded. An attended --allow-red <check-name> may be passed once,
# with the name as a separate argument; it waives only checks with that exact
# name, still requires every other check green, and still binds the head. Its
# twin, an attended --allow-missing <check-name>, follows the same rules for one
# required check that has not reported: it waives only that exact name, still
# requires every other required check to have reported and every check to be
# green unless separately waived by --allow-red. It matches the required
# context name even for an app-bound requirement, and never waives an unreadable
# required source or producer read. Both are
# refused while the away-posture record exists, and neither
# applies on GitLab, where a merge already requires the head pipeline to have
# succeeded, or on Forgejo, where a merge already requires the head's combined
# commit status to have succeeded. After gh returns success, GitHub's live
# state is read back and
# accepted only when the pull request is merged or in the merge queue. gh's
# GraphQL API supplies that queue-aware read; when that read fails, gh-axi's
# own view still proves a landed merge, and every outcome it cannot prove
# refuses, reporting the failed gh read and naming both failed reads when the
# gh-axi view could not prove the outcome either.
# A separate attended --waive-no-ci-evidence <pr-url> may be passed once,
# naming the exact pull request being merged as its own argument; it waives
# only the confirmed-absence refusal above (the grace and dropped verdicts of
# github_check_dropped_ci_event), never a red or missing named check, which
# --allow-red already owns, and never any other refusal condition in this
# script. Its argument must equal this invocation's own canonical URL, so a
# copied flag can never carry over onto a different pull request. Like
# --allow-red it is refused while the away-posture record exists and never
# applies on GitLab, where a merge already requires the head pipeline to have
# succeeded, or on Forgejo, where a merge already requires the head's combined
# commit status to have succeeded. When it actually waives a refusal that
# would otherwise have fired, the merge's persisted authority is recorded as
# attended-ci-waived instead of attended, so the waiver survives in
# state/<task-id>.merge-authority and in the captain-facing merge outcome
# (bin/fm-merge-authority-lib.sh, bin/fm-merge-outcome-lib.sh); passing it
# when no such refusal actually fires leaves the ordinary attended authority
# unchanged.
# A used waiver also changes what this run itself announces: because the
# waived head had no check report at all, its verified line drops the
# ordinary "every required check green" claim, reporting instead that no
# check is red at that head - naming any check --allow-red waived, so the
# line stays true when both escapes compose - and that the head's missing
# CI evidence was waived. The stand-downs above, which concluded no CI
# evidence was ever obtainable rather than overriding any, keep the
# ordinary wording.
# A source-branch update is only a substep of an already-authorized merge
# request: fm-pr-merge resolves the merge authority, passes the captain-hold
# check and full live preflight, then re-resolves authority under the merge
# locks before it updates. This helper has no standalone branch-update path;
# any refused pre-update guard stops before the update.
# Updating a green BEHIND GitHub PR requires explicit --update-branch consent on the
# authorized merge request; without it, refusal leaves the source branch alone.
# Consent includes retaining the update if checks on the new head later fail.
# With that opt-in, any merge method may update the branch.
# A supplied --expected-head remains pinned through the update: the source
# branch may advance under explicit consent, but merging that new head needs
# a new authorized request naming it as the expected head.
# The REST update is bound to the verified old head with expected_head_sha;
# a concurrent push refuses the update without changing that replacement head,
# and this request never retries against the newly observed head.
# An accepted update uses GitHub's merge-commit default. Under the merge and
# away locks, a shared polling budget (15 seconds by default) covers waiting for
# the new head to appear, recording it, and waiting for its checks and a transient
# UNKNOWN mergeable state to settle. Every poll repeats the full preflight,
# even before the updated head appears. A draft, closed PR, conflict, unreadable
# required-check source or producer, or any other non-transient refusal stops
# the wait immediately, even while checks are pending or missing. Any unwaived
# failed check also refuses immediately. These refusals release both locks and
# report the actual reason without advice to retry once checks pass. Only an
# unseen updated head, unsettled checks, or UNKNOWN mergeability are awaited.
# If that budget expires, the helper stops without merging and says to run
# the merge again once checks pass.
# If the pull request remains open and the base branch has an effective
# merge_queue rule, an attended refusal names the queue's configured merge
# method and exact --attended-override -- --auto --<method> retry flags. While
# the away-posture record exists, asynchronous merge requests are refused and
# queue retry flags are not offered because they would outlive away authority.
# An attended caller that already passed the configured method with --auto is
# told instead that the accepted request has not entered the queue and its queue
# state has to be re-checked.
# No method is selected for the caller in any case. A rules response that names
# no queue rule, one that could not be read, rules that disagree, and a method
# this script does not recognise are four distinct outcomes and are reported
# apart, because each one leaves the operator somewhere different.
# A caller-requested --auto that leaves the pull request neither merged nor
# queued is refused the same way and says auto-merge was armed with nothing
# landed or queued yet, or, when the merge command itself failed, that auto-merge
# was only requested; both are read from the caller's own arguments rather than
# from the forge's prose.
# Every refusal that follows a merge command which returned success quotes that
# command's own output, marked as the forge's text and kept apart from this
# script's verdict, including the refusal for an outcome that cannot be read;
# a merge command that failed keeps its original error surfaced raw and first.
# GitLab adds no method flag at all: its merge method is the project's own
# setting, which the merge API applies, and imposing squash there would override
# that convention rather than mirror the GitHub default.
#
# A GitLab merge is refused unless every pre-merge condition holds, each read
# live at merge time rather than taken from recorded metadata: the merge request
# is open, detailed_merge_status is mergeable, has_conflicts is false,
# blocking_discussions_resolved is true, and the head pipeline succeeded at the
# exact current head commit. Every failing condition is reported, not just the
# first. An attended --allow-no-pipeline, for a repository that deliberately
# runs no merge request pipeline, waives only the pipeline condition and only
# when GitLab reports head_pipeline as present and null: a failed, running,
# canceled, or stale pipeline still refuses, every other condition still
# holds, and a project that requires a pipeline to succeed still refuses
# through detailed_merge_status. It is refused while the away-posture record
# exists and on any forge other than GitLab. The verified head is then passed
# to glab as --sha, so a push that lands between that read and the merge fails
# the merge instead of landing commits nothing verified. A recorded pr_head that disagrees with the live head is
# reported rather than trusted, because a rebase moves the head and leaves the
# recorded value stale. Reading that state needs glab and jq, and either one
# absent stops the merge before any state is recorded.
#
# A Forgejo merge is refused unless every pre-merge condition holds, each read
# live at merge time: the pull request is open, not a draft, mergeable is
# true, and the combined commit status at the exact current head, read across
# every status page, is success (an unconfigured status, reported as "none",
# refuses rather than being treated as nothing to check, the same reading
# GitLab's null head_pipeline gets above). Every
# failing condition is reported, not just the first. tea exposes no head-
# binding flag on its own merge subcommand, so the verified head is instead
# passed as head_commit_id to a direct call against Forgejo/Gitea's REST API
# (through "tea api"), which rejects a mismatched value with "head out of
# date" - verified against a real instance, along with every claim below about
# tea's and the API's exact behavior. Also unlike gh and glab, that API call
# reports an HTTP-level failure with exit status 0, so the merge is never
# judged by its own exit status: only a follow-up read confirming merged=true
# counts as landed. tea addresses a repository by owner/repository slug only;
# the host comes from a named "tea login" rather than the URL the way gh and
# glab take one, so the login registered for the parsed host is re-resolved
# fresh at merge time (bin/fm-pr-check.sh already required one at arm time,
# but a login can be renamed or removed afterwards). Reading and merging both
# need tea and jq, and either one absent stops the merge before any state is
# recorded. Forgejo has no merge-queue or scheduled-merge concept, so unlike
# GitHub and GitLab there is no away-mode async/queued case to detect: every
# accepted Forgejo merge here is immediate, and any caller-passed extra
# argument beyond a merge method is refused rather than silently dropped,
# because there is no established translation from a gh/glab-style flag into
# a Forgejo API field yet.
#
# Before any forge merge, the task's existing per-task control lock
# serializes the captain-hold check through the forge command. A still-held or
# unreadable row refuses before that command, so a captain approval must be
# recorded as an `answer --release` before this entrypoint is invoked. While
# an away record exists (a quiet-mode record is a present captain, so its
# merges stay attended: bin/fm-afk-contract.sh mode) any green merge may
# proceed under away authority:
# the record's presence is the whole mechanical fact, and which merge the
# captain's away words meant is the supervision session's reading
# (bin/fm-branch-prompt.sh "Postures"). An unreadable record refuses rather
# than being skipped, neither posture releases a captain hold, and away
# authority lapses when the record is archived.
# The authority read and synchronous forge command share the away record's
# cross-subsystem lock, which bin/fm-afk-contract.sh owns, closing the common
# live-owner TOCTOU; failure to take it refuses before the forge call. Async and
# queued paths are refused while away. Two confused-agent-grade limitations are
# accepted rather than hidden: queue or base changes after GitHub's preflight can
# still enqueue, and killing this shell can orphan a forge child after stale-lock
# recovery. docs/architecture.md owns those away-merge limits, while
# docs/captain-hold-lifecycle.md owns the separate merge-to-cleanup residual.
# A failed forge command releases the lock after it returns. A successful one
# retains the lock until the accepted merge authority is persisted against the
# still-matching task metadata.
#
# Extra args must not include --repo or -R in any form, including a bundled
# short-option cluster such as -yR, because the repository comes only from the
# URL, nor --sha or --match-head-commit. The head match is the live read, or
# the supplied --expected-head when the caller passed one. An existing task-meta
# pr= must equal the requested canonical URL,
# unless that bound PR has already merged - proven by its recorded merge
# notification - in which case the task's next PR is accepted so several PRs
# from one task can each merge in turn; while the bound PR is still unmerged a
# different URL is refused. Auto-merge (--auto), a protection bypass
# (--admin), and branch
# deletion (--delete-branch, -d and short-flag clusters, and GitLab's
# --remove-source-branch) are refused by default; --attended-override, parsed
# before the optional -- separator, re-enables those forge flags for an
# explicit captain instruction and never skips the live green check, the
# away-record read, or a captain hold.
#
# Usage: fm-pr-merge.sh <task-id> <pr-url> [--attended-override] [--update-branch] [--expected-head <full-sha>] [--allow-red <check-name>] [--allow-missing <check-name>] [--allow-no-pipeline] [--waive-no-ci-evidence <pr-url>] [-- <extra forge merge args>]
#
# On GitLab, this script confirms the MR is actually merged before reporting it;
# an auto-merge-queued or unconfirmed request leaves the poll armed and records
# no landed outcome. bin/fm-merge-outcome-lib.sh owns a confirmed merge's
# destination, normal-case deduplication, and at-least-once recovery.
# A landed merge whose outcome cannot be written is reported loudly rather than
# misreported as a failed merge.
set -eu

usage() {
  sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'
}

case "${1:-}" in
  -h | --help)
    usage
    exit 0
    ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-pr-macos-lib.sh
. "$SCRIPT_DIR/fm-pr-macos-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-merge-outcome-lib.sh
. "$SCRIPT_DIR/fm-merge-outcome-lib.sh"
# shellcheck source=bin/fm-merge-authority-lib.sh
. "$SCRIPT_DIR/fm-merge-authority-lib.sh"
# shellcheck source=bin/fm-afk-contract.sh
. "$SCRIPT_DIR/fm-afk-contract.sh"

# How long after a pull_request delivery could first have been expected an
# absent run still counts as "not arrived yet" rather than a suspected dropped
# event. Fixed rather than tunable, and read against the real clock with no
# override seam of any kind, because anything an environment can supply here is
# an override of a merge gate that exists to be un-overridable; tests pin "now"
# by mocking date itself.
FM_PR_MERGE_CI_GRACE_SECS=300

# How long a pull_request-event run stays queryable at its head SHA: GitHub
# retains Actions run history for 90 days, so past that an empty count at a
# head is evidence that expired rather than evidence CI never applied, and the
# count alone cannot tell the two apart. Fixed and un-overridable for the same
# reason the grace window above is - a seam here would be a seam for waiving
# the gate - and deliberately the retention floor rather than a day less, so a
# head whose runs may well still exist keeps refusing.
FM_PR_MERGE_CI_RETENTION_SECS=7776000

if [ "$#" -lt 2 ]; then
  echo "error: invalid PR merge request" >&2
  exit 2
fi
ID=$1
RAW_URL=$2
if ! fm_pr_task_id_valid "$ID" || ! fm_pr_url_parse "$RAW_URL"; then
  echo "error: invalid PR merge request" >&2
  exit 2
fi
URL=$FM_PR_URL
PROVIDER=$FM_PR_PROVIDER
PR_HOST=$FM_PR_HOST
PR_PATH=$FM_PR_PATH
PR_OWNER=$FM_PR_OWNER
PR_REPO=$FM_PR_REPO
PR_NUMBER=$FM_PR_NUMBER
# gh and gh-axi address github.com unless told otherwise, so a GitHub Enterprise
# host is exported once here and every forge call this run makes addresses the
# host the parsed identity names, including the gh merge command that carries
# only owner and repository. A gitlab, gerrit, or forgejo run keeps its own
# per-call host handling.
if [ "$PROVIDER" = github ]; then
  fm_pr_github_host_export "$PR_HOST"
fi
# glab resolves the instance from the project URL passed to -R, so the host is
# rebuilt from the parsed identity rather than read from any ambient default.
PROJECT_URL="https://$FM_PR_HOST/$FM_PR_PATH"
# Firstmate never submits a Gerrit change, even though gerrit-axi can, so the
# refusal is stated rather than left as a silently absent provider branch.
# Submitting a Gerrit change means first recording a Code-Review+2, which is a
# positive attributed claim that a named human approved the change, read by
# colleagues and by any audit of the repository. Firstmate must not manufacture
# one. The server permitting self-approval is what makes this a policy boundary
# rather than a capability limit, so it is enforced here rather than assumed.
if [ "$PROVIDER" = gerrit ]; then
  echo "error: firstmate does not submit a Gerrit change: submitting requires an attributed human approval it must not manufacture, so a human submits the change on the server" >&2
  exit 2
fi
shift 2
ATTENDED_OVERRIDE=false
UPDATE_BRANCH=false
ALLOW_NO_PIPELINE=false
ALLOW_RED=()
ALLOW_MISSING=()
WAIVE_NO_CI_EVIDENCE=false
WAIVE_NO_CI_EVIDENCE_URL=
EXPECTED_HEAD=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --attended-override)
      ATTENDED_OVERRIDE=true
      shift
      ;;
    --update-branch)
      UPDATE_BRANCH=true
      shift
      ;;
    --update-branch=*)
      echo "error: --update-branch takes no value" >&2
      exit 2
      ;;
    --attended-override=*)
      echo "error: --attended-override takes no value" >&2
      exit 2
      ;;
    --allow-red)
      [ -n "${2:-}" ] || { echo "error: --allow-red requires a check name" >&2; exit 2; }
      [ "${#ALLOW_RED[@]}" -eq 0 ] || { echo "error: --allow-red may be specified only once" >&2; exit 2; }
      ALLOW_RED+=("$2")
      shift 2
      ;;
    --allow-red=*)
      echo "error: --allow-red requires a separate check name argument" >&2
      exit 2
      ;;
    --allow-missing)
      [ -n "${2:-}" ] || { echo "error: --allow-missing requires a check name" >&2; exit 2; }
      [ "${#ALLOW_MISSING[@]}" -eq 0 ] || { echo "error: --allow-missing may be specified only once" >&2; exit 2; }
      ALLOW_MISSING+=("$2")
      shift 2
      ;;
    --allow-missing=*)
      echo "error: --allow-missing requires a separate check name argument" >&2
      exit 2
      ;;
    --waive-no-ci-evidence)
      [ -n "${2:-}" ] || { echo "error: --waive-no-ci-evidence requires the pull request URL as its argument" >&2; exit 2; }
      [ "$WAIVE_NO_CI_EVIDENCE" = false ] || { echo "error: --waive-no-ci-evidence may be specified only once" >&2; exit 2; }
      WAIVE_NO_CI_EVIDENCE=true
      WAIVE_NO_CI_EVIDENCE_URL=$2
      shift 2
      ;;
    --waive-no-ci-evidence=*)
      echo "error: --waive-no-ci-evidence requires a separate pull request URL argument" >&2
      exit 2
      ;;
    --allow-no-pipeline)
      ALLOW_NO_PIPELINE=true
      shift
      ;;
    --allow-no-pipeline=*)
      echo "error: --allow-no-pipeline takes no value" >&2
      exit 2
      ;;
    --expected-head)
      if [ -n "$EXPECTED_HEAD" ]; then
        echo "error: --expected-head may be specified only once" >&2
        exit 2
      fi
      case "${2:-}" in
        ''|--*)
          echo "error: --expected-head requires a full commit sha" >&2
          exit 2
          ;;
      esac
      EXPECTED_HEAD=$2
      shift 2
      ;;
    --expected-head=*)
      echo "error: --expected-head requires a separate full commit sha argument" >&2
      exit 2
      ;;
    --) shift; break ;;
    *) break ;;
  esac
done
if [ "$UPDATE_BRANCH" = true ] && [ "$PROVIDER" != github ]; then
  echo "error: --update-branch applies only to GitHub" >&2
  exit 2
fi
if [ -n "$EXPECTED_HEAD" ] && ! fm_pr_head_valid "$EXPECTED_HEAD"; then
  echo "error: --expected-head requires a full lowercase commit sha" >&2
  exit 2
fi
# --allow-red names one check run to waive, which only GitHub's per-check
# reading can match. GitLab and Forgejo each collapse their checks into a
# single head verdict - a head pipeline status and a combined commit status -
# so there is no per-check name to waive there; GitLab's only waiver is the
# whole-pipeline absence --allow-no-pipeline covers. Refuse the combination
# rather than accept a flag that would be silently dropped into a refusal the
# caller cannot explain.
if [ "${#ALLOW_RED[@]}" -gt 0 ]; then
  case "$PROVIDER" in
    gitlab)
      echo "error: --allow-red does not apply to GitLab, where a merge already requires the head pipeline to have succeeded; --allow-no-pipeline waives only a merge request with no head pipeline at all" >&2
      exit 2
      ;;
    forgejo)
      echo "error: --allow-red does not apply to Forgejo, where a merge already requires the head's combined commit status to have succeeded" >&2
      exit 2
      ;;
  esac
fi
# --allow-no-pipeline waives only GitLab's own reading of a merge request that
# has no head pipeline at all. GitHub's per-check waivers and Forgejo's
# combined status have no such state to waive, so it is refused there too.
if [ "$ALLOW_NO_PIPELINE" = true ] && [ "$PROVIDER" != gitlab ]; then
  echo "error: --allow-no-pipeline applies only to GitLab, where it waives a merge request that has no head pipeline at all" >&2
  exit 2
fi
if [ "${#ALLOW_MISSING[@]}" -gt 0 ]; then
  case "$PROVIDER" in
    gitlab)
      echo "error: --allow-missing does not apply to GitLab, where a merge already requires the head pipeline to have succeeded; --allow-no-pipeline waives only a merge request with no head pipeline at all" >&2
      exit 2
      ;;
    forgejo)
      echo "error: --allow-missing does not apply to Forgejo, where a merge already requires the head's combined commit status to have succeeded" >&2
      exit 2
      ;;
  esac
fi
if [ "$WAIVE_NO_CI_EVIDENCE" = true ] && [ "$WAIVE_NO_CI_EVIDENCE_URL" != "$URL" ]; then
  echo "error: --waive-no-ci-evidence must name the exact pull request being merged ($URL)" >&2
  exit 2
fi
if [ "$WAIVE_NO_CI_EVIDENCE" = true ]; then
  case "$PROVIDER" in
    gitlab)
      echo "error: --waive-no-ci-evidence does not apply to GitLab, where a merge already requires the head pipeline to have succeeded" >&2
      exit 2
      ;;
    forgejo)
      echo "error: --waive-no-ci-evidence does not apply to Forgejo, where a merge already requires the head's combined commit status to have succeeded" >&2
      exit 2
      ;;
  esac
fi

caller_has_merge_method() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --squash|--merge|--rebase|--method|--method=*) return 0 ;;
    esac
  done
  return 1
}

# The merge method the caller's own extra arguments named, in the --flag,
# --method <value> and --method=<value> forms caller_has_merge_method accepts.
caller_merge_method() {
  local arg method='' pending=false
  for arg in "$@"; do
    if [ "$pending" = true ]; then
      method=$arg
      pending=false
      continue
    fi
    case "$arg" in
      --squash) method=squash ;;
      --merge) method=merge ;;
      --rebase) method=rebase ;;
      --method) pending=true ;;
      --method=*) method=${arg#--method=} ;;
    esac
  done
  printf '%s' "$method"
}

# Whether the caller's own extra arguments asked for auto-merge, including the
# --flag=value spelling the forge's flag parser accepts. --disable-auto cancels
# the request, and gh exposes no short option that could bundle either flag.
caller_requested_auto_merge() {
  local arg requested=1
  for arg in "$@"; do
    case "$arg" in
      --auto) requested=0 ;;
      --auto=*)
        case "${arg#--auto=}" in
          [tT]|[tT][rR][uU][eE]|1) requested=0 ;;
          *) requested=1 ;;
        esac
        ;;
      --disable-auto) requested=1 ;;
    esac
  done
  return "$requested"
}

# Whether the caller's own extra arguments set the commit subject or body,
# including gh's -t, -b, and -F short options inside a short-option cluster.
caller_has_commit_text() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --subject|--subject=*|--body|--body=*|--body-file|--body-file=*) return 0 ;;
      --*) ;;
      -*[tbF]*) return 0 ;;
    esac
  done
  return 1
}

# The "## What Changed" section of the PR body on stdin, without its heading
# or surrounding blank lines. It ends at the next level-two heading or the
# no-mistakes attestation comment; nothing is printed when it is absent.
# Lines inside a fenced code block (``` or ~~~, closed by a run of the same
# character at least as long) are never read as a heading or that comment;
# a ``` line whose info string holds a backtick is inline code, not a fence.
what_changed_section() {
  tr -d '\r' | awk '
    # The fence run a line opens or closes with: up to three spaces of
    # indent, then three or more backticks or tildes; empty when none. A
    # backtick run followed by another backtick is inline code, not a fence.
    function fence_run(line,   s, c, n) {
      s = line
      sub(/^ ? ? ?/, "", s)
      c = substr(s, 1, 1)
      if (c != "`" && c != "~") return ""
      n = 0
      while (substr(s, n + 1, 1) == c) n++
      if (n < 3) return ""
      if (c == "`" && index(substr(s, n + 1), "`")) return ""
      return substr(s, 1, n)
    }
    {
      run = fence_run($0)
      if (fence != "") {
        rest = $0
        sub(/^ ? ? ?/, "", rest)
        rest = substr(rest, length(run) + 1)
        if (run != "" && substr(run, 1, 1) == substr(fence, 1, 1) \
          && length(run) >= length(fence) && rest ~ /^[[:space:]]*$/) fence = ""
        if (inside) lines[++n] = $0
        next
      }
      if (run != "") {
        fence = run
        if (inside) lines[++n] = $0
        next
      }
    }
    /^## / { if (inside) exit; if ($0 ~ /^## What Changed[[:space:]]*$/) { inside = 1; next } }
    inside && /^<!-- no-mistakes-/ { exit }
    inside { lines[++n] = $0 }
    END {
      first = 1; last = n
      while (first <= last && lines[first] ~ /^[[:space:]]*$/) first++
      while (last >= first && lines[last] ~ /^[[:space:]]*$/) last--
      for (i = first; i <= last; i++) print lines[i]
    }'
}

# Opt-in config/pr-squash-summary: a GitHub squash merge whose caller passed no
# commit text of its own gets the PR title plus " (#N)" as its subject and the
# body's What Changed section as its body. Without that section, or when the PR
# text cannot be read, the repository's own squash text stands.
github_add_squash_summary() {
  local json title body
  case "$(caller_merge_method "$@")" in
    ''|[sS][qQ][uU][aA][sS][hH]) ;;
    *) return 0 ;;
  esac
  [ -e "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/pr-squash-summary" ] || return 0
  caller_has_commit_text "$@" && return 0
  if ! json=$(gh pr view "$URL" --json title,body 2>/dev/null) \
    || ! title=$(printf '%s' "$json" | jq -er '.title | strings | select(length > 0)' 2>/dev/null) \
    || ! body=$(printf '%s' "$json" | jq -r '.body // "" | strings' 2>/dev/null); then
    printf 'note: could not read the title and body of %s; the squash commit keeps the repository default text\n' "$URL" >&2
    return 0
  fi
  body=$(printf '%s\n' "$body" | what_changed_section)
  [ -n "$body" ] || return 0
  merge_args+=(--subject "$title (#$PR_NUMBER)" --body "$body")
}

reject_repo_overrides() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --repo|--repo=*)
        echo "error: extra merge arguments must not override the repository" >&2
        return 1
        ;;
      --*) ;;
      # A single-dash argument is a short-option cluster, which both CLIs expand
      # one character at a time, so -yR carries --repo exactly as a bare -R does.
      -*R*)
        echo "error: extra merge arguments must not override the repository" >&2
        return 1
        ;;
    esac
  done
}

reject_head_overrides() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --sha|--sha=*|--match-head-commit|--match-head-commit=*)
        echo "error: extra merge arguments must not override the head commit" >&2
        return 1
        ;;
    esac
  done
}

reject_protected_forge_args() {
  local arg
  [ "$ATTENDED_OVERRIDE" = true ] && return 0
  for arg in "$@"; do
    case "$arg" in
      --auto|--auto=*|--admin|--admin=*|--delete-branch|--delete-branch=*|--remove-source-branch|--remove-source-branch=*)
        echo "error: extra merge arguments must not request auto-merge, a protection bypass, or branch deletion; pass --attended-override only for an explicit captain instruction" >&2
        return 1
        ;;
      --*) ;;
      # A single-dash argument is a short-option cluster. -d is gh's
      # --delete-branch, and -yd carries it the same way -yR carries --repo.
      -*d*)
        echo "error: extra merge arguments must not request auto-merge, a protection bypass, or branch deletion; pass --attended-override only for an explicit captain instruction" >&2
        return 1
        ;;
    esac
  done
}

reject_repo_overrides "$@" || exit 1
reject_head_overrides "$@" || exit 1
reject_protected_forge_args "$@" || exit 1

FM_PR_GITHUB_AUTO_REQUESTED=false
if [ "$PROVIDER" = github ] && caller_requested_auto_merge "$@"; then
  FM_PR_GITHUB_AUTO_REQUESTED=true
fi
FM_PR_GITLAB_ASYNC_REQUESTED=false
if [ "$PROVIDER" = gitlab ]; then
  for arg in "$@"; do
    case "$arg" in
      --auto-merge|--when-pipeline-succeeds) FM_PR_GITLAB_ASYNC_REQUESTED=true ;;
      --auto-merge=*|--when-pipeline-succeeds=*)
        case "${arg#*=}" in
          [tT]|[tT][rR][uU][eE]|1) FM_PR_GITLAB_ASYNC_REQUESTED=true ;;
          [fF]|[fF][aA][lL][sS][eE]|0) FM_PR_GITLAB_ASYNC_REQUESTED=false ;;
        esac
        ;;
    esac
  done
fi
FM_PR_AWAY_POSTURE=false
# Set true only inside github_verify_mergeable, and only when
# --waive-no-ci-evidence actually stood in for a refusal that would otherwise
# have fired (grace or dropped); passing the flag when neither verdict fires
# leaves this false and the merge's authority ordinary attended.
FM_PR_NO_CI_EVIDENCE_WAIVED=false

fm_backlog_directory_present "$STATE" "state directory" || {
  echo "error: PR merge refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
}
META="$STATE/$ID.meta"

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# Role partition: merging is MAIN-owned while attended; the Pi supervision
# branch reports the green PR and never merges (contract: bin/fm-lease-lib.sh;
# no-op in homes without a branch actor). While the away-posture record exists
# main is parked and this one action relocates to the branch, which then meets
# exactly the same gates below as main would: green at its live head,
# synchronous, under the record lock. This precedes
# reading the task record, because the wrong actor is refused for its role
# whatever that record says.
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
fm_lease_forbid_branch "PR merge (fm-pr-merge)" --away-relocated

if [ ! -f "$META" ] || [ -L "$META" ]; then
  echo "error: task metadata is unavailable" >&2
  exit 1
fi
if ! fm_backlog_meta_spawn_gen_optional "$META" "$STATE"; then
  echo "error: PR merge refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
fi
MERGE_EXPECTED_SPAWN_GEN=$FM_BACKLOG_META_SPAWN_GEN

MERGE_CONTROL_LOCK=
MERGE_META_LOCK=
merge_control_cleanup() {
  [ -z "$MERGE_META_LOCK" ] || fm_lock_release "$MERGE_META_LOCK" || true
  fm_afk_contract_lock_release || true
  [ -z "$MERGE_CONTROL_LOCK" ] || fm_lock_release "$MERGE_CONTROL_LOCK" || true
}
trap merge_control_cleanup EXIT
MERGE_CONTROL_LOCK="$STATE/.control-$ID.lock"
fm_lock_acquire_wait "$MERGE_CONTROL_LOCK"
# This run now holds the task's control lock, so any gate it runs must not take
# that same lock again: a local-only named-head pin would otherwise deadlock
# against its own merge. Exported for bin/fm-pr-check.sh, which passes
# control-locked to fm_dod_accept_ship_done when it sees this marker.
FM_MERGE_HOLDS_CONTROL_LOCK=1
export FM_MERGE_HOLDS_CONTROL_LOCK
if ! fm_backlog_meta_spawn_gen_optional "$META" "$STATE"; then
  echo "error: task $ID changed while waiting to merge; refusing: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
fi
if [ "$FM_BACKLOG_META_SPAWN_GEN" != "$MERGE_EXPECTED_SPAWN_GEN" ]; then
  echo "error: task $ID changed incarnation while waiting to merge; refusing" >&2
  exit 1
fi

# Reading the merge request state needs both tools. Report them together and
# before anything is recorded, so a missing tool is a named prerequisite rather
# than a merge that is armed and then refused for an unexplained reason.
GITLAB_MISSING=
if [ "$PROVIDER" = gitlab ]; then
  command -v glab >/dev/null 2>&1 || GITLAB_MISSING="glab"
  if ! command -v jq >/dev/null 2>&1; then
    GITLAB_MISSING="${GITLAB_MISSING:+$GITLAB_MISSING and }jq"
  fi
  if [ -n "$GITLAB_MISSING" ]; then
    echo "error: merging a GitLab merge request requires $GITLAB_MISSING on PATH" >&2
    exit 1
  fi
fi
GITHUB_MISSING=
if [ "$PROVIDER" = github ]; then
  command -v gh >/dev/null 2>&1 || GITHUB_MISSING="gh"
  if ! command -v jq >/dev/null 2>&1; then
    GITHUB_MISSING="${GITHUB_MISSING:+$GITHUB_MISSING and }jq"
  fi
  if [ -n "$GITHUB_MISSING" ]; then
    echo "error: merging a GitHub pull request requires $GITHUB_MISSING on PATH" >&2
    exit 1
  fi
fi
# tea addresses a repo by slug only; the host comes from a named "tea login"
# rather than the URL, so the login registered for this exact host is
# resolved here too (bin/fm-pr-check.sh already refused arming without one,
# but a login can be removed or renamed after arming, so this is re-derived
# fresh rather than trusted from that earlier check).
FORGEJO_MISSING=
FORGEJO_LOGIN=
if [ "$PROVIDER" = forgejo ]; then
  command -v tea >/dev/null 2>&1 || FORGEJO_MISSING="tea"
  if ! command -v jq >/dev/null 2>&1; then
    FORGEJO_MISSING="${FORGEJO_MISSING:+$FORGEJO_MISSING and }jq"
  fi
  if [ -n "$FORGEJO_MISSING" ]; then
    echo "error: merging a Forgejo pull request requires $FORGEJO_MISSING on PATH" >&2
    exit 1
  fi
  FORGEJO_LOGIN=$(fm_pr_forgejo_login "$PR_HOST") || {
    echo "error: merging a Forgejo pull request at $PR_HOST requires exactly one 'tea login' registered for that host (see 'tea login list')" >&2
    exit 1
  }
fi

# The recorded head is read before bin/fm-pr-check.sh rewrites the metadata,
# because that script re-records pr= and drops a pr_head= it cannot resolve.
RECORDED_HEAD=
if [ "$PROVIDER" = gitlab ] || [ "$PROVIDER" = forgejo ]; then
  RECORDED_HEAD=$(grep '^pr_head=' "$META" | tail -1 | cut -d= -f2- || true)
fi

# Pre-merge conditions for a GitLab merge request, read from one live view of
# the merge request. Sets FM_PR_MERGE_HEAD to the verified head on success and
# returns non-zero after reporting every condition that failed.
FM_PR_MERGE_HEAD=
FM_PR_GITLAB_ASYNC_CONFIGURED=false
FM_PR_EXPECTED_HEAD_REFUSAL=

note_expected_head() {
  if [ -n "$EXPECTED_HEAD" ] && [ "$1" != "$EXPECTED_HEAD" ]; then
    FM_PR_EXPECTED_HEAD_REFUSAL="  - the live head is \"$1\", not the expected head $EXPECTED_HEAD"
  else
    FM_PR_EXPECTED_HEAD_REFUSAL=
  fi
}

gitlab_verify_mergeable() {
  local json fields line pipeline_waived
  local total=0 named=0 refusals=''
  local state='' detail='' conflicts='' discussions=''
  local live_head='' pipeline_sha='' pipeline_status='' pipeline_absent='' async_configured=''

  # GITLAB_HOST is set to the same host the project URL already carries, so the
  # instance is taken from the parsed URL by both signals and never from the
  # operator's configured default.
  if ! json=$(GITLAB_HOST="$FM_PR_HOST" glab mr view "$PR_NUMBER" -R "$PROJECT_URL" -F json 2>/dev/null) \
    || [ -z "$json" ]; then
    echo "error: could not read the GitLab merge request state before merging" >&2
    return 1
  fi
  # One named field per line. The names keep a trailing empty value readable
  # after command substitution strips blank lines, and an absent or null field
  # becomes an empty string or the literal "null", neither of which satisfies any
  # check below, so an unreadable field refuses the merge instead of passing it.
  if ! fields=$(printf '%s' "$json" | jq -r '
      if type == "object" then
        "state=" + ((.state // "") | tostring),
        "detail=" + ((.detailed_merge_status // "") | tostring),
        "conflicts=" + (.has_conflicts | tostring),
        "discussions=" + (.blocking_discussions_resolved | tostring),
        "head=" + ((.sha // "") | tostring),
        "pipeline_sha=" + ((.head_pipeline.sha // "") | tostring),
        "pipeline_status=" + ((.head_pipeline.status // "") | tostring),
        "pipeline_absent=" + (if has("head_pipeline") and .head_pipeline == null then "true" else "false" end),
        "async_configured=" + (if .merge_when_pipeline_succeeds == true or (.merge_after != null) then "true" else "false" end)
      else
        error("merge request payload is not an object")
      end' 2>/dev/null); then
    echo "error: could not read the GitLab merge request state before merging" >&2
    return 1
  fi
  while IFS= read -r line; do
    total=$((total + 1))
    case "$line" in
      state=*) state=${line#state=} ;;
      detail=*) detail=${line#detail=} ;;
      conflicts=*) conflicts=${line#conflicts=} ;;
      discussions=*) discussions=${line#discussions=} ;;
      head=*) live_head=${line#head=} ;;
      pipeline_sha=*) pipeline_sha=${line#pipeline_sha=} ;;
      pipeline_status=*) pipeline_status=${line#pipeline_status=} ;;
      pipeline_absent=*) pipeline_absent=${line#pipeline_absent=} ;;
      async_configured=*) async_configured=${line#async_configured=} ;;
      *) continue ;;
    esac
    named=$((named + 1))
  done <<FIELDS
$fields
FIELDS
  # Every field named exactly once and no unnamed line: a value carrying a
  # newline would split into a line no name matches, so it is refused here
  # rather than silently truncated into a value a check could accept.
  if [ "$named" -ne 9 ] || [ "$total" -ne 9 ]; then
    echo "error: could not read the GitLab merge request state before merging" >&2
    return 1
  fi

  if ! fm_pr_head_valid "$live_head"; then
    echo "error: could not read the GitLab merge request head commit before merging" >&2
    return 1
  fi
  # A rebase moves the head and leaves the recorded value behind, so the
  # disagreement is reported and the live head is what gets verified and merged.
  if [ -n "$RECORDED_HEAD" ] && [ "$RECORDED_HEAD" != "$live_head" ]; then
    printf 'notice: recorded head %s disagrees with the live head %s; verifying the live head\n' \
      "$RECORDED_HEAD" "$live_head" >&2
  fi

  [ "$state" = opened ] \
    || refusals="$refusals  - state is \"${state:-unreadable}\", not open
"
  [ "$detail" = mergeable ] \
    || refusals="$refusals  - detailed_merge_status is \"${detail:-unreadable}\", not mergeable
"
  [ "$conflicts" = false ] \
    || refusals="$refusals  - has_conflicts is \"${conflicts:-unreadable}\", not false
"
  [ "$discussions" = true ] \
    || refusals="$refusals  - blocking_discussions_resolved is \"${discussions:-unreadable}\", not true
"
  # The waiver covers only a head_pipeline GitLab reports as null; a failed,
  # running, canceled, or stale pipeline is a verdict, not an absence of one.
  pipeline_waived=false
  if [ "$ALLOW_NO_PIPELINE" = true ] && [ "$pipeline_absent" = true ]; then
    pipeline_waived=true
  else
    [ "$pipeline_status" = success ] \
      || refusals="$refusals  - the head pipeline status is \"${pipeline_status:-none}\", not success
"
    [ "$pipeline_sha" = "$live_head" ] \
      || refusals="$refusals  - the head pipeline ran at \"${pipeline_sha:-none}\", not at the current head $live_head
"
  fi

  note_expected_head "$live_head"
  if [ -n "$FM_PR_EXPECTED_HEAD_REFUSAL" ]; then
    refusals="$refusals$FM_PR_EXPECTED_HEAD_REFUSAL
"
  fi

  if [ -n "$refusals" ]; then
    printf 'error: refusing to merge %s\n' "$URL" >&2
    printf '%s' "$refusals" >&2
    return 1
  fi

  if [ "$pipeline_waived" = true ]; then
    printf 'verified: %s is open and mergeable at head %s, with no head pipeline, waived by --allow-no-pipeline\n' \
      "$URL" "$live_head" >&2
  else
    printf 'verified: %s is open and mergeable, with a successful pipeline at head %s\n' \
      "$URL" "$live_head" >&2
  fi
  FM_PR_MERGE_HEAD=$live_head
  FM_PR_GITLAB_ASYNC_CONFIGURED=$async_configured
}

# Pre-merge conditions for a Forgejo pull request, read from one live view of
# it. tea's single-PR view ignores field selection entirely (verified against
# a real instance), so the raw API is read directly through "tea api" instead
# of any tea subcommand, exactly like glab's JSON view above but through
# Forgejo/Gitea's REST API. Sets FM_PR_MERGE_HEAD to the verified head on
# success and returns non-zero after reporting every condition that failed.
#
# Forgejo has no merge-queue or scheduled-merge concept to detect, so unlike
# GitHub and GitLab this never sets an async/queued signal: every accepted
# Forgejo merge here is immediate. Shares FM_PR_MERGE_HEAD, declared above.
forgejo_verify_mergeable() {
  local pr_json status_json fields line
  local total=0 named=0 refusals=''
  local state='' mergeable='' draft='' live_head='' ci_state='' page_state='' page_count='' page=1

  if ! pr_json=$(tea api --login "$FORGEJO_LOGIN" --repo "$PR_OWNER/$PR_REPO" \
      "/repos/{owner}/{repo}/pulls/$PR_NUMBER" 2>/dev/null) || [ -z "$pr_json" ]; then
    echo "error: could not read the Forgejo pull request state before merging" >&2
    return 1
  fi
  if ! fields=$(printf '%s' "$pr_json" | jq -r '
      if type == "object" then
        "state=" + ((.state // "") | tostring),
        "mergeable=" + (.mergeable | tostring),
        "draft=" + (.draft | tostring),
        "head=" + ((.head.sha // "") | tostring)
      else
        error("pull request payload is not an object")
      end' 2>/dev/null); then
    echo "error: could not read the Forgejo pull request state before merging" >&2
    return 1
  fi
  while IFS= read -r line; do
    total=$((total + 1))
    case "$line" in
      state=*) state=${line#state=} ;;
      mergeable=*) mergeable=${line#mergeable=} ;;
      draft=*) draft=${line#draft=} ;;
      head=*) live_head=${line#head=} ;;
      *) continue ;;
    esac
    named=$((named + 1))
  done <<FIELDS
$fields
FIELDS
  if [ "$named" -ne 4 ] || [ "$total" -ne 4 ]; then
    echo "error: could not read the Forgejo pull request state before merging" >&2
    return 1
  fi

  if ! fm_pr_head_valid "$live_head"; then
    echo "error: could not read the Forgejo pull request head commit before merging" >&2
    return 1
  fi
  if [ -n "$RECORDED_HEAD" ] && [ "$RECORDED_HEAD" != "$live_head" ]; then
    printf 'notice: recorded head %s disagrees with the live head %s; verifying the live head\n' \
      "$RECORDED_HEAD" "$live_head" >&2
  fi

  # An absent combined status (no statuses on any page, as a repo with no
  # configured Actions reports) is a real "none" here rather than nothing to
  # check, the same reading GitLab's null head_pipeline gets above. The
  # endpoint computes its combined state from one page of the latest status
  # per context, so every page is read until an empty one and the head is
  # green only when each non-empty page is; the first page that is not
  # success, or that cannot be read, decides the refusal.
  ci_state=none
  while :; do
    if ! status_json=$(tea api --login "$FORGEJO_LOGIN" --repo "$PR_OWNER/$PR_REPO" \
        "/repos/{owner}/{repo}/commits/$live_head/status?limit=50&page=$page" 2>/dev/null) \
      || ! fields=$(printf '%s' "$status_json" | jq -r '
          if type == "object" and ((.statuses // []) | type) == "array" then
            "count=" + ((.statuses // []) | length | tostring),
            "state=" + ((.state // "") | tostring)
          else
            error("status payload is not a combined status")
          end' 2>/dev/null); then
      ci_state=unreadable
      break
    fi
    page_count='' page_state=''
    while IFS= read -r line; do
      case "$line" in
        count=*) page_count=${line#count=} ;;
        state=*) page_state=${line#state=} ;;
      esac
    done <<FIELDS
$fields
FIELDS
    [ "$page_count" != 0 ] || break
    if [ "$page_state" != success ]; then
      ci_state=${page_state:-unreadable}
      break
    fi
    ci_state=success
    page=$((page + 1))
    # A server that ignores the page parameter would repeat a non-empty page
    # forever, so an implausible page count is unreadable rather than green.
    if [ "$page" -gt 100 ]; then
      ci_state=unreadable
      break
    fi
  done

  [ "$state" = open ] \
    || refusals="$refusals  - state is \"${state:-unreadable}\", not open
"
  [ "$mergeable" = true ] \
    || refusals="$refusals  - mergeable is \"${mergeable:-unreadable}\", not true
"
  # Only a positive draft reading refuses: an instance too old to report the
  # field still refuses a work-in-progress merge server side.
  [ "$draft" != true ] \
    || refusals="$refusals  - the pull request is a draft
"
  [ "$ci_state" = success ] \
    || refusals="$refusals  - the combined commit status is \"$ci_state\", not success
"

  note_expected_head "$live_head"
  if [ -n "$FM_PR_EXPECTED_HEAD_REFUSAL" ]; then
    refusals="$refusals$FM_PR_EXPECTED_HEAD_REFUSAL
"
  fi

  if [ -n "$refusals" ]; then
    printf 'error: refusing to merge %s\n' "$URL" >&2
    printf '%s' "$refusals" >&2
    return 1
  fi
  printf 'verified: %s is open and mergeable, with a successful combined status at head %s\n' \
    "$URL" "$live_head" >&2
  FM_PR_MERGE_HEAD=$live_head
}

# The caller's own extra arguments may only name a merge method, in the same
# forms caller_merge_method reads. There is no translation from a gh/glab-style
# flag such as --auto, --admin, or --delete-branch into a Forgejo API field
# yet (reject_protected_forge_args above already forbids those exact spellings
# outright), so anything else is refused rather than silently dropped.
forgejo_reject_unsupported_args() {
  local arg pending=false
  for arg in "$@"; do
    if [ "$pending" = true ]; then
      pending=false
      continue
    fi
    case "$arg" in
      --squash|--merge|--rebase) ;;
      --method) pending=true ;;
      --method=*) ;;
      *)
        echo "error: extra merge arguments are not yet supported for Forgejo merges" >&2
        return 1
        ;;
    esac
  done
}

# The merge style a Forgejo merge uses when the caller names none: the
# repository's own default_merge_style, read live through the same tea login,
# so a repository that allows only squash or rebase merges is not sent a merge
# commit it refuses. An unreadable or unrecognized value is refused rather than
# replaced by a style chosen here.
forgejo_default_merge_style() {
  local repo_json style
  repo_json=$(tea api --login "$FORGEJO_LOGIN" --repo "$PR_OWNER/$PR_REPO" \
    "/repos/{owner}/{repo}" 2>/dev/null) || repo_json=
  style=$(printf '%s' "$repo_json" | jq -r '
    if type == "object" and (.default_merge_style | type) == "string"
    then .default_merge_style else "" end' 2>/dev/null) || style=
  case "$style" in
    merge|rebase|rebase-merge|squash|fast-forward-only) printf '%s' "$style" ;;
    *)
      echo "error: refusing to merge $URL: the repository's default merge style could not be read; name one with --merge, --rebase, --squash, or --method <style>" >&2
      return 1
      ;;
  esac
}

# What a workflow file's raw text says about the pull_request trigger, and
# that event exactly: pull_request_target does not count, because step two can
# never count a run for it (see the header). Prints one "declares" line when
# the trigger is present at all, plus one "branches <value>" or "paths <value>"
# line per include-filter value nested under it. Both answers come out of this
# one scan so that which block is the trigger, and at what depth, has exactly
# one definition: a second scanner free to disagree with this one could read
# filters out of a block this never accepted as a trigger, which is the
# wrongly-exempting direction.
#
# Comments are stripped first, and only the trigger block is scanned: from a
# line whose key is on:, or one of the "on": / 'on': spellings that work
# around YAML 1.1 parsing bare on as true, to the next unindented line that is
# not itself a sequence entry, since a block sequence is legally written at
# its own parent key's indentation. Within that block the event counts only
# where it is shaped like a trigger AND sits at the block's own immediate
# child indentation (taken from its first non-blank child line) - the inline
# "on: [push, pull_request]" list, a nested "pull_request:" key, or a
# "- pull_request" sequence entry. An event name is a direct child of on: and
# nothing else, so requiring that depth is what separates a real trigger from
# a same-named key nested deeper, such as a workflow_dispatch input called
# pull_request, which declares no PR CI at all. A commented-out trigger, a
# comment elsewhere in the file, a path filter naming a pull_request.yml file,
# and a job step that merely mentions the word are likewise never mistaken for
# a trigger declaration.
#
# Filter values are read only under a "pull_request:" key that opens a block
# of its own, from an inline list that opens and closes on one line
# ("branches: [main, release/*]") or a block list ("paths:\n  - src/**") in
# either of YAML's two spellings - sequence items indented under their key,
# or sitting at the key's own indentation - with each item's surrounding
# whitespace and quotes stripped. Only the sequence's own opening and closing
# brackets are removed, never a bracket inside an item: GitHub's filter
# patterns spell a character class that way ("*.[ch]"), and that class has to
# survive intact to reach github_glob_pattern_simple, which refuses it as
# unevaluable so the pull request counts as covered. A "types:" key, a
# branches-ignore/paths-ignore exclusion, or any other sibling under the
# trigger is not a filter this reads and cannot pollute one: a line back at
# the trigger's own child indentation that is not one of the two keys clears
# the key whose values were being collected, and only a sequence item or a
# more indented line continues it. A flow sequence is read as closed only when
# its value ENDS in "]", never on a "]" that merely appears somewhere in it,
# which a character class supplies; one spread over more than one line is
# therefore read as no filter at all rather than as the items on its first
# line, since a partially read include filter is the one shape that could
# wrongly confirm a skip. No filter line at all means the trigger narrows nothing this
# judges (an inline "on: [push, pull_request]" list, a bare "pull_request:",
# a "- pull_request" sequence entry, a flow-mapping value, or a trigger
# narrowed only by exclusions): those are read as covering every base branch
# and every changed file, which is exactly what
# github_workflow_applies_to_pr's "no filter present" default does. This is a
# text heuristic over one block's indentation, not a YAML parser.
github_workflow_pull_request_trigger() {
  printf '%s\n' "$1" | awk '
    function indent_of(s) { match(s, /^[[:space:]]*/); return RLENGTH }
    function emit_inline(key, s,    n, i, parts, v) {
      sub(/^[^:]*:[[:space:]]*/, "", s)
      sub(/^[[:space:]]*\[/, "", s)
      sub(/\][[:space:]]*$/, "", s)
      n = split(s, parts, ",")
      for (i = 1; i <= n; i++) {
        v = parts[i]
        gsub(/^[[:space:]\x27"]+|[[:space:]\x27"]+$/, "", v)
        if (v != "") print key, v
      }
    }
    { line = $0; sub(/[[:space:]]*#.*$/, "", line) }
    line ~ "^(on|\"on\"|\047on\047)[[:space:]]*:" {
      in_on = 1; on_child = -1; in_pr = 0; cur_key = ""
      rest = line
      sub(/^[^:]*:/, "", rest)
      if (rest ~ /(^|[^A-Za-z0-9_])pull_request([^A-Za-z0-9_]|$)/) declares = 1
      next
    }
    !in_on { next }
    line ~ /^[[:space:]]*$/ { next }
    line ~ /^[^[:space:]]/ && line !~ /^-([[:space:]]|$)/ { in_on = 0; in_pr = 0; next }
    {
      here = indent_of(line)
      if (on_child < 0) on_child = here
      if (in_pr && here <= on_child) { in_pr = 0; cur_key = "" }
      if (here == on_child && line ~ /^[[:space:]]*(-[[:space:]]*)?pull_request[[:space:]]*(:|$)/) {
        declares = 1
        in_pr = 0
        cur_key = ""
        if (line ~ /^[[:space:]]*pull_request[[:space:]]*:[[:space:]]*$/) {
          in_pr = 1
          pr_child = -1
        }
        next
      }
      if (in_pr) {
        if (pr_child < 0) pr_child = here
        if (here > pr_child || (here == pr_child && line ~ /^[[:space:]]*-/)) {
          if (cur_key != "") {
            v = line
            sub(/^[[:space:]]*-[[:space:]]*/, "", v)
            gsub(/^[[:space:]\x27"]+|[[:space:]\x27"]+$/, "", v)
            if (v != "") print cur_key, v
          }
        } else if (here == pr_child) {
          cur_key = ""
          if (line ~ /^[[:space:]]*branches[[:space:]]*:/) cur_key = "branches"
          else if (line ~ /^[[:space:]]*paths[[:space:]]*:/) cur_key = "paths"
          if (cur_key != "") {
            rest = line
            sub(/^[^:]*:[[:space:]]*/, "", rest)
            if (rest ~ /^\[/) {
              if (rest ~ /\][[:space:]]*$/) emit_inline(cur_key, line)
              cur_key = ""
            }
          }
        }
      }
    }
    END { if (declares) print "declares" }
  '
}

# Whether a branches/paths glob pattern is simple enough for this heuristic to
# judge with confidence: only literal characters, "/", "-", "_", ".", and the
# wildcard "*". A "?" quantifier, a "!" negation, a character class, an
# extglob form, or anything else this never learned is left for the caller to
# treat as covering the candidate rather than guessed at. "?" is excluded
# because GitHub reads it as zero or one of the PRECEDING character while the
# shell's globbing below reads it as exactly one arbitrary character: two
# different languages, and the shell's answer can be the narrower one, which
# would wrongly exempt a pull request GitHub's own filter covers.
github_glob_pattern_simple() {
  case "$1" in
    '') return 1 ;;
    *[!A-Za-z0-9_./*-]*) return 1 ;;
  esac
}

# Whether any pattern in the given list covers the candidate, using the
# shell's own case-statement globbing - which, unlike GitHub's, also lets "*"
# cross "/". That asymmetry is deliberate and only ever makes this MORE
# willing to call a branch or path covered by an include filter
# (branches/paths) than GitHub itself would, never less: a false match here
# only keeps a pull request under the unconditional per-head run count it
# would already be under without this heuristic, while a false non-match
# would wrongly exempt it. A pattern too complex to evaluate covers the
# candidate for that same reason, so there is one answer to give and it is
# given as an exit status: 0 when the candidate is covered, 1 only when every
# pattern was simple and none of them matched. Args: candidate pattern...
github_glob_may_match() {
  local candidate=$1 p
  shift
  for p in "$@"; do
    github_glob_pattern_simple "$p" || return 0
    # shellcheck disable=SC2254 # $p is meant to expand as a glob pattern here.
    case "$candidate" in
      $p) return 0 ;;
    esac
  done
  return 1
}

# The same verdict as github_glob_may_match, but against a newline-separated
# list of candidates (a pull request's changed files) rather than one string:
# covered as soon as any one candidate is covered, uncovered only once every
# candidate has been judged and none was. A candidate list read as empty is
# judged the same way with zero candidates, and only ever reaches this
# function once its reader has confirmed the read itself succeeded. Args:
# newline-separated candidates, pattern...
github_glob_may_match_any_of() {
  local candidates=$1 f
  shift
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    github_glob_may_match "$f" "$@" && return 0
  done <<CANDIDATES
$candidates
CANDIDATES
  return 1
}

# This pull request's changed file paths, read once per merge attempt and
# cached, since more than one workflow's paths filter may need them. Sets
# FM_PR_FILES to a newline-separated list of paths and FM_PR_FILES_STATUS to
# "ok" or "unreadable". Never called unless a paths filter has to be judged or
# an exemption is about to be granted, so an ordinary merge of a pull request
# its repository's CI plainly covers never pays for this call.
#
# The list endpoint answers at most FM_PR_FILES_CAP files and then simply
# stops paginating, with no error and no truncation marker, so a list that
# reaches the cap is reported "unreadable" rather than as a complete one: a
# truncated list would let a paths filter be judged NOT to match on files
# that were never read, which is the one direction - a wrongly exempted pull
# request - this gate must never take.
FM_PR_FILES_CAP=3000
FM_PR_FILES_FETCHED=false
FM_PR_FILES_STATUS=unreadable
FM_PR_FILES=''
github_pr_changed_files() {
  local count
  $FM_PR_FILES_FETCHED && return 0
  FM_PR_FILES_FETCHED=true
  FM_PR_FILES_STATUS=unreadable
  if FM_PR_FILES=$(gh api --paginate "repos/$PR_OWNER/$PR_REPO/pulls/$PR_NUMBER/files?per_page=100" \
    --jq '.[].filename' 2>/dev/null); then
    count=$(printf '%s\n' "$FM_PR_FILES" | awk 'NF { n++ } END { print n + 0 }')
    if [ "$count" -lt "$FM_PR_FILES_CAP" ]; then
      FM_PR_FILES_STATUS=ok
    fi
  fi
  [ "$FM_PR_FILES_STATUS" = ok ] || FM_PR_FILES=''
}

# Whether the pull_request trigger a workflow file declares, if it declares one
# at all, applies to this pull request, given its base branch and changed
# files. Only an include filter - branches or paths - can ever answer "no" (see
# github_glob_may_match for why over-matching one is the safe direction).
# Everything this cannot judge confidently counts the pull request as covered:
# a branches-ignore or paths-ignore exclusion, a glob too complex to evaluate,
# an unreadable changed-file list. Confidently confirming an EXCLUSION needs
# the opposite bias from confirming an inclusion, and getting that wrong is the
# unsafe direction this whole change exists to avoid. Sets
# FM_PR_WORKFLOW_APPLIES to:
#   yes  - this file declares the trigger and nothing confirms that the
#          trigger skips this pull request.
#   no   - it declares the trigger, and a branches or paths filter carried by
#          the text GitHub itself resolves the run from is confirmed NOT to
#          cover this pull request.
#   none - this file declares no pull_request trigger at all.
# On a "no" verdict FM_PR_WORKFLOW_SKIP_FILTER names which of the two filters
# confirmed the skip, so the caller can say on stderr why the gate stood down.
# Args: workflow-content base-branch
FM_PR_WORKFLOW_APPLIES=none
FM_PR_WORKFLOW_SKIP_FILTER=''
github_workflow_applies_to_pr() {
  local content=$1 base=$2
  local key value declared=false skipped=''
  local -a branches=() paths_incl=()
  while IFS=' ' read -r key value; do
    [ -n "$key" ] || continue
    case "$key" in
      declares) declared=true ;;
      branches) branches+=("$value") ;;
      paths) paths_incl+=("$value") ;;
    esac
  done <<TRIGGER
$(github_workflow_pull_request_trigger "$content")
TRIGGER

  FM_PR_WORKFLOW_APPLIES=none
  FM_PR_WORKFLOW_SKIP_FILTER=''
  $declared || return 0
  FM_PR_WORKFLOW_APPLIES=yes
  if [ "${#branches[@]}" -gt 0 ] \
    && ! github_glob_may_match "$base" "${branches[@]}"; then
    skipped=branches
  elif [ "${#paths_incl[@]}" -gt 0 ]; then
    github_pr_changed_files
    if [ "$FM_PR_FILES_STATUS" = ok ] \
      && ! github_glob_may_match_any_of "$FM_PR_FILES" "${paths_incl[@]}"; then
      skipped=paths
    fi
  fi
  if [ -n "$skipped" ]; then
    FM_PR_WORKFLOW_APPLIES=no
    FM_PR_WORKFLOW_SKIP_FILTER=$skipped
  fi
}

# Whether this pull request has any pull_request-triggered workflow that
# actually applies to it, read once per merge attempt (not cached across
# attempts or repos; each invocation of this script judges exactly one
# merge). Every workflow file is read at this pull request's own MERGE ref -
# the head merged into the base, which is the tree GitHub itself resolves a
# pull_request run from - so the filter text judged here is the filter text
# GitHub evaluates, including a pull request's own edits to .github/workflows/.
# There is deliberately no second ref to fall back to: a committed copy on any
# other ref is not the text GitHub ran, and judging one would reintroduce the
# guesswork the merge ref removes. github_workflow_applies_to_pr judges each
# file's trigger and its filters, if any, against this pull request's own base
# branch and changed files. Sets FM_PR_GITHUB_PR_CI to:
#   yes        - a workflow file was found declaring the trigger, and nothing
#                confirmed that trigger's filters skip this pull request
#                (never resolved toward "no" on a filter this cannot judge -
#                see github_workflow_applies_to_pr). Settled by the first such
#                workflow, so a later file that cannot be read can never take
#                an already-established coverage back.
#   no         - proven absence: no .github/workflows directory (a 404 on the
#                listing), an empty listing, every file read declared no such
#                trigger, or every declared trigger's filters are confirmed
#                NOT to cover this pull request. Either way this pull request
#                genuinely has no PR CI coming; absence of checks on it is
#                expected and the dropped-event check below never runs for it.
#   unreadable - the merge ref was never established, or the listing, or a
#                file's content read before any applicable trigger was found,
#                could not be read. This never arms the dropped-event refusal
#                below: only an applicable trigger does, so a transient
#                failure to resolve the merge ref or to list or read workflow
#                files here can never turn into a new merge refusal that
#                today's repos, including ones this call can't reach for
#                whatever reason, don't already have to clear. It is reported
#                distinctly from "no" so a persistent read failure is visible
#                rather than silently read as "no CI".
# When the verdict is "no" because a filter confirmed a skip,
# FM_PR_GITHUB_PR_CI_SKIP names the workflow files and filters that confirmed
# it; a repository that simply declares no pull_request trigger leaves it
# empty, since that absence needs no explaining.
# Args: merge-ref base-branch
FM_PR_GITHUB_PR_CI=unreadable
FM_PR_GITHUB_PR_CI_SKIP=''
github_repo_has_pr_ci_workflow() {
  local merge_ref=$1 base=$2
  local listing name err_file err_text encoded content ref
  FM_PR_GITHUB_PR_CI=unreadable
  FM_PR_GITHUB_PR_CI_SKIP=''
  fm_pr_head_valid "$merge_ref" || return 0
  ref=$(github_urlencode_path_segment "$merge_ref")
  err_file=$(mktemp "${TMPDIR:-/tmp}/fm-pr-merge-workflows.XXXXXX") || return 0
  if ! listing=$(gh api "repos/$PR_OWNER/$PR_REPO/contents/.github/workflows?ref=$ref" \
    --jq '.[] | select(.type == "file") | .name' 2>"$err_file"); then
    err_text=$(cat "$err_file" 2>/dev/null)
    rm -f "$err_file"
    case "$err_text" in
      *"HTTP 404"*) FM_PR_GITHUB_PR_CI=no ;;
    esac
    return 0
  fi
  rm -f "$err_file"
  if [ -z "$listing" ]; then
    FM_PR_GITHUB_PR_CI=no
    return 0
  fi
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    case "$name" in
      *.yml|*.yaml) ;;
      *) continue ;;
    esac
    if ! encoded=$(gh api "repos/$PR_OWNER/$PR_REPO/contents/.github/workflows/$(github_urlencode_path_segment "$name")?ref=$ref" \
      --jq '.content // ""' 2>/dev/null); then
      return 0
    fi
    content=$(printf '%s' "$encoded" | base64 --decode 2>/dev/null) \
      || content=$(printf '%s' "$encoded" | base64 -D 2>/dev/null) \
      || return 0
    github_workflow_applies_to_pr "$content" "$base"
    if [ "$FM_PR_WORKFLOW_APPLIES" = yes ]; then
      FM_PR_GITHUB_PR_CI=yes
      FM_PR_GITHUB_PR_CI_SKIP=''
      return 0
    fi
    if [ "$FM_PR_WORKFLOW_APPLIES" = no ]; then
      FM_PR_GITHUB_PR_CI_SKIP="${FM_PR_GITHUB_PR_CI_SKIP:+$FM_PR_GITHUB_PR_CI_SKIP, }$name ($FM_PR_WORKFLOW_SKIP_FILTER filter)"
    fi
  done <<WORKFLOWS
$listing
WORKFLOWS
  FM_PR_GITHUB_PR_CI=no
}

# Whether the given head SHA of a PR-CI-configured repository shows a
# suspected dropped pull_request delivery: the trap this exists to catch is
# GitHub's PR "Checks" summary collapsing "no checks configured" and "the
# checks just haven't arrived" into the same string. Filters on
# event == "pull_request" specifically (via the API's own ?event= parameter),
# never on "any run object at this SHA", because a manual workflow_dispatch
# diagnostic run leaves a run at the SHA without ever being a pull_request
# delivery: a real incident's dropped SHA showed exactly this, a check-runs
# total_count of 1 from firstmate's own manual dispatch run, which was not
# pull_request-triggered and never attached to the PR. Sets
# FM_PR_GITHUB_DROPPED_CI to:
#   present    - at least one pull_request-event run exists at this head; the
#                ordinary check-rollup logic above already judges it.
#   grace      - zero such runs, and the delivery is provably younger than
#                FM_PR_MERGE_CI_GRACE_SECS; not arrived yet, not actionable.
#                Refused all the same, because merging a head whose checks are
#                still in flight is the same unverified merge as merging a
#                dropped one; the refusal says to re-check rather than to act.
#   dropped    - zero such runs, and the delivery is older than the grace
#                window or its age could not be established. Never green.
#   expired    - zero such runs, and the delivery is provably older than
#                FM_PR_MERGE_CI_RETENTION_SECS, past which GitHub has purged
#                the run history this count reads. The absence is therefore
#                expired evidence, not a confirmed one: the runs may well have
#                existed and reported green. Treated like "present" by the
#                caller, with a stderr note, because no retry can ever bring
#                purged runs back and a refusal nothing can clear is the
#                deadlock this exemption exists to remove.
#   unreadable - the run count itself could not be read, so no absence was ever
#                confirmed. Treated like "present" by the caller (no new
#                refusal) for the same reason github_repo_has_pr_ci_workflow's
#                "unreadable" never arms this check: an inconclusive read must
#                never turn into a merge refusal nothing but a genuinely
#                dropped event should cause. The caller prints a stderr note so
#                the disarmed gate is visible.
#
# Retention runs from when a RUN was created, not from when a commit was
# written, and the two diverge whenever an old branch is opened as a fresh
# pull request: the commit is months old while the delivery that should have
# produced a run is minutes old and fully retained. So every age here is the
# age of the LATER of the head commit's own date and the pull request's
# createdAt - the moment from which a pull_request delivery could first have
# been expected. Both must be past the retention window before an absence is
# read as purged evidence, and a freshly opened pull request on an old head
# reaches the grace window rather than jumping past it to the exemption.
# createdAt is used rather than the pull request's updatedAt, which any
# comment, label or approval bumps and which would therefore reset the clock
# on the ordinary approve-then-merge path.
#
# Once the run count confirms zero, only a delivery provably older than the
# retention window escapes a refusal. Every other path refuses, and the dates
# can only choose which wording: a failed date read, an unparseable date, or
# an unreadable clock all land on "dropped", whose wording already covers an
# age it could not establish, never on the retention exemption an unread date
# has not earned.
# Args: head-sha pr-created-at
FM_PR_GITHUB_DROPPED_CI=unreadable
github_check_dropped_ci_event() {
  local sha=$1 created=$2
  local total committer_date commit_epoch created_epoch since_epoch now_epoch age
  FM_PR_GITHUB_DROPPED_CI=unreadable
  if ! total=$(gh api "repos/$PR_OWNER/$PR_REPO/actions/runs?head_sha=$sha&event=pull_request" \
    --jq '.total_count' 2>/dev/null); then
    return 0
  fi
  case "$total" in
    ''|*[!0-9]*) return 0 ;;
  esac
  if [ "$total" -gt 0 ]; then
    FM_PR_GITHUB_DROPPED_CI=present
    return 0
  fi
  FM_PR_GITHUB_DROPPED_CI=dropped
  committer_date=$(gh api "repos/$PR_OWNER/$PR_REPO/commits/$sha" \
    --jq '.commit.committer.date' 2>/dev/null) || return 0
  commit_epoch=$(fm_utc_iso_to_epoch "$committer_date") || return 0
  created_epoch=$(fm_utc_iso_to_epoch "$created") || return 0
  since_epoch=$commit_epoch
  [ "$created_epoch" -le "$since_epoch" ] || since_epoch=$created_epoch
  now_epoch=$(date -u +%s 2>/dev/null) || return 0
  case "$now_epoch" in
    ''|*[!0-9]*) return 0 ;;
  esac
  age=$((now_epoch - since_epoch))
  if [ "$age" -lt "$FM_PR_MERGE_CI_GRACE_SECS" ]; then
    FM_PR_GITHUB_DROPPED_CI=grace
  elif [ "$age" -gt "$FM_PR_MERGE_CI_RETENTION_SECS" ]; then
    FM_PR_GITHUB_DROPPED_CI=expired
  fi
}


# Pre-merge conditions from a live PR view, base requirements, and head producers.
# Sets FM_PR_MERGE_HEAD to the verified head on success. Returns 3, rather than
# the usual 1, when mergeable=UNKNOWN is the only failing condition, so the
# caller can retry a still-computing mergeability read instead of refusing.
github_verify_mergeable() {
  local json fields line red failed name covered missing unreported producers pending
  local total=0 named=0 refusals='' mergeable_refusal='' waived_notice='' waived_red=''
  local state='' draft='' mergeable='' merge_state='' live_head='' base=''
  local created='' merge_ref=''
  FM_PR_NO_CI_EVIDENCE_WAIVED=false
  FM_PR_GITHUB_BEHIND=false
  FM_PR_GITHUB_CHECKS_PENDING=false
  FM_PR_GITHUB_CHECKS_FAILED=false
  FM_PR_GITHUB_OTHER_REFUSAL=false
  FM_PR_GITHUB_UNREPORTED=false
  FM_PR_GITHUB_LIVE_HEAD=

  if ! json=$(gh pr view "$URL" --json state,isDraft,mergeable,mergeStateStatus,headRefOid,baseRefName,createdAt,potentialMergeCommit,statusCheckRollup 2>/dev/null) \
    || [ -z "$json" ]; then
    echo "error: could not read the GitHub pull request state before merging" >&2
    return 1
  fi
  if ! fields=$(printf '%s' "$json" | jq -r '
      if type == "object" then
        "state=" + ((.state // "") | tostring),
        "mergeable=" + ((.mergeable // "") | tostring),
        "merge_state=" + ((.mergeStateStatus // "") | tostring),
        "head=" + ((.headRefOid // "") | tostring),
        "base=" + ((.baseRefName // "") | tostring),
        "created=" + ((.createdAt // "") | tostring),
        "merge_ref=" + ((.potentialMergeCommit.oid // "") | tostring)
      else
        error("pull request payload is not an object")
      end' 2>/dev/null); then
    echo "error: could not read the GitHub pull request state before merging" >&2
    return 1
  fi
  while IFS= read -r line; do
    total=$((total + 1))
    case "$line" in
      state=*) state=${line#state=} ;;
      mergeable=*) mergeable=${line#mergeable=} ;;
      merge_state=*) merge_state=${line#merge_state=} ;;
      head=*) live_head=${line#head=} ;;
      base=*) base=${line#base=} ;;
      created=*) created=${line#created=} ;;
      merge_ref=*) merge_ref=${line#merge_ref=} ;;
      *) continue ;;
    esac
    named=$((named + 1))
  done <<FIELDS
$fields
FIELDS
  if [ "$named" -ne 7 ] || [ "$total" -ne 7 ] || [ -z "$base" ]; then
    echo "error: could not read the GitHub pull request state before merging" >&2
    return 1
  fi

  draft=$(fm_pr_json_draft_state "$json")
  if ! fm_pr_head_valid "$live_head"; then
    echo "error: could not read the GitHub pull request head commit before merging" >&2
    return 1
  fi
  FM_PR_GITHUB_LIVE_HEAD=$live_head
  [ "$merge_state" != BEHIND ] || FM_PR_GITHUB_BEHIND=true
  if ! red=$(github_checks_not_green "$json"); then
    echo "error: could not read the GitHub pull request state before merging" >&2
    return 1
  fi
  # Reuse current-run supersession when separating settled failures from waits.
  if ! failed=$(github_checks_not_green "$json" true); then
    echo "error: could not read the GitHub pull request checks before merging" >&2
    return 1
  fi
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    [ "${#ALLOW_RED[@]}" -eq 0 ] || [ "${ALLOW_RED[0]}" != "$name" ] || continue
    FM_PR_GITHUB_CHECKS_FAILED=true
  done <<EOF
$failed
EOF
  pending=$(printf '%s' "$json" | jq -r '.statusCheckRollup[] |
    if .__typename == "CheckRun" and .status != "COMPLETED" then .name // "(unnamed check)"
    elif .__typename == "StatusContext" and (.state == "PENDING" or .state == "EXPECTED") then .context // "(unnamed check)"
    else empty end' 2>/dev/null) || pending=''
  [ -z "$pending" ] || FM_PR_GITHUB_CHECKS_PENDING=true

  # github_checks_not_green above judges whatever the rollup reports and cannot
  # see what never arrived, and the required-check reader below names only what
  # branch protection or a ruleset declares - so an unprotected base with a
  # dropped pull_request delivery clears both. This runs independently of the
  # rollup, so a rollup made non-empty and green by a workflow_dispatch
  # diagnostic run, a push-triggered run, or an external status context does
  # not satisfy it. Only a trigger not confirmed to skip this pull request's
  # own base branch and changed files arms it: "no" and "unreadable" both leave
  # the merge behavior untouched, and every stand-down says so on stderr rather
  # than disarming the gate in silence.
  github_repo_has_pr_ci_workflow "$merge_ref" "$base"
  case "$FM_PR_GITHUB_PR_CI" in
    unreadable)
      echo "note: could not read this repository's workflow triggers, so the dropped-CI-event check is disarmed for this merge attempt" >&2
      ;;
    no)
      [ -z "$FM_PR_GITHUB_PR_CI_SKIP" ] \
        || echo "note: no pull_request-triggered workflow applies to this pull request - $FM_PR_GITHUB_PR_CI_SKIP confirmed it is skipped at base $base - so the dropped-CI-event check is disarmed for this merge attempt" >&2
      ;;
    yes)
      github_check_dropped_ci_event "$live_head" "$created"
      case "$FM_PR_GITHUB_DROPPED_CI" in
        unreadable)
          echo "note: could not read the pull_request-event run count for head $live_head, so no absence was confirmed and the dropped-CI-event check is disarmed for this merge attempt" >&2
          ;;
        expired)
          echo "note: no pull_request-event run is recorded for head $live_head and both its commit and this pull request are older than GitHub's Actions run retention window, so that absence is expired evidence rather than a confirmed one and the dropped-CI-event check is disarmed for this merge attempt" >&2
          ;;
        grace)
          if [ "$WAIVE_NO_CI_EVIDENCE" = true ]; then
            FM_PR_NO_CI_EVIDENCE_WAIVED=true
            waived_notice="notice: --waive-no-ci-evidence accepted head $live_head with no pull_request-triggered check reported yet, younger than the grace window; this merge will be recorded as attended-ci-waived merge authority once the forge accepts it"
          else
            FM_PR_GITHUB_UNREPORTED=true
            refusals="$refusals  - no pull_request-triggered check has reported for head $live_head yet, and its delivery is younger than the grace window; re-check shortly, or once attended and certain, merge again with --waive-no-ci-evidence $URL (refused while away; recorded as attended-ci-waived merge authority)
"
          fi
          ;;
        dropped)
          if [ "$WAIVE_NO_CI_EVIDENCE" = true ]; then
            FM_PR_NO_CI_EVIDENCE_WAIVED=true
            waived_notice="notice: --waive-no-ci-evidence accepted head $live_head as a suspected dropped CI event; this merge will be recorded as attended-ci-waived merge authority once the forge accepts it"
          else
            FM_PR_GITHUB_OTHER_REFUSAL=true
            refusals="$refusals  - no pull_request-triggered check has reported for head $live_head, and its delivery is already past the grace window: wait and retry this merge first, because a run still on its way looks identical here once the delivery has aged out of the window, and treat it as a suspected dropped CI event only if a retry still finds none. Neither is ever treated as green. Once attended and certain, merge again with --waive-no-ci-evidence $URL (refused while away; recorded as attended-ci-waived merge authority)
"
          fi
          ;;
      esac
      ;;
  esac

  case "$state" in
    [oO][pP][eE][nN]) ;;
    *)
      FM_PR_GITHUB_OTHER_REFUSAL=true
      refusals="$refusals  - state is \"${state:-unreadable}\", not open
"
      ;;
  esac
  if [ "$draft" != false ]; then
    FM_PR_GITHUB_OTHER_REFUSAL=true
    refusals="$refusals  - the pull request is a draft
"
  fi
  if [ "$mergeable" != MERGEABLE ]; then
    mergeable_refusal="  - mergeable is \"${mergeable:-unreadable}\", not MERGEABLE
"
    [ "$mergeable" = UNKNOWN ] || FM_PR_GITHUB_OTHER_REFUSAL=true
  fi
  if [ "$merge_state" = DIRTY ]; then
    FM_PR_GITHUB_OTHER_REFUSAL=true
    refusals="$refusals  - mergeStateStatus is DIRTY (conflicts)
"
  fi

  uncovered=''
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    covered=0
    if [ "${#ALLOW_RED[@]}" -gt 0 ]; then
      for check in "${ALLOW_RED[@]}"; do
        [ "$check" = "$name" ] && covered=1
      done
    fi
    if [ "$covered" -eq 1 ]; then
      waived_red="${waived_red:+$waived_red, }$name"
    else
      refusals="$refusals  - check '$name' is not green
"
      uncovered="${uncovered:+$uncovered, }$name"
    fi
  done <<EOF
$red
EOF

  unreported=''
  if ! github_read_required_contexts "$base"; then
    FM_PR_GITHUB_OTHER_REFUSAL=true
    while IFS= read -r line; do
      refusals="$refusals  - $line, so a required check that has not reported cannot be ruled out
"
    done <<EOF
$FM_PR_GITHUB_REQUIRED_ERROR
EOF
  fi
  if ! github_read_required_producers "$live_head"; then
    FM_PR_GITHUB_OTHER_REFUSAL=true
    refusals="$refusals  - required check producers at head $live_head could not be read
"
  fi
  producers=$FM_PR_GITHUB_PRODUCERS
  if ! missing=$(github_required_checks_missing "$json" "$FM_PR_GITHUB_REQUIRED" "$producers"); then
    FM_PR_GITHUB_OTHER_REFUSAL=true
    refusals="$refusals  - the GitHub pull request check rollup could not be read
"
  else
    while IFS= read -r name; do
      [ -n "$name" ] || continue
      [ "${#ALLOW_MISSING[@]}" -gt 0 ] && [ "${ALLOW_MISSING[0]}" = "$name" ] && continue
      refusals="$refusals  - required check '$name' has not reported at head $live_head
"
      FM_PR_GITHUB_UNREPORTED=true
      unreported="${unreported:+$unreported, }$name"
    done <<EOF
$missing
EOF
  fi

  note_expected_head "$live_head"
  if [ -n "$FM_PR_EXPECTED_HEAD_REFUSAL" ]; then
    FM_PR_GITHUB_OTHER_REFUSAL=true
    refusals="$refusals$FM_PR_EXPECTED_HEAD_REFUSAL
"
  fi

  if [ -n "$mergeable_refusal" ]; then
    if [ -z "$refusals" ] && [ "$mergeable" = UNKNOWN ]; then
      return 3
    fi
    refusals="$refusals$mergeable_refusal"
  fi

  if [ -n "$refusals" ]; then
    printf 'error: refusing to merge %s\n' "$URL" >&2
    printf '%s' "$refusals" >&2
    [ -z "$uncovered" ] || printf 'error: these checks are not green: %s\n' "$uncovered" >&2
    [ -z "$unreported" ] || printf 'error: these required checks have not reported: %s\n' "$unreported" >&2
    return 1
  fi
  if [ -n "$waived_notice" ]; then
    printf '%s\n' "$waived_notice" >&2
    printf 'verified: %s is open and mergeable, with no check red at head %s%s and its missing CI evidence waived\n' \
      "$URL" "$live_head" "${waived_red:+ other than waived $waived_red,}" >&2
  else
    printf 'verified: %s is open and mergeable, with every unwaived required check reported and every unwaived check green at head %s\n' \
      "$URL" "$live_head" >&2
  fi
  FM_PR_MERGE_HEAD=$live_head
  FM_PR_GITHUB_BASE=$base
}

github_update_behind_branch() {
  local old_head=$FM_PR_MERGE_HEAD new_head='' attempt_error status
  local poll=${mergeable_retry_delay:-3} deadline
  deadline=$((SECONDS + poll * 5))
  attempt_error=$(mktemp "${TMPDIR:-/tmp}/fm-pr-merge-update.XXXXXX") || return 1
  if ! gh api --method PUT "repos/$PR_OWNER/$PR_REPO/pulls/$PR_NUMBER/update-branch" \
    -f "expected_head_sha=$old_head"; then
    rm -f "$attempt_error"
    return 1
  fi
  while :; do
    status=0
    github_verify_mergeable 2> "$attempt_error" || status=$?
    if [ -z "$FM_PR_GITHUB_LIVE_HEAD" ]; then
      cat "$attempt_error" >&2
      rm -f "$attempt_error"
      return 1
    fi
    if [ -z "$new_head" ] && [ "$FM_PR_GITHUB_LIVE_HEAD" != "$old_head" ]; then
      new_head=$FM_PR_GITHUB_LIVE_HEAD
      if ! record_pr_metadata || ! grep -qxF "pr_head=$new_head" "$META"; then
        echo "error: could not record the updated GitHub head $new_head" >&2
        rm -f "$attempt_error"
        return 1
      fi
    fi
    if [ -n "$new_head" ] && [ "$FM_PR_GITHUB_LIVE_HEAD" != "$new_head" ]; then
      echo "error: the GitHub pull request head moved again after its branch update" >&2
      rm -f "$attempt_error"
      return 1
    fi
    if [ "$status" -ne 0 ] && [ "$status" -ne 3 ] && { [ "$FM_PR_GITHUB_CHECKS_FAILED" = true ] \
      || [ "$FM_PR_GITHUB_OTHER_REFUSAL" = true ] || {
      [ "$FM_PR_GITHUB_CHECKS_PENDING" != true ] \
      && [ "$FM_PR_GITHUB_UNREPORTED" != true ]; }; }; then
      cat "$attempt_error" >&2
      rm -f "$attempt_error"
      return 1
    fi
    if [ "$status" -eq 0 ] && [ -n "$new_head" ]; then
      if [ "$FM_PR_GITHUB_BEHIND" = false ]; then
        cat "$attempt_error" >&2
        rm -f "$attempt_error"
        return 0
      fi
      echo "error: the GitHub pull request head or base moved again after its branch update" >&2
      rm -f "$attempt_error"
      return 1
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      cat "$attempt_error" >&2
      if [ -z "$new_head" ]; then
        echo "error: $URL was updated but its new head is not visible yet; run the merge again once its checks pass" >&2
      else
        echo "error: $URL was updated to $new_head but its checks are not ready; run the merge again once its checks pass" >&2
      fi
      rm -f "$attempt_error"
      return 1
    fi
    sleep "$poll"
  done
}

# Read one live GitHub pull request view after gh returns. The selected
# fields distinguish a landed pull request from a merge-queue entry and retain
# the concrete state needed for a refusal. gh supplies the complete queue-aware
# view; if that post-merge read becomes unavailable, gh-axi is the degradation
# path that can prove only a landed merge. gh remains a pre-merge prerequisite.
FM_PR_GITHUB_STATE=
FM_PR_GITHUB_MERGED=
FM_PR_GITHUB_QUEUED=
FM_PR_GITHUB_BASE=
FM_PR_GITHUB_QUEUE_OBSERVED=false
github_read_outcome_with_gh() {
  local fields line
  local total=0 named=0
  local state='' merged='' queued='' base=''

  # shellcheck disable=SC2016  # GraphQL variables are literal query syntax.
  if ! fields=$(gh api graphql \
    -f query='query($owner:String!,$repo:String!,$number:Int!){repository(owner:$owner,name:$repo){pullRequest(number:$number){state merged isInMergeQueue baseRefName}}}' \
    -F "owner=$PR_OWNER" -F "repo=$PR_REPO" -F "number=$PR_NUMBER" \
    --jq '.data.repository.pullRequest | "state=" + (.state // ""), "merged=" + (.merged | tostring), "queued=" + (.isInMergeQueue | tostring), "base=" + (.baseRefName // "")' \
    2>/dev/null) || [ -z "$fields" ]; then
    return 1
  fi
  while IFS= read -r line; do
    total=$((total + 1))
    case "$line" in
      state=*) state=${line#state=} ;;
      merged=*) merged=${line#merged=} ;;
      queued=*) queued=${line#queued=} ;;
      base=*) base=${line#base=} ;;
      *) continue ;;
    esac
    named=$((named + 1))
  done <<FIELDS
$fields
FIELDS
  if [ "$named" -ne 4 ] || [ "$total" -ne 4 ] || [ -z "$state" ] \
    || { [ "$merged" != true ] && [ "$merged" != false ]; } \
    || { [ "$queued" != true ] && [ "$queued" != false ]; } \
    || [ -z "$base" ]; then
    return 1
  fi

  FM_PR_GITHUB_STATE=$state
  FM_PR_GITHUB_MERGED=$merged
  FM_PR_GITHUB_QUEUED=$queued
  FM_PR_GITHUB_BASE=$base
  FM_PR_GITHUB_QUEUE_OBSERVED=true
}

github_read_outcome_with_gh_axi() {
  local output state
  if ! output=$(gh-axi pr view "$PR_NUMBER" --repo "$PR_OWNER/$PR_REPO" 2>/dev/null); then
    return 1
  fi
  if ! state=$(printf '%s\n' "$output" | awk '
    $1 == "state:" { count++; value=$2 }
    END { if (count == 1 && value != "") print value; else exit 1 }
  '); then
    return 1
  fi
  case "$state" in
    merged)
      FM_PR_GITHUB_STATE=MERGED
      FM_PR_GITHUB_MERGED=true
      FM_PR_GITHUB_QUEUED=false
      ;;
    *)
      FM_PR_GITHUB_STATE=$state
      FM_PR_GITHUB_MERGED=false
      FM_PR_GITHUB_QUEUED=unknown
      ;;
  esac
  FM_PR_GITHUB_BASE=
  FM_PR_GITHUB_QUEUE_OBSERVED=false
}

github_read_outcome() {
  if ! command -v gh >/dev/null 2>&1; then
    if github_read_outcome_with_gh_axi && [ "$FM_PR_GITHUB_MERGED" = true ]; then
      return 0
    fi
    echo "error: could not read the GitHub pull request outcome after the merge attempt; PR metadata and merge poll remain recorded" >&2
    return 1
  fi
  # Only a failed gh read falls back. A gh read that completes and reports the
  # pull request as neither merged nor queued is a concrete outcome, not a
  # missing one, so it keeps its own refusal. The gh-axi view cannot observe the
  # merge queue, so it can only turn this into a proved merge or into a refusal.
  github_read_outcome_with_gh && return 0
  if github_read_outcome_with_gh_axi && [ "$FM_PR_GITHUB_MERGED" = true ]; then
    return 0
  fi
  echo "error: could not read the GitHub pull request outcome after the merge attempt: the gh read failed and the gh-axi view could not prove the outcome either; PR metadata and merge poll remain recorded" >&2
  return 1
}

# Read the effective merge-queue method for the observed base branch. The four
# situations the refusal has to keep apart - no queue rule, a rules response
# that could not be read, several rules that disagree, and a rule whose method
# this script does not recognise - are reported as a status rather than folded
# into one failure, because each one means something different to the operator.
FM_PR_GITHUB_QUEUE_METHOD=
FM_PR_GITHUB_QUEUE_METHODS=
FM_PR_GITHUB_QUEUE_STATUS=unreadable
github_read_queue_method() {
  local methods line candidate method='' count=0 branch_path
  local unrecognised=false conflicting=false api_err api_err_text
  FM_PR_GITHUB_QUEUE_METHOD=
  FM_PR_GITHUB_QUEUE_METHODS=
  FM_PR_GITHUB_QUEUE_STATUS=unreadable
  command -v gh >/dev/null 2>&1 || return 0
  [ -n "$FM_PR_GITHUB_BASE" ] || return 0
  branch_path=$(github_urlencode_path_segment "$FM_PR_GITHUB_BASE")
  api_err=$(mktemp "${TMPDIR:-/tmp}/fm-pr-merge-queue-rules.XXXXXX") || return 0
  if ! methods=$(gh api \
    --paginate "repos/$PR_OWNER/$PR_REPO/rules/branches/$branch_path" \
    --jq '.[] | select(.type == "merge_queue") | "merge_method=" + (.parameters.merge_method // "")' \
    2>"$api_err"); then
    api_err_text=$(cat "$api_err" 2>/dev/null)
    rm -f "$api_err"
    # A repository that cannot have branch rules cannot have a merge_queue
    # rule either, so that specific refusal resolves to no queue rather than
    # the generic unreadable status.
    if github_branch_rules_unavailable_on_plan "$api_err_text"; then
      FM_PR_GITHUB_QUEUE_STATUS=none
    fi
    return 0
  fi
  rm -f "$api_err"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      merge_method=*) candidate=${line#merge_method=} ;;
      *) return 0 ;;
    esac
    count=$((count + 1))
    case "$candidate" in
      MERGE|SQUASH|REBASE) ;;
      *) unrecognised=true ;;
    esac
    if [ -z "$FM_PR_GITHUB_QUEUE_METHODS" ] && [ "$count" -eq 1 ]; then
      FM_PR_GITHUB_QUEUE_METHODS=$candidate
    else
      case ",$FM_PR_GITHUB_QUEUE_METHODS," in
        *",$candidate,"*) ;;
        *)
          FM_PR_GITHUB_QUEUE_METHODS="$FM_PR_GITHUB_QUEUE_METHODS,$candidate"
          conflicting=true
          ;;
      esac
    fi
    method=$candidate
  done <<METHODS
$methods
METHODS
  if [ "$count" -eq 0 ]; then
    FM_PR_GITHUB_QUEUE_STATUS=none
  elif [ "$conflicting" = true ]; then
    FM_PR_GITHUB_QUEUE_STATUS=conflicting
  elif [ "$unrecognised" = true ]; then
    FM_PR_GITHUB_QUEUE_STATUS=unrecognised
  else
    FM_PR_GITHUB_QUEUE_STATUS=single
    FM_PR_GITHUB_QUEUE_METHOD=$method
  fi
}

record_pr_metadata() {
  if ! FM_PR_CHECK_MERGE=1 "$SCRIPT_DIR/fm-pr-check.sh" "$ID" "$URL"; then
    return 1
  fi
  grep -qxF "pr=$URL" "$META" || {
    echo "error: PR metadata recording failed" >&2
    return 1
  }
}

require_released_captain_hold() {
  local hold_status=0
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$SCRIPT_DIR/fm-captain-hold.sh" open "$ID" --distinguish-absent || hold_status=$?
  case "$hold_status" in
    0)
      echo "error: task $ID is still held for the captain; release it before merging" >&2
      return 1
      ;;
    1|3) return 0 ;;
    *)
      echo "error: could not determine whether task $ID is still held for the captain; refusing to merge" >&2
      return 1
      ;;
  esac
}

FM_PR_MERGE_AUTHORITY=
# The authority read. bin/fm-merge-authority-lib.sh owns what the away-posture
# record's presence means; this function owns what a merge run may do about it,
# so the answer the merge poll later tags its ledger row with is the same answer
# resolved here. An unreadable record refuses rather than being skipped.
resolve_merge_authority() {
  FM_PR_MERGE_AUTHORITY=
  if fm_merge_authority_resolve "$FM_HOME" "$STATE" "$META" "$ID"; then
    FM_PR_MERGE_AUTHORITY=$FM_MERGE_AUTHORITY
    return 0
  fi
  echo "error: PR merge refused - the away-posture record could not be read; nothing was merged" >&2
  return 1
}

# Take the away record's own lock (bin/fm-afk-contract.sh owns it) so that
# record cannot be published, replaced, or archived between the authority read
# below and the forge command that acts on it. Refuses without the lock: a merge
# on authority nothing is holding still is exactly what this closes. This is the
# only path that holds both the per-task control lock and the away-record lock,
# and it always takes them in that order; the away-record side takes only its own
# lock, so the pair cannot deadlock.
hold_away_record_for_merge() {
  fm_afk_contract_lock_hold "$STATE" && return 0
  echo "error: PR merge refused - the away-posture record could not be locked for the merge; nothing was merged" >&2
  return 1
}

require_current_away_authority() {
  FM_PR_AWAY_POSTURE=false
  if fm_afk_contract_away_present "$STATE"; then
    FM_PR_AWAY_POSTURE=true
    if [ "$PROVIDER" = github ] && [ "$FM_PR_GITHUB_AUTO_REQUESTED" = true ]; then
      echo "error: --auto is attended-only; while the away-posture record exists only a synchronous merge may run under its authority lock" >&2
      return 2
    fi
    if [ "$PROVIDER" = gitlab ] \
      && { [ "$FM_PR_GITLAB_ASYNC_REQUESTED" = true ] || [ "$FM_PR_GITLAB_ASYNC_CONFIGURED" = true ]; }; then
      echo "error: GitLab auto-merge is attended-only; while the away-posture record exists only an immediate merge may run under its authority lock" >&2
      return 2
    fi
  fi
  fm_lease_forbid_branch "PR merge (fm-pr-merge)" --away-relocated
  resolve_merge_authority || return 1
  if [ "$FM_PR_AWAY_POSTURE" = true ] && [ "${#ALLOW_RED[@]}" -gt 0 ]; then
    echo "error: --allow-red is attended-only; while the away-posture record exists the green check is absolute" >&2
    return 2
  fi
  if [ "$FM_PR_AWAY_POSTURE" = true ] && [ "${#ALLOW_MISSING[@]}" -gt 0 ]; then
    echo "error: --allow-missing is attended-only; while the away-posture record exists every required check must report" >&2
    return 2
  fi
  if [ "$FM_PR_AWAY_POSTURE" = true ] && [ "$WAIVE_NO_CI_EVIDENCE" = true ]; then
    echo "error: --waive-no-ci-evidence is attended-only; while the away-posture record exists the no-CI-evidence refusal is absolute" >&2
    return 2
  fi
  if [ "$FM_PR_AWAY_POSTURE" = true ] && [ "$ALLOW_NO_PIPELINE" = true ]; then
    echo "error: --allow-no-pipeline is attended-only; while the away-posture record exists a GitLab merge requires a successful head pipeline" >&2
    return 2
  fi
}

require_local_macos_pass() {
  local repo covered record
  repo=$(fm_pr_macos_repo "$PR_HOST" "$PR_PATH") || return 1
  covered=$(fm_pr_macos_coverage "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/pr-macos" "$repo") || return 1
  [ "$covered" = false ] && return 0
  if [ "$FM_PR_GITHUB_AUTO_REQUESTED" = true ]; then
    echo "error: $repo is listed in config/pr-macos, so --auto is refused because GitHub could merge a later head without a local macOS Bash pass; merge directly without --auto after bin/fm-pr-macos.sh $URL passes" >&2
    return 1
  fi
  github_read_queue_method
  if [ "$FM_PR_GITHUB_QUEUE_STATUS" != none ]; then
    echo "error: $repo is listed in config/pr-macos, but base branch $FM_PR_GITHUB_BASE is not proven free of a merge queue (queue rules: $FM_PR_GITHUB_QUEUE_STATUS), so GitHub could merge later; merge directly to a base without a merge queue after bin/fm-pr-macos.sh $URL passes" >&2
    return 1
  fi
  record=$(fm_pr_macos_record "$STATE" "$repo" "$FM_PR_MERGE_HEAD") || return 1
  if [ ! -d "$record.running" ] && [ -f "$record" ] && [ ! -L "$record" ] &&
    printf 'passed %s %s\n' "$repo" "$FM_PR_MERGE_HEAD" | cmp -s - "$record"; then
    return 0
  fi
  echo "error: no local macOS Bash pass for $FM_PR_MERGE_HEAD; run bin/fm-pr-macos.sh $URL" >&2
  return 1
}

persist_accepted_merge_authority() {
  local status=0
  MERGE_META_LOCK=$(fm_meta_lock_path "$META") || return 1
  fm_lock_acquire_wait "$MERGE_META_LOCK" || return 1
  fm_merge_authority_persist "$STATE" "$ID" "$META" \
    "$PROVIDER" "$PR_HOST" "$PR_PATH" "$PR_NUMBER" "$FM_PR_MERGE_AUTHORITY" \
    || status=1
  fm_lock_release "$MERGE_META_LOCK" || status=1
  MERGE_META_LOCK=
  if [ "$status" -eq 0 ]; then
    return 0
  fi
  printf 'actionable: the forge accepted the merge request for %s but its merge authority could not be persisted; the merge poll remains armed\n' \
    "$URL" >&2
  return 1
}

# While away, a merge proceeds only when the base branch's rules prove no
# merge queue, because a queued merge can land after its away authority
# lapses with the record's archive. A repository whose
# plan does not expose branch rules at all (GitHub's "Upgrade to GitHub Pro or
# make this repository public" 403) proves that on its own, since such a
# repository cannot have a merge_queue rule either; see
# github_read_queue_method, which resolves that specific 403 to status=none.
# Every other failure to read the queue state (auth, rate limit, network, a
# 404, or an unrelated 403) stays unreadable and refuses the merge. The merge
# stays synchronous (--auto is refused earlier) and every other gate still
# applies.
refuse_github_queue_while_away() {
  [ "$FM_PR_AWAY_POSTURE" = true ] || return 0
  # Accepted confused-agent-grade limitation, as in bin/fm-lease-lib.sh, not an
  # oversight: a queue rule or PR base change after this preflight can still
  # enqueue the merge, which can land after its away authority lapses.
  github_read_queue_method
  [ "$FM_PR_GITHUB_QUEUE_STATUS" = none ] && return 0
  echo "error: GitHub merge refused while away because the base branch's merge-queue state does not prove an immediate merge; nothing was handed to the forge" >&2
  return 2
}

require_recorded_pr_identity() {
  local existing
  existing=$(grep '^pr=' "$META" | tail -1 | cut -d= -f2- || true)
  [ -n "$existing" ] || return 0
  [ "$existing" = "$URL" ] && return 0
  # Parsed in a subshell so FM_PR_* stays the new URL's identity for every
  # caller after this gate; only the already-notified verdict escapes.
  if ( fm_pr_url_parse "$existing" \
    && fm_pr_poll_merge_already_notified "$STATE" "$ID" \
      "$FM_PR_PROVIDER" "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER" ); then
    return 0
  fi
  echo "error: task $ID is bound to $existing, not $URL" >&2
  return 1
}

FM_PR_GITHUB_MERGE_ACCEPTED=false
FM_PR_GITHUB_CALLER_METHOD=

# The single gate every statement about what the forge accepted, armed, or
# reported has to pass. A merge command that failed accepted nothing, so no
# such statement may be made on its path, and routing them all through one
# predicate keeps a later one from being written without the gate.
github_merge_command_succeeded() {
  [ "$FM_PR_GITHUB_MERGE_ACCEPTED" = true ]
}

github_report_forge_output() {
  local output=$1 line
  github_merge_command_succeeded || return 0
  [ -n "$output" ] || return 0
  echo "error: the merge command's own output follows, quoted; it is the forge CLI's report, not this script's verdict:" >&2
  while IFS= read -r line; do
    printf 'error: > %s\n' "$line" >&2
  done <<OUTPUT
$output
OUTPUT
}

github_state_is_open() {
  case "$FM_PR_GITHUB_STATE" in
    [oO][pP][eE][nN]) return 0 ;;
    *) return 1 ;;
  esac
}

# Whether the caller's own named method is the one the queue is configured for,
# compared without regard to the spelling either side happens to use.
github_caller_method_is() {
  case "$FM_PR_GITHUB_CALLER_METHOD" in
    [mM][eE][rR][gG][eE]) [ "$1" = merge ] ;;
    [sS][qQ][uU][aA][sS][hH]) [ "$1" = squash ] ;;
    [rR][eE][bB][aA][sS][eE]) [ "$1" = rebase ] ;;
    *) return 1 ;;
  esac
}

github_report_queue_rules() {
  local queue_method methods_display
  if [ "$FM_PR_AWAY_POSTURE" = true ]; then
    printf 'error: the direct merge did not land while the away-posture record exists; merge-queue retry flags are unavailable because a queued merge would outlive its authority\n' >&2
    return 0
  fi
  github_read_queue_method
  case "$FM_PR_GITHUB_QUEUE_STATUS" in
    single)
      case "$FM_PR_GITHUB_QUEUE_METHOD" in
        MERGE) queue_method=merge ;;
        SQUASH) queue_method=squash ;;
        REBASE) queue_method=rebase ;;
      esac
      if github_merge_command_succeeded \
        && [ "$FM_PR_GITHUB_AUTO_REQUESTED" = true ] \
        && github_caller_method_is "$queue_method"; then
        printf 'error: this run refuses even though the request for %s was accepted with the exact flags base branch %s requires (--auto --%s): the pull request has still not entered the merge queue, so no landed or queued outcome is proven; re-check the pull request'"'"'s merge queue state before retrying\n' \
          "$URL" "$FM_PR_GITHUB_BASE" "$queue_method" >&2
      else
        printf 'error: base branch %s requires the merge queue; retry with: %s %s %s --attended-override -- --auto --%s\n' \
          "$FM_PR_GITHUB_BASE" "$0" "$ID" "$URL" "$queue_method" >&2
      fi
      ;;
    conflicting)
      printf 'error: base branch %s has conflicting merge queue methods (%s); exact retry flags are ambiguous\n' \
        "$FM_PR_GITHUB_BASE" "${FM_PR_GITHUB_QUEUE_METHODS//,/, }" >&2
      ;;
    unrecognised)
      methods_display=${FM_PR_GITHUB_QUEUE_METHODS//,/, }
      [ -n "$methods_display" ] || methods_display='<none reported>'
      printf 'error: base branch %s requires the merge queue, but its configured merge method (%s) is not one this script recognises, so exact retry flags cannot be named\n' \
        "$FM_PR_GITHUB_BASE" "$methods_display" >&2
      ;;
    unreadable)
      printf 'error: the branch rules for base branch %s could not be read, so a merge queue requirement can be neither confirmed nor ruled out here\n' \
        "${FM_PR_GITHUB_BASE:-<unknown>}" >&2
      ;;
  esac
}

github_report_unmerged_outcome() {
  printf 'error: GitHub merge outcome was not successful: state=%s, merged=%s, isInMergeQueue=%s\n' \
    "$FM_PR_GITHUB_STATE" "$FM_PR_GITHUB_MERGED" "$FM_PR_GITHUB_QUEUED" >&2
  if ! github_state_is_open || [ "$FM_PR_GITHUB_MERGED" != false ] \
    || [ "$FM_PR_GITHUB_QUEUED" = true ]; then
    return 0
  fi
  if [ "$FM_PR_GITHUB_AUTO_REQUESTED" = true ]; then
    if github_merge_command_succeeded; then
      printf 'error: auto-merge was requested and armed for %s, but nothing is merged or in the merge queue yet, so this run refuses instead of reporting an unproved merge\n' \
        "$URL" >&2
    else
      printf 'error: auto-merge was requested for %s, but the merge command itself failed, so nothing was enabled, merged or queued\n' \
        "$URL" >&2
    fi
  fi
  if [ "$FM_PR_GITHUB_QUEUE_OBSERVED" != true ]; then
    if [ "$FM_PR_AWAY_POSTURE" = true ]; then
      printf 'error: the synchronous merge did not land while the away-posture record exists; no asynchronous merge or queue retry is available under away authority\n' >&2
    else
      printf 'error: the merge queue could not be observed for %s because the queue-aware read was unavailable, so a pull request already in the merge queue cannot be told apart from one that never entered it; re-check the pull request'"'"'s merge queue state before retrying\n' \
        "$URL" >&2
    fi
    return 0
  fi
  github_report_queue_rules
}

gitlab_confirm_merged() {
  local json state
  if ! json=$(GITLAB_HOST="$FM_PR_HOST" glab mr view "$PR_NUMBER" \
    -R "$PROJECT_URL" -F json 2>/dev/null) || [ -z "$json" ]; then
    printf 'actionable: GitLab accepted the merge request for %s but its landed state could not be confirmed; the merge poll remains armed\n' \
      "$URL" >&2
    return 2
  fi
  if ! state=$(printf '%s' "$json" | jq -r \
    'if type == "object" and (.state | type == "string") then .state else error("invalid state") end' \
    2>/dev/null); then
    printf 'actionable: GitLab accepted the merge request for %s but its landed state could not be confirmed; the merge poll remains armed\n' \
      "$URL" >&2
    return 2
  fi
  [ "$state" = merged ]
}

# Unlike gh and glab, "tea api" reports an HTTP-level failure (a rejected or
# malformed merge request included) with exit status 0 and the error only in
# the response body, verified empirically against a real Forgejo instance. So
# this confirmation is not a bonus corroboration of an already-trusted exit
# code the way gitlab_confirm_merged's is: it is the only reliable signal that
# a Forgejo merge landed at all.
forgejo_confirm_merged() {
  local json merged
  if ! json=$(tea api --login "$FORGEJO_LOGIN" --repo "$PR_OWNER/$PR_REPO" \
    "/repos/{owner}/{repo}/pulls/$PR_NUMBER" 2>/dev/null) || [ -z "$json" ]; then
    return 2
  fi
  if ! merged=$(printf '%s' "$json" | jq -r \
    'if type == "object" and (.merged | type == "boolean") then .merged else error("invalid merged field") end' \
    2>/dev/null); then
    return 2
  fi
  [ "$merged" = true ]
}

# Record before either forge call. This arms the merge poll without claiming a
# landed outcome, so even a provider read failure after a real merge cannot
# leave teardown without the PR identity it needs to verify the result.
away_status=0
require_current_away_authority || away_status=$?
[ "$away_status" -eq 0 ] || exit "$away_status"
require_recorded_pr_identity || exit 1
record_pr_metadata || exit 1
require_released_captain_hold || exit 1

# Accepted confused-agent-grade limitation, as in bin/fm-lease-lib.sh, not an
# oversight: if this lock-owning shell dies while its gh or glab child lives,
# stale-owner recovery can release the record for archive or replacement and
# the orphaned forge child can still merge on the lapsed away authority.
case "$PROVIDER" in
  github)
    merge_output=
    merge_args=()
    if ! caller_has_merge_method "$@"; then
      merge_args=(--squash)
    fi
    github_add_squash_summary "$@"
    FM_PR_GITHUB_CALLER_METHOD=$(caller_merge_method "$@")
    # mergeable reads UNKNOWN for a short while after a push or base-branch
    # change while GitHub recomputes it; retry a bounded number of times,
    # re-reading and re-checking every live condition on each attempt, rather
    # than refusing a pull request that is simply still being computed. The
    # delay is capped at 0-10 seconds so the wait stays short under the lock.
    mergeable_retry_delay=${FM_PR_GITHUB_MERGEABLE_RETRY_DELAY:-3}
    case "$mergeable_retry_delay" in
      [0-9] | 10) ;;
      *) mergeable_retry_delay=3 ;;
    esac
    mergeable_attempt=1
    while :; do
      mergeable_status=0
      github_verify_mergeable || mergeable_status=$?
      if [ "$mergeable_status" -eq 0 ]; then
        break
      fi
      if [ "$mergeable_status" -ne 3 ] || [ "$mergeable_attempt" -ge 5 ]; then
        break
      fi
      sleep "$mergeable_retry_delay"
      mergeable_attempt=$((mergeable_attempt + 1))
    done
    if [ "$mergeable_status" -ne 0 ]; then
      if [ "$mergeable_status" -eq 3 ]; then
        printf 'error: mergeability for %s is still being computed by GitHub; retry shortly\n' "$URL" >&2
      fi
      exit 1
    fi
    # The away record is locked first, so this last presence and authority read
    # and the forge command below share one live-owner critical section.
    hold_away_record_for_merge || exit 1
    away_status=0
    require_current_away_authority || away_status=$?
    [ "$away_status" -eq 0 ] || exit "$away_status"
    refuse_github_queue_while_away || exit 2
    if [ "$FM_PR_GITHUB_BEHIND" = true ]; then
      if [ "$UPDATE_BRANCH" != true ]; then
        echo "error: $URL is behind its base; updating its source branch requires explicit --update-branch consent on this authorized merge request (the update remains if new checks prevent merging)" >&2
        exit 1
      fi
      github_update_behind_branch || exit 1
    fi
    require_local_macos_pass || exit 1
    merge_status=0
    merge_output=$(gh pr merge "$PR_NUMBER" --repo "$PR_OWNER/$PR_REPO" \
      --match-head-commit "$FM_PR_MERGE_HEAD" \
      "${merge_args[@]+"${merge_args[@]}"}" "$@" 2>&1) || merge_status=$?
    if [ "$merge_status" -eq 0 ]; then
      FM_PR_GITHUB_MERGE_ACCEPTED=true
      # Only ever true when the away-posture record was absent (attended is
      # the only authority require_current_away_authority resolves outside
      # it), so this never collides with a yolo or away-grant authority.
      if [ "$FM_PR_MERGE_AUTHORITY" = attended ] && [ "$FM_PR_NO_CI_EVIDENCE_WAIVED" = true ]; then
        FM_PR_MERGE_AUTHORITY=attended-ci-waived
      fi
      persist_accepted_merge_authority || exit 1
      fm_afk_contract_lock_release || true
      fm_lock_release "$MERGE_CONTROL_LOCK" || true
      MERGE_CONTROL_LOCK=
    else
      fm_afk_contract_lock_release || true
      fm_lock_release "$MERGE_CONTROL_LOCK" || true
      MERGE_CONTROL_LOCK=
      [ -z "$merge_output" ] || printf '%s\n' "$merge_output" >&2
      if github_read_outcome; then
        if [ "$FM_PR_GITHUB_MERGED" != true ] && [ "$FM_PR_GITHUB_QUEUED" != true ]; then
          github_report_unmerged_outcome
        else
          printf 'actionable: the merge command for %s failed, but the pull request reads back as state=%s, merged=%s, isInMergeQueue=%s\n' \
            "$URL" "$FM_PR_GITHUB_STATE" "$FM_PR_GITHUB_MERGED" "$FM_PR_GITHUB_QUEUED" >&2
        fi
      fi
      exit "$merge_status"
    fi
    if ! github_read_outcome; then
      github_report_forge_output "$merge_output"
      exit 1
    fi
    if [ "$FM_PR_GITHUB_MERGED" = true ]; then
      printf 'verified: %s is merged (state=%s, merged=%s, isInMergeQueue=%s)\n' \
        "$URL" "$FM_PR_GITHUB_STATE" "$FM_PR_GITHUB_MERGED" "$FM_PR_GITHUB_QUEUED"
    elif [ "$FM_PR_GITHUB_QUEUED" = true ]; then
      printf 'verified: %s is queued (state=%s, merged=%s, isInMergeQueue=%s)\n' \
        "$URL" "$FM_PR_GITHUB_STATE" "$FM_PR_GITHUB_MERGED" "$FM_PR_GITHUB_QUEUED"
      exit 0
    else
      github_report_forge_output "$merge_output"
      github_report_unmerged_outcome
      exit 1
    fi
    ;;
  gitlab)
    gitlab_verify_mergeable || exit 1
    # --sha binds the merge to the head this run verified, so a push that lands
    # in between is refused by GitLab instead of merged unverified. --yes only
    # skips the interactive confirmation, which no supervised run can answer;
    # the conditions above are what authorize the merge.
    # The away record is locked first, so this last presence and authority read
    # and the forge command below share one live-owner critical section.
    hold_away_record_for_merge || exit 1
    away_status=0
    require_current_away_authority || away_status=$?
    [ "$away_status" -eq 0 ] || exit "$away_status"
    merge_status=0
    gitlab_merge_args=()
    if [ "$FM_PR_AWAY_POSTURE" = true ]; then
      gitlab_merge_args=(--auto-merge=false)
    fi
    GITLAB_HOST="$FM_PR_HOST" glab mr merge "$PR_NUMBER" -R "$PROJECT_URL" \
      --sha "$FM_PR_MERGE_HEAD" --yes "$@" "${gitlab_merge_args[@]+"${gitlab_merge_args[@]}"}" || merge_status=$?
    if [ "$merge_status" -ne 0 ]; then
      fm_afk_contract_lock_release || true
      fm_lock_release "$MERGE_CONTROL_LOCK" || true
      MERGE_CONTROL_LOCK=
      exit "$merge_status"
    fi
    persist_accepted_merge_authority || exit 1
    fm_afk_contract_lock_release || true
    fm_lock_release "$MERGE_CONTROL_LOCK" || true
    MERGE_CONTROL_LOCK=
    gitlab_confirm_rc=0
    gitlab_confirm_merged || gitlab_confirm_rc=$?
    [ "$gitlab_confirm_rc" -eq 0 ] || exit 0
    ;;
  forgejo)
    forgejo_reject_unsupported_args "$@" || exit 1
    forgejo_method=$(caller_merge_method "$@")
    [ -n "$forgejo_method" ] || forgejo_method=$(forgejo_default_merge_style) || exit 1
    forgejo_verify_mergeable || exit 1
    # The away record is locked first, so this last presence and authority
    # read and the forge command below share one live-owner critical section.
    hold_away_record_for_merge || exit 1
    away_status=0
    require_current_away_authority || away_status=$?
    [ "$away_status" -eq 0 ] || exit "$away_status"
    # head_commit_id binds the merge to the head this run verified: Forgejo's
    # REST API rejects a mismatched value with "head out of date" (verified
    # against a real instance), matching --match-head-commit/--sha above. tea
    # exposes no such flag on its own merge subcommand, so the API is called
    # directly through "tea api" instead.
    merge_output=$(tea api --login "$FORGEJO_LOGIN" --repo "$PR_OWNER/$PR_REPO" \
      -X POST "/repos/{owner}/{repo}/pulls/$PR_NUMBER/merge" \
      -f "Do=$forgejo_method" -f "head_commit_id=$FM_PR_MERGE_HEAD" 2>&1) || true
    # "tea api" reports an HTTP-level failure with exit status 0 (also
    # verified against a real instance), so that output is kept only for the
    # failure report below; the merge is judged solely by reading the pull
    # request back through forgejo_confirm_merged. Only an unreadable read-back
    # (status 2) is retried, a bounded number of times, so a transient read
    # failure after a landed merge is not reported as unmerged; a definite
    # merged=false stops at once.
    forgejo_confirm_attempt=1
    while :; do
      forgejo_confirm_rc=0
      forgejo_confirm_merged || forgejo_confirm_rc=$?
      [ "$forgejo_confirm_rc" -eq 2 ] && [ "$forgejo_confirm_attempt" -lt 5 ] || break
      sleep 1
      forgejo_confirm_attempt=$((forgejo_confirm_attempt + 1))
    done
    if [ "$forgejo_confirm_rc" -ne 0 ]; then
      fm_afk_contract_lock_release || true
      fm_lock_release "$MERGE_CONTROL_LOCK" || true
      MERGE_CONTROL_LOCK=
      [ -z "$merge_output" ] || printf 'error: > %s\n' "$merge_output" >&2
      echo "error: Forgejo did not confirm $URL as merged" >&2
      exit 1
    fi
    persist_accepted_merge_authority || exit 1
    fm_afk_contract_lock_release || true
    fm_lock_release "$MERGE_CONTROL_LOCK" || true
    MERGE_CONTROL_LOCK=
    ;;
  *)
    echo "error: invalid PR merge request" >&2
    exit 2
    ;;
esac

# Reached only after the forge confirmed the merge landed: set -e exits on a
# refused or failed merge above, and a queued forge merge exits without an
# outcome while its existing poll remains armed.
outcome_rc=0
fm_merge_outcome_report "$FM_HOME" "$STATE" "$ID" "$URL" self \
  "${FM_PR_MERGE_AUTHORITY:-}" || outcome_rc=$?
case "$outcome_rc" in
  0) ;;
  3)
    printf 'actionable: merged %s but could not report it upward: this home has no readable secondmate identity or parent binding (.fm-secondmate-home, .fm-secondmate-parent)\n' \
      "$URL" >&2
    ;;
  *)
    printf 'actionable: merged %s but could not record the outcome for supervision\n' "$URL" >&2
    ;;
esac
