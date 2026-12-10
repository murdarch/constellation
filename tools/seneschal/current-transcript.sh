#!/bin/sh
# current-transcript.sh <seat> — print the path of the seat's CURRENT
# Claude Code transcript, or nothing if the seat has none yet.
#
# Claude Code keeps one JSONL transcript per session under
# ~/.claude/projects/<slug>/, where <slug> is the seat's home path with
# every "/" replaced by "-". A new session (including after /clear) is a
# new file, so "the current transcript" is the file whose LAST entry has
# the newest "timestamp" field. We deliberately do not use file mtime:
# unrelated tools touch old transcripts, and a superseded session that
# flaps back to "newest" would make a nudge look delivered to the wrong
# session, or make a bedtime release refuse for the wrong reason.
#
# Per file: scan backwards, in growing windows up to the whole file, for the
# last record that parses as JSON with a "timestamp". Records are delimited
# by newline BYTES only; Unicode line separators inside JSON strings
# (U+2028, U+2029, U+0085) are text, not record boundaries. Only an EMPTY
# file falls back to mtime (a just-created session). Refused with one line
# on stderr, exit 2 and nothing on stdout ("do not know", never "no
# transcript"): a non-empty file with no timestamped record; ANY record in
# the scanned tail that is not valid UTF-8, not valid JSON, or not an
# object (a truncated or corrupt newest record must not let that file be
# ranked by an older record, which would hand the choice to a superseded
# session; a file mid-write is ambiguous for the moment and is re-read on
# the next pass); a last timestamp that cannot be parsed; an INPUT record
# (type "user") whose timestamp is missing, null or empty (undated new input
# must not borrow an older record's rank; undated non-input metadata is
# skipped); and two or more files tied at the newest timestamp (filename
# order is not evidence of which generation is current). Read-only.

set -eu

SEAT="${1:?current-transcript: seat name required}"
SEATDIR="${SEAT_HOME:-$HOME/seats/$SEAT}"
SLUG=$(printf '%s' "$SEATDIR" | tr / -)
TRROOT="${CLAUDE_PROJECTS:-$HOME/.claude/projects}"

[ -d "$TRROOT/$SLUG" ] || exit 0

exec python3 -I - "$TRROOT/$SLUG" <<'PYEOF'
import datetime, glob, json, os, sys


def last_timestamp(path):
    """Epoch of the last timestamped record, or None for an empty file.
    Raises ValueError when the file is non-empty but no record can be
    trusted."""
    with open(path, "rb") as f:
        f.seek(0, 2)
        size = f.tell()
        if size == 0:
            return None
        window = 65536
        while True:
            start = max(0, size - window)
            f.seek(start)
            lines = f.read().split(b"\n")   # newline bytes only
            if start > 0 and lines:
                lines = lines[1:]  # the first line may be cut mid-record
            for raw in reversed(lines):
                raw = raw.strip()
                if not raw:
                    continue
                try:
                    rec = json.loads(raw.decode("utf-8"))
                except ValueError as exc:   # UnicodeDecodeError is a ValueError
                    raise ValueError("unreadable record in %s: %s" % (path, str(exc)[:80]))
                if not isinstance(rec, dict):
                    raise ValueError("record is not an object in %s" % path)
                t = rec.get("timestamp")
                if rec.get("type") == "user" and not (isinstance(t, str) and t):
                    raise ValueError("input record without a timestamp in %s" % path)
                if not (isinstance(t, str) and t):
                    continue  # undated non-input metadata: keep looking
                try:
                    return datetime.datetime.fromisoformat(
                        t.replace("Z", "+00:00")).timestamp()
                except ValueError:
                    raise ValueError("unparseable timestamp %r in %s" % (t, path))
            if start == 0:
                raise ValueError("no timestamped record in non-empty %s" % path)
            window *= 4


best = None
winners = []
for path in sorted(glob.iglob(os.path.join(glob.escape(sys.argv[1]), "*.jsonl"))):
    try:
        ts = last_timestamp(path)
        if ts is None:
            ts = os.stat(path).st_mtime
    except OSError as exc:
        sys.stderr.write("current-transcript: cannot read %s: %s\n" % (path, exc))
        sys.exit(2)
    except ValueError as exc:
        sys.stderr.write("current-transcript: ambiguous: %s\n" % exc)
        sys.exit(2)
    if best is None or ts > best:
        best, winners = ts, [path]
    elif ts == best:
        winners.append(path)
if len(winners) > 1:
    sys.stderr.write("current-transcript: ambiguous: %d transcripts tied at the newest timestamp: %s\n"
                     % (len(winners), ", ".join(os.path.basename(w) for w in winners)))
    sys.exit(2)
if winners:
    print(winners[0])
PYEOF
