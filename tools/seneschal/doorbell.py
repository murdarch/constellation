#!/usr/bin/env python3
"""doorbell.py — ring a seat when the ledger has work for it.

Reads new records from the beads event journal (`bd events tail`), decides
which seat each one concerns, keeps a durable outbox of pending rings, and
delivers each ring as one attributed nudge through nudge.sh. Standard
library only. Run it from cron or a loop every few minutes as the
Seneschal's user:

    python3 tools/seneschal/doorbell.py            # poll, queue, deliver
    python3 tools/seneschal/doorbell.py --dry-run  # poll and show, touch nothing
    python3 tools/seneschal/doorbell.py --ack SEAT # drop SEAT's pending rings by hand
    python3 tools/seneschal/doorbell.py --show     # print the outbox

Prerequisite: the event journal is opt-in in bd. Enable it once per ledger
and read its limits in `bd events --help`: it is replica-local, so if the
Seneschal's ledger replica is replaced or re-synced the cursor must be
re-baselined (delete the cursor file; the next run fast-forwards).

What rings whom (one pending ring per (seat, issue); a second event for the
same pair refreshes the reason, it does not add a second ring):
  comment   -> the issue's assignee (unless they wrote it), and any seat
               named @seat in the text (unless they wrote it)
  create    -> the assignee (unless they filed it), and @seats in title/text
  update    -> a seat who just became assignee (unless they did it);
               the issue's creator when status becomes in_review (review is
               theirs to arrange) unless they made the change
Comments whose text starts with "[Seneschal" are audit trail, never rings:
a delivery receipt that rang would nudge forever.

Durability and ordering. The outbox is written BEFORE the cursor advances,
so a crash between the two re-reads the same records and re-queues the same
(seat, issue) pairs, which the outbox dedupes. A ring is removed only when
nudge.sh reports VERIFIED, i.e. the ring's framed line was seen as user
input in that seat's current transcript. UNVERIFIED, OFFLINE, a refused
message or a transport error leave it pending with attempt+1 for the next
run. Delivery is therefore at-least-once: a ring can arrive twice. And
VERIFIED is a transport fact only: it says the line reached the session,
not that the seat or a human did anything about it.

Delivery goes through nudge.sh --wake: a seat with no live session is
started first, then nudged, and the ring still waits for VERIFIED. Wake-on-
work is this, not a separate mechanism.

One poll at a time. The whole run (poll, queue, deliver, store), and the
manual --ack, hold an exclusive lock on <state>/lock. A second invocation
that finds the lock held exits 75 at once with "busy" and changes nothing;
the next timer tick picks the work up. Without this, a poll that overlaps a
slow delivery (each ring may wait up to 300 s) would store a stale outbox
over the newer one and lose rings that were never verified.

Existing state that cannot be read is not treated as empty. A cursor file
that is blank or does not parse, an outbox or issue-state file that is
unreadable or not valid JSON stops the run with exit 1 before any write;
only a MISSING file means first run. --dry-run never writes and refuses to
be combined with --ack (exit 2). Starting empty over broken state would silently drop
pending rings or ring for all of history.

Two different things happen when the journal cannot be followed from the
cursor, and they are kept apart (V8-2):
- NO cursor (first run, or an operator deleted it after a replica swap):
  fast-forward to head without ringing and discard the issue-state cache,
  whether or not the journal is also pruned. History before the doorbell
  started following is never an obligation; a pruned prefix does not turn
  it into one.
- An ESTABLISHED cursor below the retained floor: re-baseline to floor-1,
  exit 1, and discard the issue-state cache: transitions in the gap were
  never seen, so the cache cannot be trusted to suppress a ring on the next
  retained event (an issue whose status flapped in the gap would otherwise
  be mis-remembered). The next poll may ring once for an in_review issue
  that was already in review: at-least-once, by design.
Pending rings are kept in both cases.

State (under ~/.seats/seneschal/): cursor (last seq admitted), outbox.json,
issue-state.json, lock.
Config: ~/.config/seneschal/seats, one seat name per line, lower-case; only
these names are ever rung. Environment: SENESCHAL_NUDGE to point at another
nudge client (tests), SENESCHAL_STATE to move the state dir.
"""
import fcntl, json, os, re, subprocess, sys

