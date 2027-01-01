# Firstmate portable test shards

`bin/fm-test-run.sh` owns portable lane composition and execution.
`bin/fm-test-isolation-proof.sh` owns the proven-isolated candidate set.
`tests/fm-test-ci-timings.tsv` holds the committed per-script CI duration hints the packer reads.

## Affected pull requests

With `FM_CI_AFFECTED_TESTS=1`, eligible pull requests use the runner's existing `--changed` selection.
The coverage guard still checks the complete inventory and supplies the plan to the behavior jobs.
GitHub checks out a merge of the PR head into its base, so the planner compares that merge with its base parent and a PR behind main is not charged for main's changes.
A checkout of the PR head itself is compared with the merge base.
Only the PR's own commits are checked for merges, so neither GitHub's merge nor one already on main triggers a full run.
Any merge in the PR history since the merge base forces a full run, including upstream reconciliations.
The same fallback applies to missing or ambiguous merge bases, unexpected or dirty checkouts, any planner error, unknown tests, and a selection that cannot fit within the serial shard limit.
An empty selection, a changed path the map does not know, or any removed or renamed path also forces a full run.
Documentation changes run the documentation audience suite plus any suite that reads the changed file.
Every changed file selects its change map entry plus the tests that read it.
For files in `bin/` and `tests/`, those are the tests whose code names the file.
For other files, they are the tests that name its path, or a parent directory that they copy, glob, or join to a variable.
The scan follows shared test helpers, including helpers that load other helpers, to the tests that load them.
It does not follow a test through one `bin/` script to another `bin/` script or file, because that would select nearly every test.
A test that builds the name of a `bin/` or `tests/` file from a variable is selected only if it also names the file literally.
The map entries cover the known cases, and the nightly full run covers the rest.
Changes to the files that set up a behavior lane force a full run: `.github/workflows/`, `.github/ci-npm/`, the `bin/fm-install-*` installers, `bin/fm-lint.sh` and `bin/fm-lint-workflows.sh` (which own the installed linter versions), `bin/fm-herdr-ci-cleanup.sh`, and `bin/fm-hc-ci-cleanup.sh`.
So do changes to `bin/fm-test-run.sh` (including the change map), `bin/fm-test-isolation-proof.sh`, `bin/fm-timeout-lib.sh`, `tests/fm-test-ci-timings.tsv`, `tests/lib.sh`, `tests/fixtures.sh`, or `tests/git-config-helpers.sh`.

