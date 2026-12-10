#!/bin/sh
# seat-report.sh <seat> — one read-only status line for a seat.
#
# Reached locally, or remotely through wake-guard's "report" verb (the
# guard supplies the seat name; nothing a remote caller appends is read).
# Prints one space-separated key=value line and touches nothing:
#
#   seat=<s> socket=<yes|no> idle_min=<n|-> transcript_bytes=<n|-> depth=<band|->
#   generation=<token|-> bedtime=<yes|no> bedtime_sha=<sha|-> bedtime_age_s=<n|->
#
#   idle_min          minutes since the seat's terminal log last changed
#   transcript_bytes  size of the CURRENT session transcript (a proxy for
#                     how deep the context is; Claude Code rotates the file
#                     per session, so whole-file size is the live context)
#   depth             shallow (<1 MiB), medium (<10 MiB), deep
#   generation        current transcript's generation token (see
#                     generation-id.sh); a Seneschal compares it before and
#                     after a release to observe the session actually rotated
#   bedtime*          the seat's bedtime sentinel, if it has asked to be
#                     released: line-1 commit SHA and age in seconds
#
# A seat that is "socket=yes idle_min=0" can still be stuck at an
# interactive prompt nobody can see. This line is evidence, not a verdict.

set -eu

SEAT="${1:?seat-report: seat name required}"
HERE="$(cd "$(dirname "$0")" && pwd)"

SOCK="$HOME/.seats/$SEAT.sock"
LOG="$HOME/logs/$SEAT.log"
BED="$HOME/.seats/$SEAT.bedtime"

socket=no; [ -S "$SOCK" ] && socket=yes

idle=-
[ -f "$LOG" ] && idle=$(( ( $(date +%s) - $(stat -c %Y "$LOG") ) / 60 ))

tbytes=-; depth=-; gen=-
tr_file=$("$HERE/current-transcript.sh" "$SEAT" 2>/dev/null || true)
if [ -n "$tr_file" ] && [ -f "$tr_file" ]; then
    tbytes=$(stat -c %s "$tr_file")
    gen=$("$HERE/generation-id.sh" "$tr_file")
    if   [ "$tbytes" -lt 1048576 ];  then depth=shallow
    elif [ "$tbytes" -lt 10485760 ]; then depth=medium
    else depth=deep; fi
fi

bedtime=no; bed_sha=-; bed_age=-
if [ -f "$BED" ]; then
    bedtime=yes
    bed_sha=$(sed -n 1p "$BED" | tr -cd '0-9a-f')
    [ -n "$bed_sha" ] || bed_sha=-
    bed_age=$(( $(date +%s) - $(stat -c %Y "$BED") ))
fi

printf 'seat=%s socket=%s idle_min=%s transcript_bytes=%s depth=%s generation=%s bedtime=%s bedtime_sha=%s bedtime_age_s=%s\n' \
    "$SEAT" "$socket" "$idle" "$tbytes" "$depth" "$gen" "$bedtime" "$bed_sha" "$bed_age"