HOME = os.path.expanduser("~")
STATE = os.environ.get("SENESCHAL_STATE", os.path.join(HOME, ".seats", "seneschal"))
CURSOR = os.path.join(STATE, "cursor")
OUTBOX = os.path.join(STATE, "outbox.json")
ISSUE_STATE = os.path.join(STATE, "issue-state.json")
LOCK = os.path.join(STATE, "lock")
SEATS_FILE = os.environ.get("SENESCHAL_SEATS", os.path.join(HOME, ".config", "seneschal", "seats"))
NUDGE = os.environ.get("SENESCHAL_NUDGE",
                       os.path.join(os.path.dirname(os.path.abspath(__file__)), "nudge.sh"))
AUDIT_RE = re.compile(r"^\[Seneschal\b")
MENTION_RE = re.compile(r"(?<![\w.])@([A-Za-z][\w-]*)")


def log(msg):
    sys.stderr.write("doorbell: %s\n" % msg)


def load_seats():
    try:
        with open(SEATS_FILE, encoding="utf-8") as f:
            return {ln.strip().lower() for ln in f if ln.strip() and not ln.startswith("#")}
    except OSError:
        return set()


SEATS = load_seats()


def norm(ident):
    """Seat name from an actor/assignee string, or None if not a known seat."""
    if not ident:
        return None
    s = str(ident).strip().lower().split("@", 1)[0]
    return s if s in SEATS else None


def mentions(text):
    return {m.lower() for m in MENTION_RE.findall(text or "")} & SEATS


# ---- durable state ------------------------------------------------------

class BadState(Exception):
    """Existing state that cannot be trusted. Never written over."""


def read_cursor():
    """int, or None when the cursor file does not exist (first run)."""
    try:
        with open(CURSOR, encoding="utf-8") as f:
            text = f.read().strip()
    except FileNotFoundError:
        return None
    except OSError as exc:
        raise BadState("cursor unreadable: %s" % exc)
    if not text:
        raise BadState("cursor file exists but is blank (delete it to re-baseline)")
    try:
        return int(text)
    except ValueError:
        raise BadState("cursor %r is not a number" % text)


def write_atomic(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(text)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)


def load_outbox():
    try:
        with open(OUTBOX, encoding="utf-8") as f:
            data = json.load(f)
    except FileNotFoundError:
        return []  # first run: no outbox yet
    except (OSError, ValueError) as exc:
        raise BadState("outbox unreadable: %s" % exc)
    if not isinstance(data, list) or not all(
            isinstance(r, dict) and "seat" in r and "issue" in r for r in data):
        raise BadState("outbox is not a list of rings")
    return data


def load_issue_state():
    try:
        with open(ISSUE_STATE, encoding="utf-8") as f:
            data = json.load(f)
    except FileNotFoundError:
        return {}
    except (OSError, ValueError) as exc:
        raise BadState("issue-state unreadable: %s" % exc)
    if not isinstance(data, dict):
        raise BadState("issue-state is not an object")
    return data


def hold_lock():
    """Exclusive, non-blocking. Returns the open file (keep it referenced)
    or None when another poll holds it."""
    os.makedirs(STATE, exist_ok=True)
    fh = open(LOCK, "a+")
    try:
        fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        fh.close()
        return None
    return fh


def store_outbox(rings):
    write_atomic(OUTBOX, json.dumps(rings, indent=1, sort_keys=True) + "\n")


# ---- journal ------------------------------------------------------------

class Truncated(Exception):
    pass


