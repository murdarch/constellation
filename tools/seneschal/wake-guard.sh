#!/bin/sh
# wake-guard.sh <seat> — the forced command behind a Seneschal's key.
#
# Install in the SEAT's ~/.ssh/authorized_keys as one line:
#
#   command="/home/<seat-user>/seats/<seat>/tools/seneschal/wake-guard.sh <seat>",restrict ssh-ed25519 AAAA...placeholder... seneschal-wake-<seat>
#
# `restrict` denies pty, agent and port forwarding and X11; this script
# denies everything else. The caller never gets a shell. It gets exactly
# four verbs, matched as whole literal strings, no arguments honoured:
#
#   wake     start the seat's detached session if none exists (seat-attach -n)
#   nudge    deliver ONE attributed line into the live session (message on
#            stdin), then verify it arrived; see "Nudge endpoint" below
#   report   print seat-report.sh's one read-only status line
#   release  run bedtime-release.sh: retire the session's context, but only
#            if the seat itself asked for it with a valid bedtime sentinel
#
# Every other command string, including an empty one (interactive login),
# is refused with exit 127 and nothing is executed.
#
# Nudge endpoint. Keystrokes typed into an agent's terminal are not a safe
# generic RPC, so the boundary is enforced HERE, where the terminal is, not
# in whichever client happens to hold the key:
#   - the message is read from stdin, at most NUDGE_MAX_BYTES (2000)
#   - it is refused if it is empty, begins with "/" or "!" (harness
#     commands and shell escapes), or contains any control byte: CR, LF,
#     ESC, NUL, or anything else below 0x20 or equal to 0x7f. One line, text only.
#   - it is written as one framed line "[Seneschal nudge <HH:MMZ> <token>] <message>"
#     followed, after a beat, by a separate CR (one write with the CR is
#     treated as a paste and never submits)
#   - <token> is 8 random hex digits minted here and printed in the verdict
#   - VERIFIED means the seat's CURRENT transcript gained, after the
#     injection, a USER record whose text begins with that exact frame and
#     token (nudge-verify.py), within NUDGE_VERIFY_SEC (60). The token
#     merely appearing somewhere in the file (quoted by the assistant, in a
#     tool result, in an older record) is not delivery. Transcript growth
#     without the frame, a fresh session without it, a timeout, an
#     unreadable transcript listing, or no transcript at all all yield
#     UNVERIFIED (exit 3). Transport delivery is still not proof that the
#     agent, or a human, handled the work.
# Known limit: a seat parked at an interactive prompt accepts keystrokes
# silently; such a nudge may be VERIFIED by the transcript only if the
# harness logs it, and is otherwise lost. A seat silent after a decision
# point should be presumed stuck.

set -eu

SEAT="${1:?wake-guard: seat name required}"
case "$SEAT" in
    *[!A-Za-z0-9_-]*|"") echo "wake-guard: bad seat name" >&2; exit 127 ;;
esac
SEATDIR="${SEAT_HOME:-$HOME/seats/$SEAT}"
HERE="$SEATDIR/tools/seneschal"
SOCK="$HOME/.seats/$SEAT.sock"

refuse() { echo "wake-guard: refused: $1" >&2; exit 127; }
[ -d "$HERE" ] || refuse "no seat '$SEAT' at $SEATDIR"

nudge_endpoint() {
    max="${NUDGE_MAX_BYTES:-2000}"
    verify="${NUDGE_VERIFY_SEC:-60}"
    [ -S "$SOCK" ] || { echo "nudge: verdict=OFFLINE seat=$SEAT no live socket" >&2; exit 2; }

    # Read at most max+2 bytes into a file (a shell variable would silently
    # drop NUL bytes): max for the message, one for the optional trailing
    # newline, and one more so that ANY data after that newline is seen and
    # refused rather than silently discarded.
    raw=$(mktemp); trap 'rm -f "$raw"' EXIT
    head -c $((max + 2)) > "$raw"
    # Allow exactly one trailing newline (what `echo msg |` produces).
    if [ "$(tail -c 1 "$raw" | od -An -c | tr -d ' ')" = '\n' ]; then
        head -c $(( $(wc -c < "$raw") - 1 )) "$raw" > "$raw.t" && mv -f "$raw.t" "$raw"
    fi
    raw_len=$(wc -c < "$raw")
    [ "$raw_len" -gt 0 ] || refuse "empty nudge"
    [ "$raw_len" -le "$max" ] || refuse "nudge longer than $max bytes"
    # Any remaining control byte (0x00-0x1f, 0x7f) is refused: CR, LF, ESC,
    # NUL and friends, so no second line, no terminal control sequence and
    # no harness command can ride along. One line of text, nothing else.
    clean_len=$(LC_ALL=C tr -d '\000-\037\177' < "$raw" | wc -c)
    [ "$clean_len" -eq "$raw_len" ] || refuse "control byte in nudge"
    msg=$(cat "$raw")
    case "$msg" in
        /*|!*|" "*|"	"*) refuse "nudge must be plain text (no leading /, !, or whitespace)" ;;
    esac

    token=$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')
    stamp=$(date -u +%H:%MZ)
    before=$("$HERE/current-transcript.sh" "$SEAT" 2>/dev/null || true)
    # Only records appended after this point can be the delivered frame.
    before_size=0; [ -n "$before" ] && [ -f "$before" ] && before_size=$(wc -c < "$before")

    printf '%s' "[Seneschal nudge $stamp $token] $msg" | dtach -p "$SOCK"
    sleep 1
    printf '\r' | dtach -p "$SOCK"
    echo "nudge: injected seat=$SEAT token=$token"

    deadline=$(( $(date +%s) + verify )); retried=""; ambiguous=""
    while :; do
        cur=$("$HERE/current-transcript.sh" "$SEAT" 2>/dev/null) || { cur=""; ambiguous=1; }
        if [ -n "$cur" ] && [ -f "$cur" ]; then
            offset=0; [ "$cur" = "$before" ] && offset=$before_size
            if python3 -I "$HERE/nudge-verify.py" "$cur" "$offset" "$token"; then
                gen=$("$HERE/generation-id.sh" "$cur")
                echo "nudge: verdict=VERIFIED seat=$SEAT token=$token generation=$gen"
                exit 0
            fi
        fi
        now=$(date +%s)
        # Halfway through the window, send one more CR: the text may be
        # sitting unsubmitted in the prompt (paste detection).
        if [ -z "$retried" ] && [ $(( deadline - now )) -le $(( verify / 2 )) ]; then
            printf '\r' | dtach -p "$SOCK"; retried=1
        fi
        [ "$now" -lt "$deadline" ] || break
        sleep 2
    done
    reason="framed line not seen as user input in current transcript"
    [ -n "$cur" ] || reason="no transcript to read"
    [ -z "$ambiguous" ] || reason="transcript listing ambiguous (current-transcript.sh exit 2)"
    [ -z "$cur" ] || [ "$cur" = "$before" ] || reason="session rotated (${before:-none} -> $cur) without the message"
    echo "nudge: verdict=UNVERIFIED seat=$SEAT token=$token $reason after ${verify}s" >&2
    exit 3
}

case "${SSH_ORIGINAL_COMMAND:-}" in
    wake)    exec "$SEATDIR/tools/seat-attach.sh" -n "$SEAT" ;;
    nudge)   nudge_endpoint ;;
    report)  exec "$HERE/seat-report.sh" "$SEAT" ;;
    release) exec "$HERE/bedtime-release.sh" "$SEAT" ;;
    "")      refuse "interactive session (this key only wakes, nudges, reports, releases)" ;;
    *)       refuse "not a permitted operation" ;;
esac
