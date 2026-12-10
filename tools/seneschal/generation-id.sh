#!/bin/sh
# generation-id.sh <transcript-path> — the session-generation token that a
# bedtime sentinel binds itself to.
#
# Claude Code gives every session its own transcript file, so the file's
# basename identifies the session generation: a /clear or a relaunch
# produces a new basename, and a sentinel carrying the old one can never
# match the replacement session. If you adapt this kit to a harness that
# appends all sessions to one file, this script is the place to derive a
# token that actually changes per session; do not reuse the basename.

set -eu

TR="${1:?generation-id: transcript path required}"
# A seat name or a typo here would silently become a token that matches no
# session; insist on the transcript file itself.
[ -f "$TR" ] || { echo "generation-id: not a transcript file: $TR" >&2; exit 1; }
basename "$TR"
