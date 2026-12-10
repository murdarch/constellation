#!/bin/sh
# bedtime-release.sh <seat> — retire a seat's context, but only because the
# seat asked. Reached locally or through wake-guard's "release" verb.
#
# A session cannot type /clear to itself, so a seat that has finished its
# handoff asks to be put to bed by writing a two-line sentinel at
# ~/.seats/<seat>.bedtime (the handoff skill's optional last step):
#     line 1: the SHA of the commit that touched its diary and was pushed
#     line 2: its current session's generation token (generation-id.sh)
# This script re-verifies everything at execution time and injects /clear
# only if all of it holds. Every refusal names its class, leaves the
# sentinel in place unless stated, and exits nonzero. No sentinel, no clear,
# ever.
#
#   no-sentinel        nothing requested
#   offline            no live socket to release
#   durable-handoff    line-1 SHA is not on the tip of the default branch
#                      that origin ADVERTISES RIGHT NOW (git ls-remote
#                      --symref; a cached origin/HEAD is not consulted, it
#                      goes stale when the remote's default is moved or the
#                      branch deleted), or does not touch
#                      brain/diaries/<seat>.md, or origin cannot be reached:
#                      the handoff is not durable yet, so the context is not
#                      disposable yet
#   wrong-session      line-2 token is not the seat's CURRENT transcript
#                      generation: the session the sentinel was written for
#                      is gone (cleared, relaunched) or another is newer.
#                      Releasing would clear the WRONG session. After six
#                      hours such a sentinel is orphaned and is removed
#                      without clearing (still nonzero: no clear happened),
#                      but ONLY when a current generation was positively
#                      identified and differs. If no current transcript can
#                      be chosen the sentinel is kept (see ambiguous)
#   new-input          a human spoke after the sentinel dropped (late-word-
#                      check exit 1). The sentinel is stale and removed; the
#                      seat re-drops it at the real goodnight. No clear
#   ambiguous          the transcript could not be read with confidence
#                      (current-transcript.sh exit 2, or late-word-check
#                      exit 2). Sentinel kept, no clear, never expired
#   partial            "/clear" was typed but the CR that submits it could
#                      not be written (exit 4 on that attempt). The sentinel
#                      is KEPT and a marker <sentinel>.partial naming the
#                      exact request (SHA, generation, sentinel digest) is
#                      left. Every later pass refuses with class "partial"
#                      until an operator has looked at the seat's terminal
#                      and removed the marker: nothing is ever typed into a
#                      terminal whose state is not known, and a marker from
#                      another request is never resumed as this one
#   busy               another release for this seat holds the per-seat lock
#   request-changed    the sentinel on disk was replaced while this attempt
#                      was checking the old one; nothing typed, nothing
#                      consumed; the new request is judged on its own next
#                      pass
#
# Single flight and one request. The whole transaction (checks, keystrokes,
# consumption) runs under ~/.seats/<seat>.release.lock. The sentinel is read
# once into a snapshot; the request identity is the snapshot's bytes PLUS
# the file's mtime in nanoseconds (the cutoff), so a renewed sentinel with
# identical bytes is a different request. The file on disk must still carry
# that exact identity immediately before the keystrokes and again before
# any removal; a request found replaced after the keystrokes is left in
# place for its own judgement on a later pass and the receipt says so.
#
# The late-word cutoff is the sentinel's mtime in exact nanoseconds, compared
# at millisecond resolution with the boundary rounded DOWN: a human record
# in the same millisecond as the sentinel counts as AFTER it (fail closed);
# one in an earlier millisecond of the same second is before it.
#
# On success: "/clear" then a separate CR are written to the socket, the
# sentinel is removed, and the script waits up to RELEASE_VERIFY_SEC (30)
# to OBSERVE the harness rotate to a new transcript generation. The receipt
# says which it saw:
#   RELEASED ... rotation=observed   old generation -> new generation
#   RELEASED ... rotation=unobserved keystrokes sent, no new generation yet
# Only "observed" is evidence that retirement completed; a successful write
# to the socket is not. Known limit: this is check-then-keystroke. A human
# message landing between the late-word check and the injected /clear is
# not protected against. No atomic clear is claimed.

set -eu

SEAT="${1:?bedtime-release: seat name required}"
SEATDIR="${SEAT_HOME:-$HOME/seats/$SEAT}"
HERE="$SEATDIR/tools/seneschal"
BED="$HOME/.seats/$SEAT.bedtime"
SOCK="$HOME/.seats/$SEAT.sock"
LOCK="$HOME/.seats/$SEAT.release.lock"
PARTIAL="$BED.partial"
VERIFY="${RELEASE_VERIFY_SEC:-30}"
STALE_SEC=21600

