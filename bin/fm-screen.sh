#!/usr/bin/env bash
# Take one picture of this Mac's screen, describe it, and post both to the
# paired owner's Slack DM. macOS only. fm-screen.py owns the work; run --help
# for the command surface and docs/configuration.md "Screen pictures" for setup.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:-$(cd "$SCRIPT_DIR/.." && pwd -P)}"
export FM_HOME
exec python3 -B "$SCRIPT_DIR/fm-screen.py" "$@"
