#!/usr/bin/env python3
"""late-word-check.py <transcript.jsonl> <cutoff-epoch-ns>

Exit 0 only when NO human input follows the cutoff in this Claude Code
transcript. Used by bedtime-release.sh: a seat that wrote a bedtime sentinel
and was then spoken to by a human is no longer asleep, and its context must
not be retired under the old sentinel.

Exit codes:
  0  no human message after the cutoff, and every record after the cutoff
     is of a shape this checker recognises as benign
  1  a human message after the cutoff (the sentinel is stale: refuse and
     remove it; the seat re-drops it at the real goodnight)
  2  ambiguous: the transcript could not be read with confidence (a line
     that is not JSON, a user message with no timestamp, a record after the
     cutoff whose shape this checker does not know, or one that looks like
     a session/context boundary). Ambiguity is NOT evidence that a human
     spoke, so the caller keeps the sentinel and refuses (fail closed)
     rather than deleting it; deleting on ambiguity would re-arm the nudge
     loop.

The cutoff is the sentinel's mtime in integer NANOSECONDS since the epoch
(os.stat().st_mtime_ns). Records carry millisecond timestamps, so both sides
are reduced to whole milliseconds by rounding DOWN and a record is "after"
the cutoff when its millisecond is >= the cutoff's millisecond: a human
message in the same millisecond as the sentinel counts as after it (fail
closed); one in an earlier millisecond is before it. The boundary is never
rounded into the future.

What counts as human: a "user" record whose content is not made only of
tool_result blocks and whose text does not start with a Seneschal nudge
frame ("[Seneschal nudge " / "[Seneschal wake "). A nudge queued during the
handoff lands as a user turn after the sentinel drops; counting it as a
human would void every honest sentinel and the Seneschal would nudge the
now-sentinel-less seat again, forever. A real human message after a nudge is
its own record and still trips the gate. Prefix classification is not
authentication: anyone who can type into the terminal can type the prefix.
This check is a courtesy to the seat's consent, not a security boundary.

What counts as benign after the cutoff: records of type "assistant",
"progress", "summary", "file-history-snapshot", "queue-operation", the
harness metadata types listed in BENIGN_TYPES (observed from Claude Code
2.1.340; see the note there about harness drift), and
"system" records whose subtype is not boundary-shaped. The allowlist applies
whether or not the record is dated: an undated record cannot be placed in
time, so it is judged as after the cutoff, and only a listed type passes.
Any other record after the cutoff, dated, undated, typeless or with a
timestamp of the wrong type, is unsupported evidence and makes the check
ambiguous (J1; the v8 undated exemption was withdrawn in v9, V8-1). In
particular any record whose type or subtype mentions a boundary, reset,
clear or compaction (Claude Code's compact_boundary, a reset_boundary from a
harness that appends sessions to one file) means the context this sentinel
was written for may already be gone or changed; releasing on top of it is
not what the seat consented to. The boundary test runs on EVERY record after
the cutoff before any other classification, so a "user" record that would
otherwise be exempt as automation (isMeta, tool_result-only, Seneschal
prefix) still trips it.
"""
import datetime, json, re, sys

EPOCH = datetime.datetime(1970, 1, 1, tzinfo=datetime.timezone.utc)

SENESCHAL_PREFIXES = ("[Seneschal nudge ", "[Seneschal wake ")
# Harness metadata that carries no human input. The lines after the first
# are what Claude Code 2.1.332/2.1.340 were seen writing (clean room
# 2026-12-09, F13). Two of these types appeared within one hour on one
# harness version and five more on another, so the list cannot be the only
# defence: a DATED record of a type not listed here, after the cutoff, is
# still ambiguous (J1) and the refusal names the type — inspect it, confirm
# it carries no human input, add it here. The same holds for an UNDATED
# record: no timestamp is no evidence of anything, least of all of the
# absence of human input, so an unlisted undated type is ambiguous too
# (V8-1; the v8 exemption refused this and was withdrawn).
BENIGN_TYPES = {"assistant", "progress", "summary", "file-history-snapshot",
                "queue-operation", "system",
                "data-flow-records", "api-request", "api-request-route", "api-request-blob",
                "api-request-shape", "attachment", "last-prompt", "mode", "permission-mode",
                "atis-latch", "ai-title", "tools-used", "cost-state", "derived-from",
                "bridge-session", "session-owner", "file-history-delta"}
