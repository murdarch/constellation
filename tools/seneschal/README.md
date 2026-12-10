# tools/seneschal

The runnable half of the Seneschal arrangement. Read `brain/doc/seneschal.md`
first for what the role is and whether you want one; this file is the
operator's card for the scripts.

Dependencies: POSIX sh, python3 (standard library only), git, dtach,
OpenSSH, `flock` (util-linux; the per-seat release lock), and bd with the
event journal enabled. Nothing else. Everything in
this directory ships together; no script here depends on anything outside
this repository.

## Files

| File | Runs where | Does |
| --- | --- | --- |
| `../seat-attach.sh` | target seat | create or attach the seat's persistent dtach session; `-n` starts it detached |
| `wake-guard.sh` | target seat, as the forced command on the Seneschal's key | accepts exactly `wake`, `nudge`, `report`, `release`; frames and verifies nudges |
| `nudge.sh` | Seneschal | client for the four verbs, local or over ssh; relays the guard's verdict |
| `seat-report.sh` | target seat | one read-only status line |
| `current-transcript.sh`, `generation-id.sh` | target seat | find the current Claude Code transcript (by content timestamp, newline-byte delimited, whole file if needed; exit 2 when it cannot be decided: undated input record, unparseable timestamp, tie) and its generation token |
| `nudge-verify.py` | target seat | the VERIFIED predicate: framed user record after the injection offset |
| `doorbell.py` | Seneschal, on a timer | event journal to durable outbox to attributed nudge; ack on `VERIFIED` only |
| `bedtime-release.sh` | target seat, via `release` | re-verify a bedtime sentinel and type `/clear` only if everything holds |
| `late-word-check.py` | target seat | did a human speak after the sentinel? 0 no, 1 yes, 2 cannot tell |
| `tests/run.sh` | anywhere | 161 offline checks; exit 0 means they pass |

## Install, in order

1. On each target seat: run `claude` by hand once in the seat's home to
   clear first-run prompts, then `tools/seat-attach.sh -n <seat>`, then one
   `authorized_keys` line (placeholder key shown; use the Seneschal's):

   ```
   command="/home/<seat-user>/seats/<seat>/tools/seneschal/wake-guard.sh <seat>",restrict ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPLACEHOLDERPLACEHOLDERPLACEHOLDERPLACEHOLDER seneschal-wake-<seat>
   ```

2. On the Seneschal: `~/.config/seneschal/targets` (`<seat> <ssh-dest> <key-path>`
   per remote seat) and `~/.config/seneschal/seats` (one seat name per
   line; only these can be rung).

3. Enable bd's event journal on the Seneschal's replica:
   `bd config set events-journal true` in its clone. It is per replica and
   records only mutations committed there. Read `bd events --help` for its
   retention rules before relying on it.
   Prerequisite: bd 1.3.1 has no built-in `in_review` status, and the
   doorbell's review ring depends on it. On every replica that sets or reads
   it, check `bd config get status.custom` and add `in_review` to the
   existing comma-separated list (`bd config set status.custom
   <existing,>in_review`), keeping any custom statuses already registered.

4. A timer, every 2 to 5 minutes, as the Seneschal's user:

   ```sh
   python3 tools/seneschal/doorbell.py
   for s in $(cat ~/.config/seneschal/seats); do
       tools/seneschal/nudge.sh "$s" report | grep -q 'bedtime=yes' && tools/seneschal/nudge.sh "$s" --release
   done
   ```

5. `sh tools/seneschal/tests/run.sh`, then the live negative checks below.

## Verdicts and exit codes

| Command | Output | Exit | Meaning |
| --- | --- | --- | --- |
| `nudge.sh S msg` | `verdict=VERIFIED token=…` | 0 | a user record appended to S's current transcript after the injection begins with the exact frame and token (`nudge-verify.py`); the token elsewhere in the file is not delivery |
|  | `verdict=UNVERIFIED` | 3 | typed, but the framed line never appeared as input (rotated session, mid-prompt, timeout, ambiguous transcript listing). Ring stays pending |
|  | `verdict=OFFLINE` | 2 | no live socket; use `--wake` |
|  | `refused: …` | 127 | the guard rejected the message or the verb; nothing was typed |
| `nudge.sh S --wake` | `verdict=STARTED` | 0 | fresh session started, nothing injected |
|  | `verdict=NOOP` | 3 | socket existed and no message was given |
| `nudge.sh S --release` | `RELEASED … rotation=observed` | 0 | `/clear` typed and a new transcript generation appeared |
|  | `RELEASED … rotation=unobserved` | 0 | `/clear` typed, no new generation seen yet: confirm by hand |
|  | `REFUSED (class) …` | 1 | one of `no-sentinel`, `offline`, `busy` (another release holds the per-seat lock), `durable-handoff` (against the default branch origin advertises now), `wrong-session`, `new-input`, `ambiguous` (also when the current transcript cannot be chosen: undated input, tie at the newest timestamp), `request-changed` (sentinel replaced mid-check), `partial` (a marker from an earlier attempt exists; manual recovery, see below) |
|  | `EXPIRED` / `STALE` | 1 | sentinel removed without clearing (orphaned >6h with a different current session positively identified / human spoke) |
|  | `PARTIAL` | 4 | `/clear` typed, the submitting CR failed; sentinel kept, `.partial` marker written naming the request (SHA, generation, sentinel digest). Later passes refuse with `partial` until an operator inspects the seat's terminal and removes the marker. No automatic resume |
| `doorbell.py` | `delivered` / `pending` lines | 0 | ran; see outbox for what is still pending |
|  | `doorbell: … unchanged` | 1 | bd unreachable; cursor and outbox untouched |
|  | `doorbell: journal truncated …` | 1 | re-baselined to floor-1 and issue-state cache discarded; the gap was never seen; pending rings kept |
|  | `doorbell: refusing to run over unreadable state` | 1 | cursor, outbox or issue-state exists but cannot be read; nothing changed |
|  | `doorbell: busy` | 75 | another poll holds the lock; nothing changed |
|  | `doorbell: --dry-run and --ack are incompatible` | 2 | refused before any write |

## Live negative checks to run once, and keep

From the Seneschal's account against a real target, after install. Each
must refuse and leave no trace in the seat's terminal:

```sh
ssh -i <key> <dest>                      # interactive: refused, exit 127
ssh -i <key> <dest> 'wake; id'           # not a verb: refused
printf '/clear\n' | ssh -i <key> <dest> nudge      # harness command: refused
printf 'hi\033[2J\n' | ssh -i <key> <dest> nudge   # control bytes: refused
printf 'hi\nbye\n' | ssh -i <key> <dest> nudge     # second line: refused
ssh -i <key> <dest> release              # no sentinel: REFUSED (no-sentinel)
tools/seneschal/nudge.sh <offline-seat> hello     # verdict=OFFLINE, exit 2
```

## Known limits

Keystrokes are not RPC; a seat at an interactive prompt swallows them.
Delivery is at-least-once. Release is check-then-keystroke, not atomic. The
nudge prefix is not authentication. The journal cursor is replica-local.
One poll at a time (lock); unreadable or blank existing state stops a run.
One release at a time per seat (lock); one request per attempt (snapshot).
A partial release is recovered by hand, never by a blind keystroke.
Only Claude Code's transcript layout is handled. See `brain/doc/seneschal.md`
for each in full.
