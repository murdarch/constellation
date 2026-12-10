#!/bin/sh
# nudge.sh — the Seneschal's client for the four guarded verbs.
#
# Usage:
#   nudge.sh <seat> report
#   nudge.sh <seat> --wake [message...]    start the session if needed, then nudge
#   nudge.sh <seat> <message...>           deliver one attributed line, verify
#   nudge.sh <seat> --release              retire a consenting seat's context
#
# Where the seat lives is read from ~/.config/seneschal/targets, one line per
# seat:   <seat> <ssh-destination> <path-to-private-key>
# A seat with no line, or whose socket exists on THIS host, is driven
# locally through the same guard code path (wake-guard.sh with the verb in
# SSH_ORIGINAL_COMMAND), so local and remote behave identically. The guard
# is the endpoint that frames, refuses and verifies; this client only
# carries the message and relays the verdict.
#
# Exit codes (the guard's, passed through):
#   0  VERIFIED (token seen in the seat's current transcript) / STARTED / report printed
#   2  OFFLINE: no live socket (use --wake)
#   3  UNVERIFIED: injected but the token never appeared; the ring stays pending
#   127 refused by the guard (bad verb, bad message)
# VERIFIED is a transport fact. It says the line reached that session, not
# that anyone acted on it.

set -eu

SEAT="${1:?usage: nudge.sh <seat> report | --wake [msg] | --release | <msg...>}"; shift
TARGETS="${SENESCHAL_TARGETS:-$HOME/.config/seneschal/targets}"
SOCK="$HOME/.seats/$SEAT.sock"
GUARD_LOCAL="${SEAT_HOME:-$HOME/seats/$SEAT}/tools/seneschal/wake-guard.sh"
BOOT_SEC="${NUDGE_BOOT_SEC:-90}"

DEST=""; KEY=""
if [ -r "$TARGETS" ]; then
    line=$(awk -v s="$SEAT" '$1==s {print; exit}' "$TARGETS")
    [ -z "$line" ] || { DEST=$(printf '%s' "$line" | awk '{print $2}'); KEY=$(printf '%s' "$line" | awk '{print $3}'); }
fi
REMOTE=""
[ -n "$DEST" ] && [ ! -S "$SOCK" ] && REMOTE=1

# verb <verb>  — stdin passes through; stdout/stderr/exit code are the guard's
verb() {
    if [ -n "$REMOTE" ]; then
        ssh -i "$KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10 "$DEST" "$1"
    else
        [ -x "$GUARD_LOCAL" ] || { echo "nudge: no local guard at $GUARD_LOCAL and no remote target for $SEAT" >&2; exit 1; }
        SSH_ORIGINAL_COMMAND="$1" "$GUARD_LOCAL" "$SEAT"
    fi
}
field() { printf '%s' "$1" | tr ' ' '\n' | sed -n "s/^$2=//p" | sed -n 1p; }

# Client-side courtesy only: the guard enforces this too, on every path.
client_check() {
    case "$1" in
        ""|/*|!*) echo "nudge: refusing to send '$1': messages are plain text, not commands" >&2; exit 127 ;;
    esac
}

case "${1:-}" in
    report)   verb report; exit $? ;;
    --release) verb release </dev/null; exit $? ;;
    --wake)
        shift; MSG="$*"
        rep=$(verb report </dev/null 2>/dev/null || true)
        if [ "$(field "$rep" socket)" = yes ]; then
            echo "nudge: $SEAT socket exists"
            [ -n "$MSG" ] || { echo "nudge: verdict=NOOP seat=$SEAT socket existed and no message given" >&2; exit 3; }
        else
            verb wake </dev/null || { echo "nudge: verdict=FAILED seat=$SEAT could not start session" >&2; exit 1; }
            echo "nudge: started detached session for $SEAT"
            [ -n "$MSG" ] || { echo "nudge: verdict=STARTED seat=$SEAT (no message; the seat's wake skill supplies direction)"; exit 0; }
            # Let the harness reach its prompt before typing at it: wait for a
            # transcript to appear, up to BOOT_SEC.
            deadline=$(( $(date +%s) + BOOT_SEC ))
            while [ "$(date +%s)" -lt "$deadline" ]; do
                rep=$(verb report </dev/null 2>/dev/null || true)
                [ "$(field "$rep" generation)" != - ] && [ -n "$(field "$rep" generation)" ] && break
                sleep 5
            done
            sleep 5
        fi
        client_check "$MSG"
        printf '%s\n' "$MSG" | verb nudge
        ;;
    *)
        MSG="$*"; client_check "$MSG"
        printf '%s\n' "$MSG" | verb nudge
        ;;
esac
