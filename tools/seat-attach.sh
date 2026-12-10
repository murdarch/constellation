#!/bin/sh
# seat-attach.sh — create or attach a seat's persistent terminal session.
#
# A seat's session lives in a dtach socket at ~/.seats/<seat>.sock so it
# survives your SSH connection dropping, and so a Seneschal can wake it or
# type into it later without a human terminal attached. `script` interposes
# a pty (Claude Code falls back to non-interactive mode when stdout is a
# pipe) and keeps a plain log of everything that scrolled past.
#
# Usage:  tools/seat-attach.sh [-n] [seat-name] [command...]
#   seat-name   defaults to $SEAT, then to the name of this clone's directory
#   command     defaults to `claude`; interactive attaches leave you in a
#               login shell after the harness exits
#   -n          create detached and return (unattended start, e.g. a
#               Seneschal wake over ssh). No-op if the socket already exists.
# Detach from an attached session with Ctrl-\ .
# Inject text by hand:  printf 'hello\r' | dtach -p ~/.seats/<seat>.sock

set -eu

DETACHED=0
if [ "${1:-}" = "-n" ]; then DETACHED=1; shift; fi

SEATDIR="$(cd "$(dirname "$0")/.." && pwd)"
SEAT="${1:-${SEAT:-$(basename "$SEATDIR")}}"
[ $# -gt 0 ] && shift

if [ $# -gt 0 ] && [ -n "$*" ]; then
    CMD="$*"
elif [ "$DETACHED" = 1 ]; then
    CMD="claude"
else
    CMD="claude; exec bash -l"
fi
cd "$SEATDIR"

SOCKDIR="$HOME/.seats"
LOGDIR="$HOME/logs"
mkdir -p "$SOCKDIR" "$LOGDIR"
chmod 700 "$SOCKDIR"

if [ "$DETACHED" = 1 ]; then
    if [ -S "$SOCKDIR/$SEAT.sock" ]; then
        echo "seat-attach: $SEAT socket already exists, not starting" >&2
        exit 0
    fi
    dtach -n "$SOCKDIR/$SEAT.sock" \
        script -qfc "bash -lc '$CMD'" -a "$LOGDIR/$SEAT.log"
    echo "seat-attach: started $SEAT detached ($SOCKDIR/$SEAT.sock)"
    exit 0
fi

# bash -l so the command resolves even when nothing has sourced the
# profile yet (e.g. invoked as "ssh host tools/seat-attach.sh").
exec dtach -A "$SOCKDIR/$SEAT.sock" -r winch \
    script -qfc "bash -lc '$CMD'" -a "$LOGDIR/$SEAT.log"