refuse() { echo "bedtime-release: REFUSED ($1) for $SEAT: $2" >&2; exit 1; }

# ---- single flight: one release transaction per seat at a time ---------------
# Every check below, the keystrokes and the consumption of the sentinel happen
# under this lock. A second caller does not wait; it refuses, and the next
# pass will see whatever the first one left (usually: no sentinel).
mkdir -p "$HOME/.seats"
exec 9>>"$LOCK"
flock -n 9 || refuse busy "another release for $SEAT is in flight (lock $LOCK)"

[ -f "$BED" ] || refuse no-sentinel "no sentinel at $BED"
[ -S "$SOCK" ] || refuse offline "no live socket"

# ---- request snapshot --------------------------------------------------------
# The sentinel is the request. Read it ONCE into a private copy and derive
# everything (SHA, generation, cutoff, digest) from that copy. Before any
# keystroke the file at the public path must still be byte-identical to the
# copy; if the seat replaced its request meanwhile, this attempt is void and
# the new request is judged on its own next time, never with this one's
# evidence.
snap=$(mktemp); ct_err=$(mktemp); trap 'rm -f "$snap" "$ct_err"' EXIT
mtime_ns() { python3 -I -c 'import os,sys; print(os.stat(sys.argv[1]).st_mtime_ns)' "$1" 2>/dev/null || echo 0; }
# Snapshot = bytes + mtime, taken together: stat, copy, stat again, and
# start over on the next pass if the file moved under us.
bed_ns=$(mtime_ns "$BED")
cp -f "$BED" "$snap"
[ "$(mtime_ns "$BED")" = "$bed_ns" ] || refuse request-changed "sentinel changed while being read; nothing done"
digest=$(sha256sum < "$snap" | cut -c1-64)
# The cutoff is bed_ns, exact nanoseconds since the epoch (compared at
# millisecond resolution by late-word-check, rounding the boundary DOWN,
# never into the future).
age=$(( $(date +%s) - bed_ns / 1000000000 ))
sha=$(sed -n 1p "$snap" | tr -cd '0-9a-f')
gen=$(sed -n 2p "$snap" | tr -cd 'A-Za-z0-9._-')
request="$sha $gen $digest $bed_ns"
same_request() { [ -f "$BED" ] && cmp -s "$BED" "$snap" && [ "$(mtime_ns "$BED")" = "$bed_ns" ]; }

# ---- partial: a previous attempt typed /clear and could not submit it ---------
# No automatic resume. The marker names the request it belongs to; whether
# it matches or not, an operator has to look at the seat's terminal: either
# press Enter on the waiting /clear (then remove the marker and the sentinel
# by hand) or clear the prompt line and remove the marker so the next pass
# can start over. Typing anything into a terminal whose state we cannot
# establish is exactly what this script exists to avoid.
if [ -f "$PARTIAL" ]; then
    if [ "$(cat "$PARTIAL")" = "$request" ]; then
        refuse partial "an earlier attempt for THIS request typed /clear but could not submit it; manual recovery: inspect the seat's terminal, then rm $PARTIAL (and $BED if you submitted it)"
    fi
    refuse partial "marker $PARTIAL belongs to a different request ($(cut -c1-60 "$PARTIAL")...) than the current sentinel; manual recovery: inspect the seat's terminal, then rm $PARTIAL"
fi

