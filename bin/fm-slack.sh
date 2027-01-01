#!/usr/bin/env bash
# Operate the primary home's Slack bridge. See --help for the command surface.
# An absent config/slack-bridge.enabled means off. Each attended enable
# publishes a new integer in state/slack/generation before publishing the
# marker, so previously saved messages cannot cross an enable boundary.
# Pairing writes only non-secret IDs to config/slack-bridge.env. Credentials
# live in the macOS Keychain service firstmate-slack, accounts app-token and
# bot-token. Disable unlinks the marker before attempting listener retirement.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:-$(cd "$SCRIPT_DIR/.." && pwd -P)}"
export FM_HOME
MARKER="$FM_HOME/config/slack-bridge.enabled"

# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh" || exit 1

usage() {
  cat <<'EOF'
Usage: fm-slack.sh enable|disable|pair|status
       fm-slack.sh unanswered
       fm-slack.sh read <n>
       fm-slack.sh show <n>
       fm-slack.sh post reply <n> [--covers <m>[,<k>...]] [--notice] [--suggest-reply <text>]...
       fm-slack.sh post update task:<id>|decision:<id> [--from <n>] [--suggest-reply <text>]...
       fm-slack.sh ask open <hold|review|decision|credential|blocker>:<occurrence>
                            (--slack-thread <root-ts> [--already-posted] | --top-level)
       fm-slack.sh ask close <hold|review|decision|credential|blocker>:<occurrence>
       fm-slack.sh ask retire <hold|review|decision|credential|blocker>:<occurrence> <YYYY-MM-DD>
                              [--title <text>]
       fm-slack.sh react <n> eyes|check|warning
       fm-slack.sh mirror on|off
Unanswered lists retained owner DMs with no confirmed reply or check.
Show reprints a collected DM's record and changes no bridge state.
Post and ask-open text is read from standard input.
--covers groups collected messages by thread and posts one linked copy per thread.
When a post proposes an exact reply, attach that wording with --suggest-reply
<text> (one line, up to 75 characters, at most 25 buttons per post) and keep it
typed in the message too. Cross-thread copies offer buttons in the primary thread.
A saved click replaces all options with the selected reply; collecting it adds a
checked acknowledgement, and a refusal restores the options.
Use --confirm-reply <text> instead when sending that wording would move money,
including a review approval that releases a payment; merges and ordinary review
approvals stay one click.
Pair and enable require confirmation at the controlling terminal.
EOF
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  '') usage >&2; exit 2 ;;
esac
refuse_home() {
  echo "fm-slack: Slack is available only in the primary home" >&2
  exit 1
}
for identity in "$FM_HOME/.fm-secondmate-home" "$FM_HOME/.fm-secondmate-parent"; do
  if [ -e "$identity" ] || [ -L "$identity" ]; then
    refuse_home
  fi
done
fm_primary_root_matches "$FM_HOME" || refuse_home

case "$1" in
  enable|disable|pair|status)
    [ "$#" -eq 1 ] || { usage >&2; exit 2; }
    if [ "$1" = disable ]; then
      rm -f -- "$MARKER" || { echo "fm-slack: could not remove the enable marker" >&2; exit 1; }
    fi
    exec python3 -B "$SCRIPT_DIR/fm-slack-control.py" "$1"
    ;;
  read|show|unanswered) exec python3 -B "$SCRIPT_DIR/fm-slack-listen.py" "$@" ;;
  skydive) shift; exec python3 -B "$SCRIPT_DIR/fm-skydive.py" "$@" ;;
  post|react|mirror|ask|slash-root|skydive-box|skydive-stop|picture|picture-last|picture-access) exec python3 -B "$SCRIPT_DIR/fm-slack-post.py" "$@" ;;
  *) usage >&2; exit 2 ;;
esac
