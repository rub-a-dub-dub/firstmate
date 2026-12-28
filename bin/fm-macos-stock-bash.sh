#!/bin/bash
# Run from a checkout root with RUNNER_TEMP set and npm and jq on PATH.
# The caller supplies the npm prefix. CI and fm-pr-macos.sh share this job.
set -eu
case "$BASH_VERSION" in
  3.2.57*) ;;
  *) echo "::error::expected stock macOS Bash 3.2.57, got $BASH_VERSION"; exit 1 ;;
esac
/bin/bash --version | head -1
command -v jq >/dev/null || { echo "::error::jq is required"; exit 1; }

shell_inventory="$RUNNER_TEMP/fm-shell-inventory"
bin/fm-lint.sh --list-files > "$shell_inventory"
parse_fail=0
while IFS= read -r f; do
  /bin/bash -n "$f" || { echo "::error::stock macOS Bash 3.2 failed to parse $f"; parse_fail=1; }
done < "$shell_inventory"
[ "$parse_fail" -eq 0 ] || { echo "::error::stock macOS Bash 3.2 parse sweep failed"; exit 1; }

command -v npm >/dev/null || { echo "::error::npm is required to install tasks-axi"; exit 1; }
npm install -g tasks-axi@0.2.6 >/dev/null
PATH="$(npm prefix -g)/bin:$PATH"
export PATH
command -v tasks-axi >/dev/null || { echo "::error::tasks-axi is required for the stock Bash regressions"; exit 1; }

# Each suite declares its own TAP plan; the helper fails an early
# exit 0 that does not reach FM_TEST_COMPLETE or whose ok count
# disagrees with the plan. Per-suite totals live in the test files.
/bin/bash bin/fm-test-tap-verify.sh tests/fm-fleet-snapshot-view.test.sh
/bin/bash bin/fm-test-tap-verify.sh tests/fm-bearings-snapshot.test.sh

# The full public-followup suite is not a stock-bash snapshot; run only
# the empty-lock register regression under real /bin/bash 3.2.
FM_TEST_STOCK_BASH=1 /bin/bash bin/fm-test-tap-verify.sh \
  tests/fm-public-followup.test.sh

# Same shape for the watcher's churn-deferral regression: an already-
# marked churn window expands an empty array that only stock Bash
# treats as an unbound variable under set -u.
FM_TEST_STOCK_BASH=1 /bin/bash bin/fm-test-tap-verify.sh \
  tests/fm-watch-triage.test.sh

# The fork-free hot-path helpers must stay byte-identical to the
# commands they replace under stock Bash 3.2, which lacks the
# printf %(...)T clock and falls back to date.
/bin/bash bin/fm-test-tap-verify.sh tests/fm-fork-free-helpers.test.sh

FM_TEST_STOCK_BASH=1 FM_TEST_BASH=/bin/bash \
  /bin/bash bin/fm-test-tap-verify.sh tests/fm-backend.test.sh