# ---- durable handoff: the diary commit is on origin -------------------------
[ ${#sha} -ge 7 ] || refuse durable-handoff "sentinel line 1 carries no commit SHA"
# Ask the remote what its default branch is NOW and where its tip is. A
# cached refs/remotes/origin/HEAD is not evidence: it survives the remote
# moving HEAD or deleting the branch.
advert=$(git -C "$SEATDIR" ls-remote --symref origin HEAD 2>/dev/null) || refuse durable-handoff "cannot reach origin to verify the handoff"
default=$(printf '%s\n' "$advert" | sed -n 's/^ref: \(refs\/heads\/[^[:space:]]*\)[[:space:]]*HEAD$/\1/p' | sed -n 1p)
tip=$(printf '%s\n' "$advert" | awk '$2=="HEAD" {print $1; exit}')
[ -n "$default" ] && [ -n "$tip" ] || refuse durable-handoff "origin advertises no default branch tip"
git -C "$SEATDIR" fetch -q origin "+$default:refs/seneschal/origin-default" 2>/dev/null || refuse durable-handoff "cannot fetch $default from origin"
[ "$(git -C "$SEATDIR" rev-parse -q --verify refs/seneschal/origin-default 2>/dev/null)" = "$tip" ] || refuse durable-handoff "fetched $default does not match the advertised tip $tip"
full=$(git -C "$SEATDIR" rev-parse -q --verify "$sha^{commit}" 2>/dev/null || true)
[ -n "$full" ] || refuse durable-handoff "commit $sha is unknown here"
git -C "$SEATDIR" merge-base --is-ancestor "$full" "$tip" 2>/dev/null ||
    refuse durable-handoff "commit $sha is not on origin's advertised default $default (diary not pushed)"
touched=$(git -C "$SEATDIR" log -1 --format=%H "$full" -- "brain/diaries/$SEAT.md" 2>/dev/null || true)
[ "$touched" = "$full" ] || refuse durable-handoff "commit $sha does not touch brain/diaries/$SEAT.md"

# ---- wrong session: the sentinel binds to the CURRENT generation ---------------
newest=$("$HERE/current-transcript.sh" "$SEAT" 2>"$ct_err") ||
    refuse ambiguous "cannot choose the current transcript (sentinel kept, not expired): $(tr '\n' ' ' < "$ct_err" | cut -c1-200)"
newest_gen=""; [ -n "$newest" ] && newest_gen=$("$HERE/generation-id.sh" "$newest")
if [ -z "$gen" ] || [ -z "$newest_gen" ] || [ "$gen" != "$newest_gen" ]; then
    # Expire only a DEMONSTRABLY orphaned sentinel: a current generation was
    # found and it is a different one. "No transcript" is not that proof.
    if [ "$age" -ge "$STALE_SEC" ] && [ -n "$newest_gen" ]; then
        same_request || refuse request-changed "sentinel was replaced during this attempt; nothing done"
        rm -f "$BED"
        echo "bedtime-release: EXPIRED stale sentinel for $SEAT (${age}s old; sentinel=${gen:-none} current=${newest_gen:-none}); removed, no clear" >&2
        exit 1
    fi
    refuse wrong-session "sentinel generation=${gen:-none} current=${newest_gen:-none} (fail closed; expires after ${STALE_SEC}s)"
fi

# ---- new input / ambiguous ----------------------------------------------------
lw_rc=0
lw_err=$(python3 -I "$HERE/late-word-check.py" "$newest" "$bed_ns" 2>&1 >/dev/null) || lw_rc=$?
case "$lw_rc" in
    0) ;;
    1) same_request || refuse request-changed "sentinel was replaced during this attempt; nothing done"
       rm -f "$BED"
       echo "bedtime-release: STALE sentinel for $SEAT (new-input: a human spoke after the sentinel); removed, no clear" >&2
       exit 1 ;;
    *) refuse ambiguous "late-word check could not read the transcript (sentinel kept): $(printf '%s' "$lw_err" | tr '\n' ' ' | cut -c1-200)" ;;
esac

# ---- release ------------------------------------------------------------------
# Last look: the request on disk must still be the one every check above
# judged. Then the keystrokes, then consume exactly that request.
same_request || refuse request-changed "sentinel was replaced during this attempt; nothing typed"
printf '%s\n' "$request" > "$PARTIAL"
printf '/clear' | dtach -p "$SOCK" || { rm -f "$PARTIAL"; refuse offline "write to socket failed; nothing cleared"; }
sleep 1
if ! printf '\r' | dtach -p "$SOCK"; then
    echo "bedtime-release: PARTIAL release for $SEAT: /clear was typed but the submitting CR could not be written; sentinel kept, marker $PARTIAL names this request; manual recovery required (see marker refusal on the next pass)" >&2
    exit 4
fi
# Consume exactly the request that was judged. If the seat wrote a new
# request while the keystrokes were going in, that one is nobody's yet:
# leave it for its own pass (it will most likely fail wrong-session).
rm -f "$PARTIAL"
if same_request; then
    rm -f "$BED"
else
    echo "bedtime-release: note: the sentinel was replaced after the keystrokes; the new request is left in place, not consumed" >&2
fi
deadline=$(( $(date +%s) + VERIFY )); rotation=unobserved; new_gen="$gen"
while [ "$(date +%s)" -lt "$deadline" ]; do
    cur=$("$HERE/current-transcript.sh" "$SEAT" 2>/dev/null || true)
    if [ -n "$cur" ]; then
        new_gen=$("$HERE/generation-id.sh" "$cur")
        [ "$new_gen" != "$gen" ] && { rotation=observed; break; }
    fi
    sleep 2
done
echo "bedtime-release: RELEASED $SEAT sha=$sha generation=$gen rotation=$rotation new_generation=$new_gen"
[ "$rotation" = observed ] || echo "bedtime-release: note: /clear was typed but no new transcript generation appeared within ${VERIFY}s; confirm by hand (report verb) before trusting this release" >&2
exit 0
