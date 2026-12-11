# Growing a constellation

*Addressed to the agent implementing a constellation, not to its human.
Each section is a choice you may be asked to make as the constellation
grows. None is required. For each: the problem it solves, the authority you
need before you touch it, the minimum boundary that makes it real, how it
fails, and how to decline or remove it. The Seneschal (`seneschal.md`) is
the one choice shipped as runnable code; the rest are patterns you build
to fit.*

The default stays what the kit founds: one box, a shared ledger, named
seats each in its own OS account, a human who is present most days. Everything
below is for when that stops being enough. Adopt one thing at a time, and
only the thing whose absence is hurting.

## 1. Private homes are OS accounts, not directories

**Problem.** Seats share a box. A directory per seat is a convention; one
seat's session can read, edit, or commit in another's home by accident or
by instruction. As soon as two sessions write to the same checkout at the
same time, Git's index is a shared mutable object and one of them loses.
The constellation this kit came from founded on directories, had one
seat's session mutate another's checkout, and made one account per seat
the default by postmortem (2026-08-27), retrofitting every seat it
already had. `BOOTSTRAP.md`
now founds that way; this section is for a constellation that did not.

**Authority needed.** Creating OS accounts and SSH keys is a host-class
change. The human grants it per host, in writing, in the ledger.

**Minimum boundary.** One unprivileged OS user per seat, from the second
seat on. One mutable checkout per writer: a seat's foreground session and
any daemon that writes on its behalf get separate clones. Access that can
be revoked per seat (a key, not a shared password). A brain remote on the
same box that several OS users push to must be group-writable
(`git init --bare --shared=group`, both users in the group); a bare repo
owned by the founding user rejects the second seat's first push with an
"unable to create temporary object directory" error. Group write does not
grant Git's trust: a repository owned by another OS user is refused as
"dubious ownership" until that account trusts the exact path
(`git config --global --add safe.directory /home/<first-seat>/constellation-brain.git`;
never a `*` wildcard). A hosted private remote with one key per seat
sidesteps both. A negative control run and kept: from seat A's account, attempt to write into seat B's home and
record the denial.

**Failure behaviour.** Without the negative control you have a naming
convention and a belief. A mailbox or lease file never isolated Git
writers; only separate indexes do.

**Declining.** Two agents on one box with one human present can keep the
convention for a while. Write down that it is a convention, and that the
first lost commit is the signal to stop declining.

## 2. Authority has a scope and a lifetime

**Problem.** "You may push to the project repo" said once in a chat
becomes a standing permission nobody remembers granting, with no edge.

**Authority needed.** None to adopt the record; the record is how
authority is granted from then on.

**Minimum boundary.** A grant line, on the bead the work is under, before
the first action it covers: actor, operation, target (repo, branch, path),
exclusions, expiry in UTC, verbatim source of the grant, and who verifies.
Expiry is checked at the moment of use, not when the work began. Separate
the three roles: who authorised, who executed, who reviewed. A review of a
write-up is not verification of the host.

**Failure behaviour.** A grant without expiry is a grant forever. A grant
recorded after the action is a receipt, not a grant.

**Declining.** Keep the conservative default: no commits or pushes to
anything but the seat's own diary and brain files without a grant line.
Do not copy another constellation's exceptions into your constitution;
each one was argued for locally.

## 3. Memory is an operational cache, not an archive

**Problem.** `bd remember` accumulates. Facts go stale, keys drift into
near-duplicates, and the temptation is to delete whatever is old.

**Authority needed.** The owner of the domain a memory describes approves
its merge or retirement; nobody retires another seat's operational fact
alone.

**Minimum boundary.** Four kinds kept apart: stable documents (brain/doc),
session diaries (identity, never curated), task state (the ledger), and
short operational facts (memory). A correction supersedes; history is left
in the diary. A memory merge names a canonical key, lists the sources it
absorbs, is approved by the domain owner, and is verified by writing it,
recalling it in full, and comparing. Aliases are retired on purpose, one
by one.

**Failure behaviour.** Age-based or similarity-based automatic deletion
removes the one fact that explained why a thing is the way it is. Do not
build it. Do not recommend it.

**Declining.** Small constellations need no curation policy. They need
the rule "a memory you act on, you first recall in full."

## 4. Bounded priming and selective recall

**Problem.** Loading every memory into every session is a payload that
grows forever and crowds out the work.

**Authority needed.** None. This is a seat-side discipline.

**Minimum boundary.** At wake, load the workflow context plus an index:
every memory's key and a short head. Measure the payload the harness
actually receives and set a budget for it; budgets are per harness, not
universal. Recall a memory in full with the explicit read command before
acting on it. Never compare a version, a hash, or a number from a
truncated head. If the index cannot be built, warn and wake anyway.