def tail(since):
    """Records with seq > since, or raise. Never swallows a failure."""
    try:
        out = subprocess.run(["bd", "events", "tail", "--since", str(since), "--json"],
                             capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise RuntimeError("bd events tail failed to run: %s" % exc)
    rows = []
    for line in out.stdout.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            rec = json.loads(line)
        except ValueError:
            continue
        if rec.get("code") == "events_journal_truncated":
            raise Truncated(rec)
        if isinstance(rec.get("seq"), int):
            rows.append(rec)
    if out.returncode != 0:
        # bd 1.3.1 prints the truncation object PRETTY-PRINTED over several
        # lines on stdout (clean room 2026-12-09, F12), so a line-by-line
        # parse never sees it. Try each stream as one JSON document first,
        # then line by line for a one-line emitter.
        for src in (out.stdout, out.stderr):
            candidates = [src.strip()] + [l.strip() for l in src.splitlines()]
            for text in candidates:
                if not text:
                    continue
                try:
                    rec = json.loads(text)
                except ValueError:
                    continue
                if isinstance(rec, dict) and rec.get("code") == "events_journal_truncated":
                    raise Truncated(rec)
        raise RuntimeError("bd events tail exited %d: %s" % (
            out.returncode, (out.stderr.strip() or out.stdout.strip())[:300]))
    return rows


# ---- rules --------------------------------------------------------------

def rings_for(rows, prev_state):
    """Yield (seat, issue_id, reason, seq) for the records; update prev_state
    ({issue_id: {"assignee":..,"status":..}}) as it goes."""
    for r in rows:
        op = r.get("op")
        issue = r.get("issue") or {}
        iid = r.get("issue_id") or issue.get("id") or "?"
        seq = r.get("seq", 0)
        actor = norm(r.get("actor"))
        actor_label = r.get("actor") or "someone"
        assignee = norm(issue.get("assignee"))
        creator = norm(issue.get("created_by") or issue.get("owner"))
        status = issue.get("status") or ""
        prev = prev_state.get(iid, {})

        if op == "comment":
            c = r.get("comment") or {}
            text = c.get("text") or ""
            if AUDIT_RE.match(text.lstrip()):
                continue
            author = norm(c.get("author")) or actor
            author_label = c.get("author") or actor_label
            if assignee and assignee != author:
                yield assignee, iid, "comment by %s on %s" % (author_label, iid), seq
            for seat in mentions(text) - {author, assignee}:
                yield seat, iid, "you were @mentioned by %s on %s" % (author_label, iid), seq
        elif op == "create":
            if assignee and assignee != actor:
                yield assignee, iid, "%s assigned you %s" % (actor_label, iid), seq
            text = "%s %s" % (issue.get("title") or "", issue.get("description") or "")
            for seat in mentions(text) - {actor, assignee}:
                yield seat, iid, "you were @mentioned in new issue %s by %s" % (iid, actor_label), seq
        elif op == "update":
            if assignee and assignee != prev.get("assignee") and assignee != actor:
                yield assignee, iid, "%s assigned you %s" % (actor_label, iid), seq
            if status == "in_review" and prev.get("status") != "in_review":
                if creator and creator != actor:
                    yield creator, iid, "%s entered review (you arrange the review)" % iid, seq
        if op in ("create", "update", "close", "comment") and issue:
            prev_state[iid] = {"assignee": assignee, "status": status}
        elif op == "delete":
            prev_state.pop(iid, None)


def queue(rings, new):
    """Merge (seat, issue, reason, seq) tuples into the outbox list, deduped."""
    index = {(rg["seat"], rg["issue"]): rg for rg in rings}
    added = 0
    for seat, iid, reason, seq in new:
        key = (seat, iid)
        if key in index:
            index[key]["reason"] = reason
            index[key]["seq"] = seq
        else:
            rg = {"seat": seat, "issue": iid, "reason": reason, "seq": seq, "attempt": 0}
            rings.append(rg)
            index[key] = rg
            added += 1
    return added


# ---- delivery -----------------------------------------------------------

def deliver(rings):
    """Try every pending ring once. Returns the survivors."""
    survivors = []
    for rg in rings:
        msg = "doorbell: %s. bd show %s and act as needed" % (rg["reason"], rg["issue"])
        try:
            res = subprocess.run([NUDGE, rg["seat"], "--wake", msg], capture_output=True, text=True, timeout=400)
            rc, out = res.returncode, (res.stdout + res.stderr)
        except (OSError, subprocess.TimeoutExpired) as exc:
            rc, out = 1, str(exc)
        verified = rc == 0 and "verdict=VERIFIED" in out
        token = re.search(r"token=([0-9a-f]+)", out)
        if verified:
            print("delivered seat=%s issue=%s token=%s" % (rg["seat"], rg["issue"], token.group(1) if token else "-"))
            continue
        rg["attempt"] = rg.get("attempt", 0) + 1
        rg["last_rc"] = rc
        rg["last_verdict"] = (re.search(r"verdict=(\w+)", out) or [None, "ERROR"])[1]
        print("pending   seat=%s issue=%s attempt=%d verdict=%s" % (rg["seat"], rg["issue"], rg["attempt"], rg["last_verdict"]))
        survivors.append(rg)
    return survivors


# ---- main ---------------------------------------------------------------

def main(argv):
    if not SEATS:
        log("no seats configured in %s; nothing will ever ring" % SEATS_FILE)
    dry = "--dry-run" in argv
    if dry and "--ack" in argv:
        log("--dry-run and --ack are incompatible (an acknowledgement is a write); nothing changed")
        return 2
    if "--show" in argv or dry:
        lock = True  # read-only paths need no lock
    else:
        lock = hold_lock()
        if lock is None:
            log("busy: another doorbell run holds %s; nothing changed" % LOCK)
            return 75
    try:
        return run(argv, dry)
    except BadState as exc:
        log("refusing to run over unreadable state (%s); nothing changed" % exc)
        return 1


def run(argv, dry):
    rings = load_outbox()

    if "--show" in argv:
        print(json.dumps(rings, indent=1, sort_keys=True))
        return 0
    if "--ack" in argv:
        seat = argv[argv.index("--ack") + 1].lower()
        keep = [rg for rg in rings if rg["seat"] != seat]
        store_outbox(keep)
        print("acknowledged %d ring(s) for %s" % (len(rings) - len(keep), seat))
        return 0

    since = read_cursor()
    first_run = since is None
    prev_state = load_issue_state()
    try:
        rows = tail(since or 0)
    except Truncated as t:
        info = t.args[0]
        floor = int(info.get("floor", 0))
        if first_run:
            # No cursor means bootstrap or manual re-baseline, pruned journal
            # or not: fast-forward to head without ringing (V8-2). Replaying
            # the retained window here would wake seats for history. The
            # truncation object carries head; if it does not, read the
            # retained window once to find it.
            head = info.get("head")
            if not isinstance(head, int):
                try:
                    head = max((r["seq"] for r in tail(max(floor - 1, 0))), default=max(floor - 1, 0))
                except (Truncated, RuntimeError) as exc:
                    log("first run over a pruned journal and no head to fast-forward to (%s); nothing changed" % exc)
                    return 1
            log("first run (no cursor) over a pruned journal (floor=%s): fast-forwarding cursor to %d "
                "without ringing; issue-state cache discarded; pending rings kept" % (floor, head))
            if not dry:
                write_atomic(ISSUE_STATE, "{}\n")
                write_atomic(CURSOR, str(head) + "\n")
            return 0
        log("journal truncated below our cursor (since=%s floor=%s): re-baselining at floor-1 and "
            "discarding the issue-state cache; events in the gap were never seen; pending rings kept"
            % (since, floor))
        if not dry:
            write_atomic(ISSUE_STATE, "{}\n")
            write_atomic(CURSOR, str(max(floor - 1, 0)) + "\n")
        return 1
    except RuntimeError as exc:
        log("%s; cursor and outbox unchanged" % exc)
        return 1

    head = max((r["seq"] for r in rows), default=since or 0)
    if first_run:
        # History predating the doorbell is not an obligation storm. This is
        # also the manual re-baseline path (operator deleted the cursor after
        # a replica swap): the issue-state cache describes a journal we no
        # longer follow, so it goes too. Pending rings are kept.
        log("first run (no cursor): fast-forwarding cursor to %d without ringing; issue-state cache discarded" % head)
        if not dry:
            write_atomic(ISSUE_STATE, "{}\n")
            write_atomic(CURSOR, str(head) + "\n")
        return 0

    new = list(rings_for(rows, prev_state))
    added = queue(rings, new)
    if dry:
        for rg in rings:
            print("would ring seat=%s issue=%s reason=%r" % (rg["seat"], rg["issue"], rg["reason"]))
        return 0

    # Durable order: outbox and issue-state first, cursor second.
    store_outbox(rings)
    write_atomic(ISSUE_STATE, json.dumps(prev_state, sort_keys=True) + "\n")
    write_atomic(CURSOR, str(head) + "\n")
    if added:
        log("queued %d new ring(s); %d pending in total" % (added, len(rings)))

    if rings:
        survivors = deliver(rings)
        store_outbox(survivors)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
