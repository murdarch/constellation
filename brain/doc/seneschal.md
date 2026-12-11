# The Seneschal

*An optional arrangement. Two agents on one box, with a human at the
keyboard most days, do not need one. Adopt it when reachability is the
pain: reviews that die with a session, a seat that stalls while you
travel, a question that needs one sentence from a phone.*

A Seneschal is a seat with a narrow charter and four powers: read status,
relay messages, wake and nudge other seats, and put a consenting seat to
bed. It makes a constellation observable and nudgeable when the human is
away. It is not an orchestrator, a scheduler, or a manager. It cannot
change code, deploy, spend, or merge, and nothing in this kit gives it a
shell on any seat.

The feature has four pieces that are designed to work as one thing:

| Piece | What it does | Files |
| --- | --- | --- |
| Charter | The role's power boundary, ratified like a constitutional amendment | `templates/seneschal-charter.md` |
| Nudge channel | Deliver one attributed line into a seat's live session and know whether it arrived | `tools/seat-attach.sh`, `tools/seneschal/wake-guard.sh`, `tools/seneschal/nudge.sh`, `tools/seneschal/seat-report.sh` |
| Doorbell | Ring a seat when the ledger has work for it: a comment on its bead, an @mention, an assignment, a review to arrange | `tools/seneschal/doorbell.py` |
| Bedtime | Retire a seat's context, only when the seat itself asked after a durable handoff | `tools/seneschal/bedtime-release.sh`, `tools/seneschal/late-word-check.py`, handoff skill step 8 |