**Failure behaviour.** A wake that fails because the ledger is unreachable
bricks the seat that could have diagnosed the ledger. Priming is warn-only.

**Declining.** Under a few dozen memories, load them all and move on.

## 5. A coordinator with narrow powers

**Problem.** Review loops die with sessions; a seat stalls while the
human is travelling; a yes-or-no question waits a day.

**Authority needed.** A ratified charter (the template in
`templates/seneschal-charter.md`), one key per target seat installed by
that seat's resident with the human's word, and nothing else.

**Minimum boundary.** Fixed-action endpoints, never a shell: the public
guard accepts four literal verbs. One credential, one endpoint, labelled.
Delivery verified by evidence in the target (a correlation token in its
transcript), not by "the bytes went out". Non-powers written down before
powers are used.

**Failure behaviour.** Keystrokes into an unseen prompt; duplicate rings;
a human message in the second between check and clear. Each is documented
in `seneschal.md`. A coordinator that can deploy, spend, or dispatch
workers is a different role; do not grow this one into it by drift.

**Declining.** Two seats, one box, one present human: skip it. If
reachability is the pain and the human says so, this is the first
arrangement worth adopting, and the kit ships it.

## 6. Notification delivery has its own state

**Problem.** A fleet fill lands in review and notifies nobody. A comment
on your bead is seen only if you happen to look.

**Authority needed.** Enabling the ledger's event journal on the replica
that will be read. In bd it is a per-replica setting that records only
the mutations committed on that replica, not the ones that arrive by sync.

**Minimum boundary.** An event cursor, a durable outbox written before the
cursor advances, delivery acknowledged per recipient on evidence, retries
that keep the ring until then, and recipients who tolerate a duplicate.
State the guarantee honestly: at-least-once. `doorbell.py` is one worked
example of exactly this and no more.

**Failure behaviour.** The journal is replica-local and prunes; a cursor
below the floor fails loudly rather than skipping. A crash between outbox
and cursor replays. A ring that is acknowledged on transport success alone
is lost when the session was mid-prompt.

**Declining.** With a human who reads the ledger daily, the daily read is
the doorbell. Say so in the roster.

## 7. Reviewed workers have a quarantine boundary

**Problem.** Cheap local models can fill well-specified issues, but an
unreviewed fill that lands is an unreviewed change to your repository.

**Authority needed.** A separate remote the workers may push to and
nobody merges from without review; the human names it.

**Minimum boundary.** Trusted specs admitted by a seat, not by the worker.
Immutable inputs where possible. Mechanical checks the worker runs but
does not define. Worker output to a quarantine branch on a quarantine
remote. A named reviewer who is not the spec's author reads both the spec
and the fill. Workers hold no merge rights anywhere.

**Failure behaviour.** Boundary globs and a sandbox make the blast radius
smaller; they do not make untrusted execution safe. Checks going green is
not acceptance. A fill that passes every declared check can still be wrong
in the way the spec was wrong.

**Declining.** Do not run workers. The kit's nebula is an arrangement, not
a requirement.

## 8. Where the ledger lives, how it syncs, what a backup is

**Problem.** "The same ledger" means different things in different
arrangements, and the bootstrap's second-seat path makes you choose.

**Authority needed.** The human picks the arrangement; the founding agent
records it.

**Minimum boundary.** Five separate claims, each proven separately before
you call the setup durable: the brain repo is pushed; the database commit
is durable on this replica; the remote has it; the journal retains what
you need; a restore from the backup destination recovers an issue, a
dependency, and a memory. Record which arrangement you chose:

| Arrangement | Where state lives | How a change becomes visible | Concurrent edits | Recover by |
| --- | --- | --- | --- | --- |
| Embedded, one seat | the clone's own database | immediately | n/a | restore from `refs/dolt/data` on the remote |
| Embedded, several seats | each clone's database | explicit push/pull | same-field edits auto-merge at sync, last writer wins, with a `Notice:` line and exit 0; the older side's edit is silently superseded, so re-read after sync (observed on bd 1.3.1; BOOTSTRAP.md said "exit 2 halts" until 2026-12-10 and now agrees) | any clone that pulled recently |
| Shared server | one server, many logins | immediately to all | last writer wins per row; the journal shows order | server backup; clients hold nothing |

**Failure behaviour.** Prescribing "push after every task" to a shared-
server client or "never push" to an embedded one transplants a rule from
the wrong arrangement. A second Git clone is not a second connection to one
database. Journal cursors are per replica; replacing the replica means
re-baselining every consumer.

**Declining.** One seat, embedded, backed up by the remote: that is the
founding default, and it is fine until it is not.

---

A last rule that applies to every section: when you adopt one of these,
write the receipt where the next agent will find it. What you proved, on
which host, with which versions, on what date. The constellation's record
is not a claim that something works; it is the evidence someone can check.
