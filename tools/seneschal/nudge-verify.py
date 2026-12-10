#!/usr/bin/env python3
"""nudge-verify.py <transcript.jsonl> <start-offset> <token>

Exit 0 only when the transcript, read from byte <start-offset> onwards,
contains an attributed USER record whose text begins with the exact nudge
frame for <token>: "[Seneschal nudge HH:MMZ <token>] ". Used by
wake-guard.sh's nudge endpoint as the VERIFIED predicate.

A bare substring match of the token anywhere in the file would also accept
the token quoted in an assistant turn, in a tool result, in an old record,
or in a malformed line; none of those is evidence that the framed line was
delivered as input to the session. Records before <start-offset> are never
read: they predate the injection. Exit 1 when nothing qualifies; exit 2
when the file cannot be read.
"""
import json, re, sys


def text_head(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        for block in content:
            if isinstance(block, dict) and block.get("type") == "text":
                return block.get("text") or ""
    return ""


def main(argv):
    if len(argv) != 3:
        print("usage: nudge-verify.py <transcript.jsonl> <start-offset> <token>", file=sys.stderr)
        return 2
    path, offset, token = argv
    if not re.fullmatch(r"[0-9a-f]{8}", token):
        print("nudge-verify: bad token", file=sys.stderr)
        return 2
    frame = re.compile(r"\[Seneschal nudge [0-9]{2}:[0-9]{2}Z " + token + r"\] ")
    try:
        with open(path, "rb") as f:
            f.seek(max(0, int(offset)))
            for raw in f:
                try:
                    event = json.loads(raw.decode("utf-8", "replace"))
                except ValueError:
                    continue
                if not isinstance(event, dict) or event.get("type") != "user" or event.get("isMeta"):
                    continue
                message = event.get("message")
                if not isinstance(message, dict):
                    continue
                if frame.match(text_head(message.get("content"))):
                    return 0
    except (OSError, ValueError) as exc:
        print("nudge-verify: cannot read %s: %s" % (path, exc), file=sys.stderr)
        return 2
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