The serial matrix uses first-fit decreasing packing with the same 15-minute target, default hint and singleton exception as the [full layout](#portable-serial-ci-shards).
Only occupied shards start, and each runs one script at a time.
Small proven-isolated selections share one parallel job, while selections above the target use the existing two-way split.
The Herdr and hc jobs run only when their families have selected members.
The hc family also runs in the portable inventory, so the verdict counts distinct test files once.
The aggregate checks timing evidence for every planned lane and matches affected files to their exact lists.
The `Full suite` verdict requires verified evidence and successful selected jobs, and reports the scope and distinct file count.

The nightly full run uses the default branch at 10:00 UTC (02:00 or 03:00 Pacific) when the switch is on.
This workflow sends no alert when the nightly run fails; the operating home that enables the switch must watch the result.
Manual dispatch always runs the full layout.
Neither trigger uses the push skip, and both respect the macOS skip.
Main pushes retain their existing full-run policy.

## Verification inputs

Balance hints come from successful Ubuntu CI samples, not from local runs.
The concurrent isolation proof in [fm-test-isolation-proof.md](fm-test-isolation-proof.md) establishes concurrency safety, not serial CI duration.
Local timings are not interchangeable with CI timings: platform and machine load can affect each script differently and change their relative weights.

The December 3 upstream refresh records the median successful `duration_ms` per `tests/*.test.sh` across green main CI runs [47097184207](https://github.com/kunchenguid/firstmate/actions/runs/47097184207), [47088910373](https://github.com/kunchenguid/firstmate/actions/runs/47088910373), [47083511760](https://github.com/kunchenguid/firstmate/actions/runs/47083511760), [46952505319](https://github.com/kunchenguid/firstmate/actions/runs/46952505319), [46917905059](https://github.com/kunchenguid/firstmate/actions/runs/46917905059), [46836205214](https://github.com/kunchenguid/firstmate/actions/runs/46836205214), and [46804713521](https://github.com/kunchenguid/firstmate/actions/runs/46804713521), refreshed 2026-12-03.
Each script contributes one successful sample per run.
Failed or cancelled scripts are ignored, so a timeout does not become a packing weight.
The median is a packing weight, not an upper bound on future durations.
The fork keeps its prior hints wherever they exceed the corresponding refresh values, including the split watcher and hold suites and the host-split estimates, and keeps fork-only hints.
The unsplit host suite reached 29m34s in [fork run 39644788352](https://github.com/rub-a-dub-dub/firstmate/actions/runs/39644788352), which is why the fork keeps the larger serial tripwire pending loaded CI measurements.
A passing coverage guard does not establish a healthy job duration; refresh the table from uploaded timing artifacts when a member grows or the lane gains scripts.

The native-Windows-only `tests/fm-pi-windows-shell-invocation.test.sh` is skipped by the portable CI shards, and the table records that Ubuntu skip duration.
Measure a real Windows duration through the focused Git Bash runner rather than a portable skip.

A timed-out shard may upload no artifact, so a complete green run is what keeps the slowest scripts measured in the shard that needs them most.

The new `tests/fm-ask-freshness.test.sh` serial hint is provisionally 1000 ms, above the slowest of five successful local macOS arm64 `bin/fm-test-run.sh` samples (613-635 ms) on 2026-11-13, until the next CI refresh replaces it with an Ubuntu timing-artifact median.
The 2026-12-02 `tests/fm-abacusai-harness.test.sh` serial hint of 15000 ms is provisional pending a Linux CI measurement, lowered so the suite packs into the fork's twenty serial shards; local runs took about 35000 ms on Linux arm64 and up to 46979 ms on macOS arm64.
The 2026-11-30 `tests/fm-abacusai-signals-live-e2e.test.sh` hint of 345 ms is the slowest of three skipped opt-in runs (328-345 ms) on a macOS arm64 host.
Replace both with Ubuntu timing-artifact maxima at the next CI refresh; this is not whole-shard CI timing evidence.
The 2026-12-30 `tests/fm-screen.test.sh` hint of 21000 ms is provisional, above the slowest of three successful local macOS arm64 `bin/fm-test-run.sh` samples (19919-20835 ms), until the next CI refresh replaces it with an Ubuntu timing-artifact median.
The 2026-12-31 `tests/fm-routines.test.sh` hint of 15000 ms is provisional in the same way, above the slowest of three successful local macOS arm64 samples (13497-14165 ms).
The 2027-01-01 `tests/fm-skydive-promises.test.sh` hint of 1000 ms is provisional in the same way, above the slowest of three successful local macOS arm64 samples (423-427 ms).
The 2027-01-01 `tests/fm-ci-watch.test.sh` and `tests/fm-rework-watch.test.sh` hints of 12000 ms and 10000 ms are provisional in the same way, above local macOS arm64 runs of about 8600 ms and 7200 ms.
The 2027-01-01 `tests/fm-slack-control.test.sh` hint of 5493 ms is the median of three Ubuntu samples (5071-5613 ms) from green fork main runs 52497906545, 52727824965, and 53123627845.
The 2026-12-18 hints for `tests/fm-contributions-reraise.test.sh`, `tests/fm-progress-sweep.test.sh`, `tests/fm-spawn-shell-history-ignorespace.test.sh`, `tests/fm-watch-doorbell.test.sh`, and `tests/fm-watch-fast-wake.test.sh` are each the median of three successful Ubuntu timing-artifact samples from green main CI runs [50048311598](https://github.com/kunchenguid/firstmate/actions/runs/50048311598), [50086963893](https://github.com/kunchenguid/firstmate/actions/runs/50086963893), and [50136106727](https://github.com/kunchenguid/firstmate/actions/runs/50136106727), measured after the December 3 refresh rather than in it.

## Parallel lanes

The two parallel lanes use longest-processing-time assignment over the committed hints.
CI runs each lane with `--jobs 2`, so wall time tracks the longest member rather than the sequential sum.
[`tests/fm-pi-primary-types.test.sh`](../tests/fm-pi-primary-types.test.sh) owns its typecheck dependencies independently of the lane's installed Pi runtime; both parallel jobs install the Pi package and fail on that gate skip so a packed move cannot silently skip it.
Read the derived packing estimates with `bin/fm-test-run.sh --check-coverage`; its header and `--help` own the output fields and the selection-specific `--list-scheduled` weight rules.
The largest individual hint sets a lower bound on the estimated duration of any split, regardless of how evenly the remaining work is assigned.
The CI cap follows the four-tier timeout policy in [Timeouts](#timeouts) below.

[`tests/fm-test-run.test.sh`](../tests/fm-test-run.test.sh), in `test_portable_parallel_lanes_stay_duration_balanced`, requires every parallel member to have a hint and the lane sums to differ by no more than five percent of the larger sum.
Its scheduling regressions also check stored parallel lane order and preserve committed-weight scheduling for other selections.
These checks do not detect a script outgrowing an existing hint or establish measured job headroom.
Refresh `tests/fm-test-ci-timings.tsv` whenever the parallel set gains scripts or a member grows materially.

## Portable serial remainder

`portable-serial` includes every `tests/*.test.sh` that is neither proven-isolated nor `real-herdr-gated`.
It keeps watcher, lock, AFK, real tmux, daemon, secondmate lifecycle, bootstrap, the `live-harness-optin` family, GUI-backend, and other unproven work serial.
Membership is derived rather than enumerated, so a newly added test lands here by default.

## Portable serial CI shards

`portable-serial-<k>of<n>` splits the remainder across `n` separate CI runners.
Each shard is still strictly serial in itself, and separate runners mean no two of these stateful scripts ever share a machine, so the split needs no concurrency isolation proof.

`bin/fm-test-run.sh` owns `n` (currently 20) and refuses any lane whose `of<n>` disagrees with it.
The runner's CI plan supplies the shard matrix to `.github/workflows/ci.yml`, so the workflow carries no shard count of its own.
Full runs still pass `strategy.job-total` as `n`, so a matrix that disagrees with the runner fails the lane loudly instead of leaving part of the required suite unrun.

Assignment is longest-processing-time bin packing over the committed duration hints.
A script with no hint gets the conservative `PORTABLE_SERIAL_DEFAULT_WEIGHT_MS` default.
Hints only affect balance: the coverage guard keeps the partition complete and disjoint whatever they say, so a stale hint costs a slower shard rather than lost coverage.
The packing target is 15 minutes (`serial_budget_ms=900000`).
`--check-coverage` refuses a modeled multi-script shard above that target.
An indivisible suite may occupy a shard alone above 15 minutes, up to the 35-minute hard ceiling reported as `serial_hard_budget_ms`.
`bin/fm-test-run.sh --check-coverage` reports the unmeasured share as `serial_unhinted=` and refuses past `PORTABLE_SERIAL_MAX_UNHINTED_PERCENT`.

`bin/fm-test-run.sh` owns the per-shard packing, so its `--check-coverage` output is the current account of lane size and coverage rather than a copied inventory.
[`tests/fm-test-run.test.sh`](../tests/fm-test-run.test.sh), in `test_portable_serial_packing_budget_boundary`, verifies acceptance at the target, the singleton ceiling, and refusal of a multi-script overflow through the executable runner.
`tests/fm-ci-workflow.test.sh` compares the parsed CI matrix to the executable runner lanes, and the runner rejects parallel `--jobs` on a serial lane even when that shard has only one member.

## Coverage guard

`bin/fm-test-run.sh --check-coverage` verifies that both parallel lanes partition the proven-isolated set.
It also verifies that the parallel lanes, portable serial lane, and real-Herdr family are disjoint and cover every `tests/*.test.sh` script.
It separately verifies that the portable serial CI shards are non-empty, disjoint, and together equal the portable serial lane.
Its hint-coverage and modeled-budget checks are described in [Portable serial CI shards](#portable-serial-ci-shards); neither replaces inspection of actual CI timing artifacts.

## Timing artifacts

Portable shards, each portable serial shard, and the Herdr and hc lanes upload runner-generated timing JSON.
`bin/fm-test-run.sh --aggregate-json` creates the combined summary artifact.
The timing-aggregate job then runs `bin/fm-ci-budget-warn.sh`, which emits a GitHub warning annotation (never a failure) when any lane or lint partition's measured command time is at or above 20 minutes.
`.github/workflows/ci.yml` owns the exact artifact names and aggregation wiring.

## Lint partitions and end-to-end latency

`bin/fm-lint.sh` owns four canonical CI partitions.
Each partition attempts full source-aware ShellCheck analysis and runs workflow validation and backend-purity checks.
Pull requests pass `--changed` so only the canonical-set files changed since the merge-base are analyzed, still with `--external-sources` and full dataflow.
A change to lint definition files (`bin/fm-lint.sh`, `bin/fm-lint-workflows.sh`, the pinned installers, or `bin/fm-timeout-lib.sh`), including a delete or rename of any of those paths, upgrades that PR to the full canonical set.
A change to a file that another canonical script sources, found from `# shellcheck source=` directives rather than a hand list, also upgrades to the full set so an unchanged consumer cannot hide a new ShellCheck finding from the PR and then fail the full gate on main.
A delete or rename of that helper counts, including the old path of a rename.
Local branch lint with a merge-base always checks only changed canonical files, without looking for either upgrade, and prints a fixed note that GitHub Lint may run the full set.
Every other CI run keeps the full canonical gate.
CI caches the pinned ShellCheck and actionlint binaries and skips the download when the pin is already present.
`FM_LINT_JOBS=1` stays in force because a second concurrent ShellCheck process does not fit the hosted runner's memory envelope.

CI requires its per-root bounds, so an unenforceable deadline or address-space limit refuses lint rather than running uncapped; the script header owns the envelope, per-root execution contract, and memory fallback.
Its `--list-files` interface exposes partition membership; `tests/fm-lint.test.sh` verifies complete/disjoint executed roots, `--changed` source-aware analysis, definition-file upgrades, and fallback reporting.
The workflow uploads each partition's quiet telemetry plus its per-root lifecycle sidecar to distinguish analysis cost, memory use, and host contention.

The packing target is a complete green run under fifteen minutes including start delay.
One indivisible serial suite (`tests/fm-remote-secondmate-lifecycle-e2e.test.sh`) currently measures above that target on its own; it occupies a singleton shard rather than raising the job timeout. It is one sequential fixture lifecycle, not independently invocable cases, so splitting it would re-run provision/seed/launch per file and change how the lifecycle is asserted.
Job timeouts remain hang tripwires under the policy in [Timeouts](#timeouts) below; they are not the desired healthy duration.
The full layout uses twenty serial jobs, two parallel jobs with `--jobs 2`, four lint partitions, Herdr, herdr-core, plus short checks and macOS.
The workflow retains per-PR supersession and keeps each main push, nightly, and manual run, without changing the compliance workflow's event semantics.

## Local entry points

[CONTRIBUTING.md](../CONTRIBUTING.md) owns the local test policy and common entry points.
`bin/fm-test-run.sh --help` owns exact lane names, selection flags, and bounded `--jobs` mechanics.

## Timeouts

CI job timeouts follow one four-tier policy, so the workflow reads as a policy rather than as a collection of per-job numbers.
Every tier is a hang tripwire with headroom above the healthy duration, never a packing estimate or a runtime target.
A lane that reaches its tier bound needs investigation and a distribution or runtime fix, not a larger timeout to fit the same work.
The one exception is a lane whose floor was a single script already above its tier: it earns its own tier bound, and keeps it after that script is split only until loaded CI runs measure the split lane.

| Tier | Jobs | Bound | Rationale |
|---|---|---|---|
| Fast | coverage guard, repo invariants, timing aggregate, Full suite verdict | 5 minutes | Seconds-long local work, so the tripwire normally only catches a hung runner. Affected-test selection in the coverage guard grows with the number of changed files; a timeout there fails the run rather than falling back to the full layout. |
| Normal | lint partitions, portable parallel shards, macOS stock Bash | 30 minutes, one value shared by every job in the tier | One shared hang tripwire keeps every ordinary test and lint lane on the same policy instead of allowing per-lane packing estimates or one-off caps to set the bound. |
| Serial shard | portable serial shards | 45 minutes | The then-whole supervision-host suite alone ran 29m34s of the former 30-minute cap; it is now four members, so these shards keep a tripwire above the normal tier only until loaded CI runs measure the split lane. |
| Heavy | Herdr and herdr-core | family-run step 20 minutes under a 75-minute job-level last-resort backstop | Healthy runs finish in about 7-10 minutes, so the step tripwire fails a wedged suite while the `always()` cleanup and timing upload still run, and the job cap only catches a hang outside that step. |

[`.github/workflows/ci.yml`](../.github/workflows/ci.yml) holds the executable values and names each job's tier beside its `timeout-minutes`.
[`tests/fm-ci-workflow.test.sh`](../tests/fm-ci-workflow.test.sh) holds the policy against the parsed workflow: every job belongs to exactly one tier, the workflow carries exactly four distinct job-level values, the fast tier stays within 5-10 minutes, the normal jobs share one 30-minute budget, the serial shards share one 45-minute tripwire that leaves ten minutes above the runner's reported `serial_hard_budget_ms`, and the Herdr family-run step is the 20-minute tripwire below its job backstop with an `always()` teardown after it.
A passing coverage guard does not establish a healthy job duration; refresh the healthy figures above from the lanes' uploaded timing artifacts.
