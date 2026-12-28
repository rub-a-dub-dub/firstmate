#!/usr/bin/env bash
# Usage: fm-pr-macos.sh <GitHub PR URL>
# Run the stock macOS Bash job on a trusted same-repository PR in a fresh
# temporary clone. Requires gh-axi, public HTTPS Git access, npm and jq.
# Records running, failed or passed under state/pr-macos/<host>/<owner>/<repo>/<sha>.
# A private environment keeps credentials out of the job. This is not a sandbox.
set -eu

if [ "${1:-}" = --help ] || [ "${1:-}" = -h ]; then
  sed -n '2,$ { /^#/!q; s/^# //; p; }' "$0"
  exit 0
fi

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd -P)
FM_HOME=${FM_HOME:-${FM_ROOT_OVERRIDE:-$(dirname "$SCRIPT_DIR")}}
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-pr-macos-lib.sh
. "$SCRIPT_DIR/fm-pr-macos-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

if [ "$#" -ne 1 ] || ! fm_pr_url_parse "$1" || [ "$FM_PR_PROVIDER" != github ]; then
  echo "usage: fm-pr-macos.sh <GitHub PR URL>" >&2
  exit 2
fi
fm_pr_github_host_export "$FM_PR_HOST"
# Request only a single scalar from the forge. Missing repository identities
# (including deleted forks) must never compare equal.
result=$(fm_run_timed 60 gh-axi api "/repos/$FM_PR_PATH/pulls/$FM_PR_NUMBER" --full --jq '
  {head: (if (.base.repo.id | type) == "number" and .base.repo.id == .head.repo.id
    then .head.sha else "fork" end)}')
if [ "$result" = 'head: fork' ]; then
  echo "error: refusing fork or unknown head repository for $FM_PR_URL" >&2
  exit 1
fi
head=${result#head: }
if [ "$result" != "head: $head" ] || ! fm_pr_head_valid "$head"; then
  echo "error: could not verify the live GitHub head for $FM_PR_URL" >&2
  exit 1
fi

umask 077
repo=$(fm_pr_macos_repo "$FM_PR_HOST" "$FM_PR_PATH")
record=$(fm_pr_macos_record "$STATE" "$repo" "$head")
mkdir -p "$(dirname "$record")"
lock="$record.running"
mkdir "$lock" || { echo "error: local macOS check already running or locked for $head" >&2; exit 1; }
scratch=
cleanup() {
  if [ -n "$scratch" ]; then rm -rf "$scratch"; fi
  rm -f "$lock/result"
  rmdir "$lock"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
publish() {
  printf '%s %s %s\n' "$1" "$repo" "$head" > "$lock/result"
  mv -f "$lock/result" "$record"
}
if [ -e "$record" ] && [ ! -f "$record" ]; then
  echo "error: invalid macOS result path $record" >&2
  exit 1
fi
publish running
scratch=$(mktemp -d /tmp/fm-pr-macos.XXXXXXXX)
mkdir "$scratch/home" "$scratch/tmp" "$scratch/clone"
git_bin=$(type -P git)
# Fetch only the approved object into a new repository. Never resolve a
# moving branch a second time or borrow objects/config from a live checkout.
# The clean Bash child expands its own positional parameters.
# shellcheck disable=SC2016
if fm_run_timed 1800 env -i \
  HOME="$scratch/home" TMPDIR="$scratch/tmp" RUNNER_TEMP="$scratch/tmp" \
  npm_config_prefix="$scratch/home/npm" GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 \
  PATH=/bin:/usr/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin \
  /bin/bash -eu -c '
    cd "$4"
    "$1" init -q
    "$1" fetch --depth=1 --no-tags "$2" "$3"
    "$1" checkout -q --detach FETCH_HEAD
    [ "$("$1" rev-parse HEAD)" = "$3" ] || exit 1
    exec /bin/bash bin/fm-macos-stock-bash.sh
  ' macos "$git_bin" "https://$repo.git" "$head" "$scratch/clone"; then
  publish passed
  printf 'passed stock macOS Bash for %s at %s\n' "$FM_PR_URL" "$head"
else
  publish failed
  echo "error: stock macOS Bash failed for $FM_PR_URL at $head" >&2
  exit 1
fi