BOUNDARY_RE = re.compile(r"boundary|reset|clear|compact", re.IGNORECASE)


def text_head(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        for block in content:
            if isinstance(block, dict) and block.get("type") == "text":
                return block.get("text") or ""
    return ""


def is_human(event):
    if event.get("type") != "user" or event.get("isMeta"):
        return False
    message = event.get("message")
    if not isinstance(message, dict):
        raise ValueError("malformed user record")
    content = message.get("content")
    if isinstance(content, list) and content and all(
            isinstance(b, dict) and b.get("type") == "tool_result" for b in content):
        return False
    return not text_head(content).startswith(SENESCHAL_PREFIXES)


def millis(value):
    """Exact whole milliseconds since the epoch for an ISO-8601 string
    (integer arithmetic on the parsed fields; no float rounding)."""
    dt = datetime.datetime.fromisoformat(value.replace("Z", "+00:00"))
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=datetime.timezone.utc)
    delta = dt - EPOCH
    return (delta.days * 86400 + delta.seconds) * 1000 + delta.microseconds // 1000


def timestamp_ms(event):
    value = event.get("timestamp")
    if not isinstance(value, str) or not value:
        raise ValueError("record has no timestamp")
    return millis(value)


def after_cutoff(event, cutoff_ms):
    """True when the record is dated at or after the cutoff millisecond.
    Records with no timestamp are judged by shape alone: a user record
    without one is malformed (raise); any other undated record is treated
    as after the cutoff, so its shape must be benign."""
    if event.get("type") == "user":
        return timestamp_ms(event) >= cutoff_ms
    value = event.get("timestamp")
    if not isinstance(value, str) or not value:
        return True
    return millis(value) >= cutoff_ms


def check_boundary(event):
    kind = str(event.get("type") or "")
    subtype = str(event.get("subtype") or "")
    if BOUNDARY_RE.search(kind) or BOUNDARY_RE.search(subtype):
        raise ValueError("boundary-shaped record after cutoff: type=%r subtype=%r"
                         % (kind, subtype))


def check_shape(event):
    kind = str(event.get("type") or "")
    if kind not in BENIGN_TYPES:
        raise ValueError("unsupported record after cutoff: type=%r" % kind)


def main(argv):
    if len(argv) != 2:
        print("usage: late-word-check.py <transcript.jsonl> <cutoff-epoch-ns>", file=sys.stderr)
        return 2
    path, cutoff_arg = argv
    try:
        cutoff_ms = int(cutoff_arg) // 1000000
        with open(path, "rb") as stream:
            for raw in stream.read().split(b"\n"):   # newline BYTES only, never Unicode line separators
                line = raw.decode("utf-8").strip()
                if not line:
                    continue
                event = json.loads(line)
                if not isinstance(event, dict):
                    raise ValueError("record is not an object")
                if event.get("type") == "user":
                    human = is_human(event)          # validates the record's shape
                    if not after_cutoff(event, cutoff_ms):
                        continue
                    check_boundary(event)            # before any exemption
                    if human:
                        return 1
                    continue
                if after_cutoff(event, cutoff_ms):
                    check_boundary(event)
                    check_shape(event)
                    # Every record placed after the cutoff, dated or not, must
                    # be a recognised benign shape (J1, restored in v9 after
                    # V8-1). An undated record cannot be placed in time, so it
                    # is judged as after the cutoff; being undated says only
                    # that it has no supported timestamp, not that it carries
                    # no human input. Unknown, typeless or malformed shapes
                    # are ambiguous, never consent.
    except Exception as error:
        print("late-word-check: ambiguous transcript: %s" % error, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