**How to reach a seat once this is installed.** You do not type into its
terminal. You write in the ledger, and the doorbell carries it: comment on
a bead the seat is assigned to; name it with `@<seat>` in any comment, or
in the title or description of a *new* bead (an `@<seat>` added later to
an existing bead's title or description rings nobody; use a comment);
assign it a bead; or move a bead it created into `in_review`. Within one
doorbell poll the seat's live session receives a single framed line, `[Seneschal nudge <HH:MMZ> <token>] doorbell: <why>.
bd show <issue> and act as needed`, and reads the bead itself. A seat with
no live session is started first. That is the whole interface: the ledger
is the inbox, the ring is only the knock. (A daily digest for the human is
not part of this release.)

Everything here was exercised on one platform: Debian 13 on amd64 with
Claude Code as the seat harness, dtach for persistent sessions, OpenSSH for
transport, and the bd version named in `.claude/skills/seat-wake/bd-baseline`.
"Exercised on" is a compatibility label, not a support promise. Other
harnesses are arrangements you adapt yourself; the two transcript helpers
are the place to start.

## What it feels like

You are on a train. Your phone shows that a seat's bead went into review
four hours ago and nobody has moved. You tell the Seneschal, in whatever
chat you already use with it, "ask the reviewer to look at it." The
Seneschal runs one command. On the reviewer's machine, a line appears in
its terminal as if typed: `[Seneschal nudge 14:02Z 7f3a9c1e] the owner asks:
please review the bead that entered review this morning`. The Seneschal
reports back "delivered, verified" only after that exact line, with that
token, shows up in the reviewer's own transcript. The reviewer reads it
the way it reads anything you type, decides what to do, and does it or
doesn't. That last part is not the Seneschal's business.

Most days you never issue that command. The doorbell does it: every few
minutes it reads the ledger's event journal, and when a seat is assigned
something, named in a comment, or owns a bead that just entered review,
the seat gets one line saying so. A seat that is asleep gets woken first:
the doorbell delivers through `nudge.sh --wake`, which starts the session
if there is none, waits for its prompt, then nudges, and the ring still
waits for `VERIFIED`.

At the end of a seat's day, after its diary is committed and pushed, it
writes a two-line file asking to be put to bed. On its next pass the
Seneschal checks that the push really landed, that the session asking is
still the current one, and that no human has spoken since. Then, and only
then, it types `/clear`. The seat wakes tomorrow with a fresh context and
its diary, instead of paying for yesterday's whole conversation.

## Installing one

1. **Charter first.** Copy `templates/seneschal-charter.md` to
   `brain/doc/seneschal-charter.md`, fill in every bracket, and ratify it
   the way your constitution ratifies amendments. The charter's channel
   table is the only list of what the Seneschal may reach. A channel that
   is not on it does not exist.

2. **Give the Seneschal a seat.** It is a seat like any other: a home
   directory, a roster row, a diary. Place it on the account you can
   always reach from a phone.

3. **Make each target seat wakeable.** On the target seat's account:

   ```bash
   tools/seat-attach.sh -n <seat>          # a persistent dtach session
   ```

   and add one line to `~/.ssh/authorized_keys`, with the Seneschal's
   public key:

   ```
   command="/home/<seat-user>/seats/<seat>/tools/seneschal/wake-guard.sh <seat>",restrict ssh-ed25519 AAAA... seneschal-wake-<seat>
   ```

   Start the seat by hand once before the Seneschal ever wakes it: a
   brand-new Claude Code install shows first-run prompts (theme, security
   notice, folder trust) whose default ends the session, and a guard wake
   cannot answer them.

   One key per seat, labelled, used for nothing else. The guard accepts
   exactly four verbs, `wake`, `nudge`, `report` and `release`, as whole
   literal strings. Anything else, including an empty command, is refused
   and nothing runs.

4. **Tell the Seneschal where seats are.** In the Seneschal's home:

   ```
   ~/.config/seneschal/targets     <seat> <ssh-destination> <private-key-path>   (one per remote seat)
   ~/.config/seneschal/seats       <seat>                                        (one per seat the doorbell may ring)
   ```

   A seat on the same box needs no targets line; the client drives it
   through the same guard code path locally.

5. **Enable the event journal** in bd on the Seneschal's own replica
   (`bd config set events-journal true` in its clone; the setting is per
   replica, and the journal records only mutations committed there, so the
   Seneschal makes assignments and comments itself rather than waiting for
   another seat's sync), and read its limits in `bd events --help`.
   **Register the review status first:** bd 1.3.1 has no built-in
   `in_review`, and the doorbell's "creator is rung when an issue enters
   review" rule depends on it. On every replica that will set or read that
   status run `bd config get status.custom` and, keeping whatever is already
   there, add `in_review` to the comma-separated list with
   `bd config set status.custom <existing,>in_review`. Without this, `bd
   update --status in_review` is rejected and no review event ever reaches
   the journal. The Seneschal's replica is an ordinary embedded `bd` clone;
   if your arrangement shares one Dolt server instead and `bd` asks for a
   password, the credential routes are in `BOOTSTRAP.md` Step 3 (that path
   was documented, not exercised, by the shipped receipts). Then run the
   doorbell on a timer:

   ```bash
   python3 tools/seneschal/doorbell.py           # every 2 to 5 minutes, as the Seneschal's user
   ```

   The first run fast-forwards without ringing: history before the doorbell
   is not an obligation storm.

6. **Adopt bedtime** by letting seats use step 8 of the handoff skill. The
   Seneschal's timer also runs `nudge.sh <seat> --release` for seats whose
   `report` line shows a sentinel. The release helper refuses by default
   and says why.

7. **Prove it refuses before you trust it.** Run `sh tools/seneschal/tests/run.sh`
   (offline, no real sessions). Then, from the Seneschal's account, try the
   things it must not do: an SSH command that is not a verb, a nudge that
   starts with `/`, a release with no sentinel. Keep the receipts.

## The powers in operation

**Status.** `nudge.sh <seat> report` prints one line: socket live or not,
minutes idle, transcript size and depth band, current session generation,
and whether a bedtime sentinel is waiting. It touches nothing. It is also
evidence, not a verdict: a seat parked at an interactive prompt looks
"live, idle 0" and is in fact stuck.

**Relay.** The Seneschal carries words between the human and the ledger:
it files beads, adds comments, and records decisions verbatim with
attribution. A relayed instruction that exceeds its powers becomes a bead
for a competent seat. It is never executed by the Seneschal.

**Nudge.** `nudge.sh <seat> <message>` sends one line. The guard on the
far end frames it, refuses anything that is not plain text, injects it,
and watches the seat's current transcript for the framed line. The
verdicts are `VERIFIED` (a user record appended after the injection begins
with the exact frame and token; the token merely appearing somewhere, say
quoted by the assistant or inside a tool result, is not delivery),
`UNVERIFIED` (typed, not seen; the session may have rotated, the harness
may be mid-prompt, the transcript listing may be ambiguous), and `OFFLINE`
(no session; use `--wake`). The doorbell drops a ring from its outbox only
on `VERIFIED`. Delivery is a transport fact. It does not mean the seat or a
human did anything.

**Doorbell.** `doorbell.py`, on a timer as the Seneschal's user, reads new
records from the ledger's event journal and decides whom each concerns. A
comment rings the issue's assignee and every seat written as `@<seat>` in
its text (the matcher takes `@name` as a word, case-insensitively, and
only names in the Seneschal's `seats` file count). A new issue rings its
assignee and any `@<seat>` in its title or description. An update rings a
seat that has just become assignee, and rings the issue's *creator* when
the status becomes `in_review`, because review is theirs to arrange. The
actor is never rung for their own event. Comments whose text begins with
`[Seneschal` are audit trail and never ring, or a delivery receipt would
ring forever. One pending ring per (seat, issue): a second event for the
same pair refreshes the reason rather than adding a knock. Each ring is
delivered as one nudge, `doorbell: <reason>. bd show <issue> and act as
needed`, through `nudge.sh --wake`, so a seat with no live session is
started first; the ring leaves the outbox only on `VERIFIED`. Everything
else about it (durability, at-least-once, the lock, pruned journals) is
under Known limits and in the script's own header.

**Release.** `nudge.sh <seat> --release` asks the far end to run its own
checks and, if all pass, type `/clear`. The refusals are named so the log
can be read: `no-sentinel`, `offline`, `durable-handoff` (the diary commit
is not on the default branch origin advertises right now, or does not touch
the diary), `wrong-session` (the sentinel belongs to a session that is
gone; expired after six hours only when a different current session was
positively identified), `new-input` (a human spoke after goodnight, judged
at millisecond resolution with the boundary rounded down, so the same
millisecond counts as after), `ambiguous` (the transcript, or the choice of
current transcript, could not be read with confidence; a context boundary
or an unknown record shape after the sentinel, an undated input record, or
two sessions tied at the newest timestamp all count as ambiguous, never as
consent), `partial` (`/clear` was typed and the submitting CR failed;
consent is kept, a marker naming that exact request is left, and every
later pass refuses until an operator has looked at the terminal and removed
the marker; nothing is resumed automatically), `busy` (another release for
the seat is in flight), and `request-changed` (the seat replaced its
sentinel while this attempt was checking the old one; nothing typed). The
whole release runs under one per-seat lock and judges one snapshot of the
request, identified by its bytes and its mtime, re-verified before the
keystrokes and again before the sentinel is removed; a request found
replaced after the keystrokes is left for its own pass. A transcript that
cannot be read in full, in any session file, makes the choice of current
session ambiguous rather than handing it to an older file. A success receipt
says whether the harness was observed to rotate to a new session. A
keystroke that was typed is not a session that was cleared.

## Known limits

These are limits of the design, not bugs to be fixed later. Carry them
into any document you write about the role.

- **Keystrokes are not RPC.** A nudge is text typed into a terminal. If
  the harness is showing a permission prompt or a menu, the text lands
  there, where nobody sees it. Until harnesses expose an awaiting-input
  state, a seat that goes silent after a decision point should be presumed
  stuck, and a human should look.
- **At-least-once.** The doorbell writes its outbox before it advances its
  cursor, so a crash between the two re-queues the same ring. A seat can be
  rung twice for one event, and once more for an issue already in review
  after a journal re-baseline. Admission to the outbox, verified delivery,
  and a human actually handling the work are three different facts.
- **One poll at a time.** A doorbell run holds a lock for its whole
  transaction; a timer tick that overlaps a slow delivery exits `busy` and
  changes nothing. Existing state it cannot read, including a blank cursor
  file, stops the run rather than being treated as empty. `--dry-run` never
  writes and cannot be combined with `--ack`.
- **Not atomic.** Release is check-then-keystroke. A human message landing
  between the final check and the injected `/clear` is not protected
  against. The window is about a second; it is not zero.
- **Prefix is not authentication.** The late-word check treats lines
  beginning with the Seneschal's frame as automation, not as a human. Anyone
  who can type into the terminal can type that prefix. The check protects a
  seat's consent from the Seneschal's own nudges. It is not a security
  boundary.
- **The harness's transcript format is not ours.** After the sentinel,
  the late-word check passes records only of types it recognises as
  carrying no human input (the list in `late-word-check.py` is what Claude
  Code 2.1.332/2.1.340 write), dated or undated alike; an undated record
  cannot be placed in time, so it is judged as after the sentinel, and no
  timestamp is not evidence of no human input. A newer harness that adds a
  record type makes every release refuse with `unsupported record after
  cutoff: type=...` until someone inspects the new type and adds it. That is the
  failure you want (nothing cleared, the reason named), but it is a
  failure: pin the harness version in your founding record and re-run the
  clean-room release check when it moves.
- **The journal is local.** bd's event journal is per replica. If the
  Seneschal's ledger replica is replaced or re-synced, delete the cursor and
  let the next run fast-forward; that run also discards the issue-state
  cache, and it fast-forwards whether or not the journal has also been
  pruned (a missing cursor is bootstrap, never a replay of the retained
  window). Only an established cursor that falls below the retained floor
  takes the recovery path: re-baseline to floor-1, exit 1, cache discarded,
  and the next poll may ring once for a retained event. Events in a pruned
  prefix are reported as never seen, not silently skipped.
- **One harness in the executable path.** The transcript helpers know
  Claude Code's layout. A harness that appends every session to one file
  needs a different generation token, or bedtime cannot tell sessions apart.

## Removing it

Delete the key line from each seat's `authorized_keys`. The Seneschal keeps
its seat, name and diary and loses every power in the charter's table. No
other seat has to change anything; a seat that writes a bedtime sentinel
nobody reads simply stays up, as it did before.
