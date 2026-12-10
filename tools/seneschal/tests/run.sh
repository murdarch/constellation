#!/bin/sh
# tests/run.sh — offline checks for the Seneschal tools. No network, no real
# sessions, no real keys: a throwaway HOME, a stub `dtach` on PATH that
# records what would have been typed, and fixture transcripts.
#
# Run from anywhere:  sh tools/seneschal/tests/run.sh      (exit 0 = all ok)
#
# What it proves (and only this): the guard refuses everything but its four
# literal verbs; the nudge endpoint refuses commands, control bytes and extra
# lines BEFORE any terminal write; a nudge is VERIFIED only when its token
# shows up in the seat's current transcript; growth, rotation, offline and
# swallow cases stay UNVERIFIED/OFFLINE; the client cannot bypass the guard;
# the transcript picker follows content timestamps, not mtime.
# It does not prove anything about a live harness. That is what the
# acceptance receipts are for.

set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"       # the clone root
[ -f "$ROOT/tools/seneschal/wake-guard.sh" ] || { echo "run.sh: cannot find tools/ under $ROOT" >&2; exit 2; }
TMP="$(mktemp -d)" || exit 1; trap '[ -n "${KEEP_TMP:-}" ] && echo "kept $TMP" || rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "ok   - $1"; }
fail() { FAIL=$((FAIL+1)); echo "FAIL - $1${2:+: $2}"; }
check() { if eval "$2"; then ok "$1"; else fail "$1" "$2"; fi; }

# ---- sandbox ---------------------------------------------------------------
export HOME="$TMP/home"
SEAT=testseat
SEATDIR="$HOME/seats/$SEAT"
mkdir -p "$SEATDIR" "$HOME/.seats" "$HOME/logs" "$TMP/bin"
cp -R "$ROOT/tools" "$SEATDIR/tools"
chmod +x "$SEATDIR"/tools/*.sh "$SEATDIR"/tools/seneschal/*.sh
GUARD="$SEATDIR/tools/seneschal/wake-guard.sh"
NUDGE="$SEATDIR/tools/seneschal/nudge.sh"
REPORT="$SEATDIR/tools/seneschal/seat-report.sh"
CURTR="$SEATDIR/tools/seneschal/current-transcript.sh"
SLUG=$(printf '%s' "$SEATDIR" | tr / -)
TRDIR="$HOME/.claude/projects/$SLUG"; mkdir -p "$TRDIR"
SOCK="$HOME/.seats/$SEAT.sock"
INJ="$TMP/injected"; MODE="$TMP/mode"; : > "$INJ"; echo echo > "$MODE"
export PATH="$TMP/bin:$PATH" NUDGE_VERIFY_SEC=4 NUDGE_BOOT_SEC=2

# A JSONL "user" entry as Claude Code writes it, with the timestamp the
# picker reads. $1 = transcript file, $2 = text.
entry() {
    python3 -I -c 'import json,sys,datetime
f,t=sys.argv[1],sys.argv[2]
ts=datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00","Z")
open(f,"a").write(json.dumps({"type":"user","timestamp":ts,"message":{"role":"user","content":t}})+"\n")' "$1" "$2"
}
mksock() { python3 -I -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$1"; }

# dtach stub. `-n sock ...` creates the socket (a wake). `-p sock` appends
# stdin to the injection log and, depending on MODE, behaves like a harness
# that logs the line (echo), one that drops it (swallow), or one that has
# just rotated to a new session (rotate).
cat > "$TMP/bin/dtach" <<EOF
#!/bin/sh
case "\$1" in
  -n) python3 -I -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "\$2"; exit 0 ;;
  -p) data=\$(cat; printf x); data=\${data%x}
      printf '%s' "\$data" >> "$INJ"; printf '\n--\n' >> "$INJ"
      case "\$(cat "$MODE")" in
        echo)   [ "\$data" = "\$(printf '\r')" ] || python3 -I -c 'import json,sys,datetime,glob,os
d=sys.argv[1]; files=sorted(glob.glob(d+"/*.jsonl"), key=os.path.getmtime)
f=files[-1] if files else d+"/s1.jsonl"
ts=datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00","Z")
open(f,"a").write(json.dumps({"type":"user","timestamp":ts,"message":{"role":"user","content":sys.argv[2]}})+"\n")' "$TRDIR" "\$data" ;;
        rotate) [ "\$data" = "\$(printf '\r')" ] || python3 -I -c 'import json,sys,datetime
ts=datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00","Z")
open(sys.argv[1],"a").write(json.dumps({"type":"user","timestamp":ts,"message":{"role":"user","content":"something else"}})+"\n")' "$TRDIR/s2-fresh.jsonl" ;;
        swallow) ;;
        # a harness that rotates to a new session when it receives /clear
        clearrotate) [ "\$data" = "/clear" ] && python3 -I -c 'import json,sys,datetime
ts=datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00","Z")
open(sys.argv[1],"a").write(json.dumps({"type":"user","timestamp":ts,"message":{"role":"user","content":"fresh"}})+"\n")' "$TRDIR/s9-after-clear.jsonl" ;;
        # a harness with /clear already sitting in its prompt: the CR submits it
        crrotate) [ "\$data" = "\$(printf '\r')" ] && python3 -I -c 'import json,sys,datetime
ts=datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00","Z")
open(sys.argv[1],"a").write(json.dumps({"type":"user","timestamp":ts,"message":{"role":"user","content":"fresh"}})+"\n")' "$TRDIR/s9-after-clear.jsonl" ;;
      esac ;;
esac
exit 0
EOF
chmod +x "$TMP/bin/dtach"
# seat-attach -n also calls `script`; the dtach stub ignores everything after the socket.
cat > "$TMP/bin/script" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$TMP/bin/script"

guard() { SSH_ORIGINAL_COMMAND="$1" "$GUARD" "$SEAT" 2>"$TMP/err" >"$TMP/out"; echo $?; }
inj_count() { grep -c -- '^--$' "$INJ"; }

# ---- 1. guard refuses everything that is not a literal verb -----------------
check "guard refuses interactive (empty) command"   '[ "$(guard "")" = 127 ]'
for bad in "wake; id" "wake id" "nudge --foo" "report extra" "release now" "../tools/seneschal/seat-report.sh" "bash" "scp -t ." "WAKE" ; do
    check "guard refuses '$bad'" '[ "$(guard "$bad")" = 127 ] && [ "$(inj_count)" = 0 ]'
done

# ---- 2. nudge before any session: OFFLINE, nothing written ------------------
check "nudge with no socket is OFFLINE (2)"  '[ "$(printf "hello\n" | guard nudge)" = 2 ] && [ "$(inj_count)" = 0 ]'

# ---- 3. wake creates the session once --------------------------------------
check "wake creates the socket (0)"          '[ "$(guard wake)" = 0 ] && [ -S "$SOCK" ]'
check "second wake is a no-op (0)"           '[ "$(guard wake)" = 0 ]'

# ---- 4. nudge endpoint refusals: nothing reaches the terminal --------------
entry "$TRDIR/s1.jsonl" "session start"
refused() { # $1 label, stdin = raw bytes
    n0=$(inj_count); rc=$(guard nudge); n1=$(inj_count)
    [ "$rc" = 127 ] && [ "$n0" = "$n1" ]
}
check "refuses /clear"                 'printf "/clear\n" | refused'
check "refuses /clear with leading space" 'printf " /clear\n" | refused'
check "refuses !shell"                 'printf "!ls\n" | refused'
check "refuses embedded CR"            'printf "hi\rclear\n" | refused'
check "refuses second line"            'printf "hi\n/clear\n" | refused'
check "refuses ESC sequence"           'printf "hi\033[2J\n" | refused'
check "refuses NUL"                    'printf "hi\000there\n" | refused'
check "refuses empty"                  'printf "" | refused'
check "refuses newline only"           'printf "\n" | refused'
check "refuses oversize"               'head -c 2500 /dev/zero | tr "\0" a | refused'

# ---- 5. nudge success: framed line, separate CR, token verified ------------
echo echo > "$MODE"; : > "$INJ"
rc=$(printf 'please check the queue\n' | guard nudge)
token=$(sed -n 's/.*token=\([0-9a-f]*\).*/\1/p' "$TMP/out" | head -1)
check "nudge VERIFIED (0)"                        '[ "$rc" = 0 ] && grep -q "verdict=VERIFIED" "$TMP/out"'
check "framed as [Seneschal nudge HH:MMZ token] msg" 'grep -q "^\[Seneschal nudge [0-9][0-9]:[0-9][0-9]Z $token\] please check the queue$" "$INJ"'
check "CR is a separate write"                    '[ "$(inj_count)" = 2 ] && [ "$(sed -n 3p "$INJ" | od -An -tx1 | tr -d " \n")" = 0d0a ]'
check "token present in current transcript"       'grep -qF "$token" "$TRDIR/s1.jsonl"'
check "verdict names the generation"              'grep -q "generation=s1.jsonl" "$TMP/out"'

# ---- 6. growth without the token is not delivery -------------------------
echo swallow > "$MODE"; : > "$INJ"
( sleep 1; entry "$TRDIR/s1.jsonl" "unrelated tool output" ) &
rc=$(printf 'are you there\n' | guard nudge); wait
check "swallowed nudge is UNVERIFIED (3) despite growth" '[ "$rc" = 3 ] && grep -q "verdict=UNVERIFIED" "$TMP/err"'

# ---- 7. a fresh session without the message is not delivery ---------------
echo rotate > "$MODE"
rc=$(printf 'hello new session\n' | guard nudge)
check "rotated session is UNVERIFIED (3) and says so" '[ "$rc" = 3 ] && grep -q "rotated" "$TMP/err"'
rm -f "$TRDIR/s2-fresh.jsonl"; echo echo > "$MODE"

# ---- 8. report line -------------------------------------------------------
rep=$(guard report; cat "$TMP/out")
check "report prints the status line" 'grep -q "^seat=$SEAT socket=yes idle_min=[0-9-]* transcript_bytes=[0-9]* depth=shallow generation=s1.jsonl bedtime=no bedtime_sha=- bedtime_age_s=-$" "$TMP/out"'
printf '%s\n' "0123456789abcdef0123456789abcdef01234567" "s1.jsonl" > "$HOME/.seats/$SEAT.bedtime"
guard report >/dev/null
check "report shows a bedtime sentinel"  'grep -q "bedtime=yes bedtime_sha=0123456789abcdef0123456789abcdef01234567 bedtime_age_s=[0-9]*$" "$TMP/out"'
rm -f "$HOME/.seats/$SEAT.bedtime"

# ---- 9. the client goes through the same guard ----------------------------
: > "$INJ"
check "client refuses /clear before sending (127)" '"$NUDGE" $SEAT /clear >/dev/null 2>&1; [ $? = 127 ] && [ "$(inj_count)" = 0 ]'
check "client nudge is VERIFIED through the guard"  '"$NUDGE" $SEAT ping from the client 2>/dev/null | grep -q verdict=VERIFIED'
check "client report works"                          '"$NUDGE" $SEAT report | grep -q "^seat=$SEAT socket=yes"'
rm -f "$SOCK"
check "client --wake with no message is STARTED (0)"  '"$NUDGE" $SEAT --wake 2>/dev/null | grep -q verdict=STARTED && [ -S "$SOCK" ]'
check "client --wake on a live socket with no message is NOOP (3)" '"$NUDGE" $SEAT --wake >/dev/null 2>&1; [ $? = 3 ]'
check "client --wake with a message nudges"           '"$NUDGE" $SEAT --wake wake up please 2>/dev/null | grep -q verdict=VERIFIED'

# ---- 10. current transcript follows content timestamps, not mtime --------
python3 -I -c 'import json,sys
open(sys.argv[1],"w").write(json.dumps({"type":"user","timestamp":"2020-01-01T00:00:00Z","message":{"role":"user","content":"old"}})+"\n")' "$TRDIR/old.jsonl"
touch "$TRDIR/old.jsonl"   # newest mtime, oldest content
check "picker ignores a freshly touched old transcript" '[ "$(basename "$("$CURTR" $SEAT)")" = s1.jsonl ]'
check "picker returns nothing for a seat with no transcripts" '[ -z "$(SEAT_HOME=$HOME/seats/nobody "$CURTR" nobody)" ]'

# ---- 11. doorbell: journal -> outbox -> cursor -> delivery ---------------
DB="$SEATDIR/tools/seneschal/doorbell.py"
export SENESCHAL_STATE="$TMP/dbstate" SENESCHAL_SEATS="$TMP/seats" SENESCHAL_NUDGE="$TMP/bin/nudge-stub"
printf 'alpha\nbeta\n' > "$SENESCHAL_SEATS"
FIX="$TMP/journal"; NLOG="$TMP/nudges"; NOK="$TMP/nudge-ok"; : > "$NLOG"; : > "$NOK"
# bd stub: `events tail --since N --json` prints fixture rows with seq > N;
# BD_FAIL makes it die, BD_TRUNC makes it report a pruned prefix.
cat > "$TMP/bin/bd" <<EOF
#!/bin/sh
[ -n "\${BD_FAIL:-}" ] && { echo "dial tcp: connection refused" >&2; exit 1; }
[ -n "\${BD_TRUNC:-}" ] && { printf '{\n  "code": "events_journal_truncated",\n  "error": "events journal truncated: checkpoint 1 is below the retained window [50..60]",\n  "floor": 50,\n  "head": 60,\n  "schema_version": 1,\n  "since": 1\n}\n'; exit 1; }
[ -n "\${BD_TRUNC1:-}" ] && { echo '{"code":"events_journal_truncated","since":1,"floor":50,"head":60}'; exit 1; }
since=\$4
python3 -I -c 'import json,sys
for l in open(sys.argv[1]):
    l=l.strip()
    if l and json.loads(l)["seq"]>int(sys.argv[2]): print(l)' "$FIX" "\$since"
EOF
chmod +x "$TMP/bin/bd"
# nudge stub: logs (seat, message); VERIFIED only for seats listed in $NOK.
# The doorbell must call it with --wake (J6); a call without it is logged as
# NOWAKE and refused so the suite notices. $TMP/nslow (seconds) delays the
# reply, to stage an overlapping poll (J3).
cat > "$TMP/bin/nudge-stub" <<EOF
#!/bin/sh
[ "\$2" = --wake ] || { echo "\$1|NOWAKE|\$2" >> "$NLOG"; echo "nudge: verdict=NOWAKE" >&2; exit 3; }
echo "\$1|\$3" >> "$NLOG"
[ -s "$TMP/nslow" ] && sleep "\$(cat "$TMP/nslow")"
if grep -qx "\$1" "$NOK"; then echo "nudge: verdict=VERIFIED seat=\$1 token=deadbeef generation=x.jsonl"; exit 0; fi
echo "nudge: verdict=UNVERIFIED seat=\$1 token=deadbeef" >&2; exit 3
EOF
: > "$TMP/nslow"
chmod +x "$TMP/bin/nudge-stub"
row() { # seq op issue actor assignee status created_by [comment_author] [text]
    python3 -I -c 'import json,sys
seq,op,iid,actor,asg,st,cb=sys.argv[1:8]; extra=sys.argv[8:]
r={"seq":int(seq),"ts":"2026-01-01T00:00:00Z","op":op,"issue_id":iid,"actor":actor,
   "issue":{"id":iid,"title":"t","description":extra[1] if op=="create" and len(extra)>1 else "","assignee":asg,"status":st,"created_by":cb}}
if op=="comment": r["comment"]={"id":"c","author":extra[0],"text":extra[1],"created_at":r["ts"],"source":"cli"}
print(json.dumps(r))' "$@" >> "$FIX"
}
: > "$FIX"
row 1 create  i-1 gamma alpha open gamma
check "doorbell first run fast-forwards without ringing" '"$DB" >/dev/null 2>&1 && [ "$(cat "$SENESCHAL_STATE/cursor")" = 1 ] && [ ! -s "$NLOG" ]'

row 2 comment i-1 gamma alpha open gamma gamma "please look"
row 3 comment i-1 alpha  alpha open gamma alpha  "looking"
row 4 comment i-1 gamma alpha open gamma gamma "also @beta could you weigh in, mail beta@example.com is inert"
row 5 comment i-1 seneschal alpha open gamma seneschal "[Seneschal nudge 00:00 abcd] doorbell receipt"
row 6 update  i-2 gamma beta open alpha
row 7 update  i-3 beta  beta in_review alpha
printf 'alpha\n' > "$NOK"
"$DB" > "$TMP/db.out" 2>"$TMP/db.err"; rc=$?
check "doorbell run exits 0 and advances the cursor to head"  '[ "$rc" = 0 ] && [ "$(cat "$SENESCHAL_STATE/cursor")" = 7 ]'
check "comment rings the assignee, not its author"            'grep -q "^alpha|doorbell: comment by gamma on i-1" "$NLOG" && ! grep -q "^alpha|doorbell: comment by alpha" "$NLOG"'
check "@mention rings beta (email stays inert)"               'grep -q "^beta|doorbell: you were @mentioned by gamma on i-1" "$NLOG"'
check "[Seneschal ...] comments never ring"                   '! grep -q "receipt" "$NLOG"'
check "new assignee is rung"                                  'grep -q "^beta|doorbell: gamma assigned you i-2" "$NLOG"'
check "in_review rings the creator, not the actor"            'grep -q "^alpha|doorbell: i-3 entered review" "$NLOG"'
check "one ring per (seat, issue): alpha rung once for i-1"   '[ "$(grep -c "^alpha|.* on i-1" "$NLOG")" = 1 ]'
check "VERIFIED rings leave the outbox"                       '! grep -q "\"seat\": \"alpha\"" "$SENESCHAL_STATE/outbox.json"'
check "UNVERIFIED rings stay pending with attempt=1"          'python3 -I -c "import json,sys; r=json.load(open(sys.argv[1])); assert {x[\"seat\"] for x in r}=={\"beta\"} and all(x[\"attempt\"]==1 and x[\"last_verdict\"]==\"UNVERIFIED\" for x in r)" "$SENESCHAL_STATE/outbox.json"'

: > "$NLOG"; cp "$SENESCHAL_STATE/outbox.json" "$TMP/outbox.before"
BD_FAIL=1 "$DB" >/dev/null 2>"$TMP/db.err"; rc=$?
check "bd unreachable: exit 1, cursor and outbox unchanged, no nudges" '[ "$rc" = 1 ] && [ "$(cat "$SENESCHAL_STATE/cursor")" = 7 ] && cmp -s "$TMP/outbox.before" "$SENESCHAL_STATE/outbox.json" && [ ! -s "$NLOG" ]'
cp "$SENESCHAL_STATE/issue-state.json" "$TMP/issue-state.before"
BD_TRUNC=1 "$DB" >/dev/null 2>"$TMP/db.err"; rc=$?
check "truncated journal: exit 1, re-baselined to floor-1, says so" '[ "$rc" = 1 ] && [ "$(cat "$SENESCHAL_STATE/cursor")" = 49 ] && grep -q "never seen" "$TMP/db.err"'
check "truncated journal: issue-state cache discarded, outbox kept (J5)" '[ "$(tr -d " \n" < "$SENESCHAL_STATE/issue-state.json")" = "{}" ] && cmp -s "$TMP/outbox.before" "$SENESCHAL_STATE/outbox.json"'
# F12 (clean room 2026-12-09): bd 1.3.1 pretty-prints the truncation object; the stub above now does too.
# A one-line emitter must still be recognised.
echo 7 > "$SENESCHAL_STATE/cursor"; cp -f "$TMP/issue-state.before" "$SENESCHAL_STATE/issue-state.json"
BD_TRUNC1=1 "$DB" >/dev/null 2>"$TMP/db.err"; rc=$?
check "truncated journal, one-line emitter: exit 1, re-baselined to floor-1 (F12 control)" '[ "$rc" = 1 ] && [ "$(cat "$SENESCHAL_STATE/cursor")" = 49 ] && grep -q "never seen" "$TMP/db.err"'
# put the pre-truncation world back so the checks below still have a cache to remember with
echo 7 > "$SENESCHAL_STATE/cursor"; cp -f "$TMP/issue-state.before" "$SENESCHAL_STATE/issue-state.json"

: > "$NLOG"
"$DB" >/dev/null 2>&1
check "pending ring is retried next run (attempt=2)"  'grep -q "^beta|" "$NLOG" && grep -q "\"attempt\": 2" "$SENESCHAL_STATE/outbox.json"'
"$DB" --dry-run > "$TMP/dry.out" 2>/dev/null; : > "$NLOG"
check "--dry-run shows the outbox and nudges nobody"  'grep -q "would ring seat=beta" "$TMP/dry.out" && [ ! -s "$NLOG" ]'
"$DB" --ack beta >/dev/null
check "--ack beta empties its rings"                   '[ "$(cat "$SENESCHAL_STATE/outbox.json" | tr -d " \n")" = "[]" ]'
echo 5 > "$SENESCHAL_STATE/cursor"; printf 'alpha\nbeta\n' > "$NOK"; : > "$NLOG"
"$DB" >/dev/null 2>&1
check "replaying rows after a cursor rollback rings nothing new (issue-state remembers)" '[ ! -s "$NLOG" ] && [ "$(tr -d " \n" < "$SENESCHAL_STATE/outbox.json")" = "[]" ]'

# ---- 12. bedtime release: every refusal, then one real release -------------
REL="$SEATDIR/tools/seneschal/bedtime-release.sh"
LW="$SEATDIR/tools/seneschal/late-word-check.py"
BED="$HOME/.seats/$SEAT.bedtime"
export RELEASE_VERIFY_SEC=4 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@x GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@x
# The seat's home is a git clone with a bare origin.
git init -q -b main "$TMP/origin.git" --bare
( cd "$SEATDIR" && git init -q -b main && git remote add origin "$TMP/origin.git" \
  && mkdir -p brain/diaries && echo "# diary" > "brain/diaries/$SEAT.md" && git add -A && git commit -qm "founding" && git push -q -u origin main ) 2>/dev/null
diary_commit() { ( cd "$SEATDIR" && echo "$1" >> "brain/diaries/$SEAT.md" && git add brain && git commit -qm "diary: $1" && git log -1 --format=%H ); }
other_commit() { ( cd "$SEATDIR" && echo "$1" >> notes.txt && git add notes.txt && git commit -qm "notes: $1" && git log -1 --format=%H ); }
pushit() { ( cd "$SEATDIR" && git push -q origin main ); }
# Clean transcript state: one current session s1.jsonl.
rm -f "$TRDIR"/*.jsonl; entry "$TRDIR/s1.jsonl" "session start"; : > "$INJ"; echo echo > "$MODE"
rm -f "$SOCK"; mksock "$SOCK"
rel() { "$REL" "$SEAT" >"$TMP/rel.out" 2>"$TMP/rel.err"; rc=$?; { echo "== rc=$rc"; cat "$TMP/rel.out" "$TMP/rel.err"; } >> "$TMP/rel.all"; echo $rc; }
# A sentinel's cutoff is its mtime in whole seconds, so a message written in
# the same second counts as AFTER it (fail closed). Step past that here.
sentinel() { sleep 1; printf '%s\n%s\n' "$1" "$2" > "$BED"; }
cleared() { grep -qx '/clear' "$INJ"; }

check "release: no sentinel refuses"            '[ "$(rel)" = 1 ] && grep -q "REFUSED (no-sentinel)" "$TMP/rel.err" && ! cleared'
rm -f "$SOCK"; sentinel 0000000 s1.jsonl
check "release: offline refuses, sentinel kept"  '[ "$(rel)" = 1 ] && grep -q "(offline)" "$TMP/rel.err" && [ -f "$BED" ]'
mksock "$SOCK"
local_sha=$(diary_commit "unpushed"); sentinel "$local_sha" s1.jsonl
check "release: diary commit not on origin -> durable-handoff refusal, kept" '[ "$(rel)" = 1 ] && grep -q "(durable-handoff).*not on origin.s advertised default refs/heads/main" "$TMP/rel.err" && [ -f "$BED" ] && ! cleared'
pushit; notes_sha=$(other_commit "not a diary"); pushit; sentinel "$notes_sha" s1.jsonl
check "release: pushed commit that skips the diary -> durable-handoff refusal" '[ "$(rel)" = 1 ] && grep -q "(durable-handoff).*does not touch" "$TMP/rel.err" && [ -f "$BED" ]'
good_sha=$(diary_commit "goodnight"); pushit
sentinel "$good_sha" "some-other-session.jsonl"
check "release: wrong generation -> wrong-session refusal, kept"  '[ "$(rel)" = 1 ] && grep -q "(wrong-session)" "$TMP/rel.err" && [ -f "$BED" ] && ! cleared'
touch -d "7 hours ago" "$BED"
check "release: orphaned sentinel >6h expires without clearing"  '[ "$(rel)" = 1 ] && grep -q "EXPIRED" "$TMP/rel.err" && [ ! -f "$BED" ] && ! cleared'
sentinel "$good_sha" s1.jsonl; sleep 1; entry "$TRDIR/s1.jsonl" "wait, one more thing"
check "release: human spoke after sentinel -> new-input, sentinel removed, no clear" '[ "$(rel)" = 1 ] && grep -q "new-input" "$TMP/rel.err" && [ ! -f "$BED" ] && ! cleared'
sentinel "$good_sha" s1.jsonl; sleep 1; entry "$TRDIR/s1.jsonl" "[Seneschal nudge 00:00Z abcdef01] doorbell: ping"
echo '{"type":"user","timestamp":"2099-01-01T00:00:00Z","message":"not an object"}' >> "$TRDIR/s1.jsonl"
check "release: unreadable record -> ambiguous refusal, sentinel kept" '[ "$(rel)" = 1 ] && grep -q "(ambiguous)" "$TMP/rel.err" && [ -f "$BED" ] && ! cleared'
# drop the bad line; the Seneschal nudge after the sentinel must NOT count as human
sed -i '$d' "$TRDIR/s1.jsonl"
check "late-word-check: nudge after cutoff is not a human (0)"   'entry "$TMP/n.jsonl" "[Seneschal nudge 00:00Z abcdef01] doorbell: ping"; python3 -I "$LW" "$TMP/n.jsonl" 0; [ $? = 0 ]'
check "late-word-check: tool_result-only user record is not a human" 'f=$TMP/tr.jsonl; python3 -I -c "import json,sys,datetime
ts=datetime.datetime.now(datetime.timezone.utc).isoformat().replace(\"+00:00\",\"Z\")
open(sys.argv[1],\"w\").write(json.dumps({\"type\":\"user\",\"timestamp\":ts,\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"content\":\"x\"}]}})+\"\\n\")" "$f"; python3 -I "$LW" "$f" 0; [ $? = 0 ]'
check "late-word-check: reset_boundary after cutoff is ambiguous (2)" 'printf "%s\n" "{\"type\":\"reset_boundary\",\"timestamp\":\"2099-01-01T00:00:00Z\"}" > "$TMP/rb.jsonl"; python3 -I "$LW" "$TMP/rb.jsonl" 0; [ $? = 2 ]'
echo clearrotate > "$MODE"
check "release: all checks pass -> /clear then CR, sentinel removed, rotation observed" '[ "$(rel)" = 0 ] && cleared && [ ! -f "$BED" ] && grep -q "RELEASED $SEAT sha=$good_sha generation=s1.jsonl rotation=observed new_generation=s9-after-clear.jsonl" "$TMP/rel.out"'
check "release: /clear and CR are separate writes"  '[ "$(sed -n "/^\/clear$/{n;n;p}" "$INJ" | od -An -tx1 | tr -d " \n")" = 0d0a ]'
: > "$INJ"; sentinel "$good_sha" s1.jsonl
check "release: re-dropped old sentinel after rotation cannot clear the new session" '[ "$(rel)" = 1 ] && grep -q "(wrong-session).*sentinel generation=s1.jsonl current=s9-after-clear.jsonl" "$TMP/rel.err" && ! cleared'
rm -f "$BED"; : > "$INJ"; echo swallow > "$MODE"; sentinel "$good_sha" s9-after-clear.jsonl
check "release: no rotation observed is reported, not claimed" '[ "$(rel)" = 0 ] && grep -q "rotation=unobserved" "$TMP/rel.out" && grep -q "confirm by hand" "$TMP/rel.err"'
check "guard: release verb routes to bedtime-release"  'rm -f "$BED"; [ "$(guard release)" = 1 ] && grep -q "REFUSED (no-sentinel)" "$TMP/err"'
check "client: --release routes through the guard"      '"$NUDGE" $SEAT --release >/dev/null 2>"$TMP/c.err"; [ $? = 1 ] && grep -q "no-sentinel" "$TMP/c.err"'

# ---- 13. regressions for the independent review (Justice, 2026-12-09, J1-J12) ----
clear_tr() { find "$TRDIR" -maxdepth 1 -name '*.jsonl' -delete; }
echo echo > "$MODE"; : > "$INJ"; rm -f "$BED" "$BED.partial"
clear_tr; entry "$TRDIR/s1.jsonl" "session start"   # one current session again
# J8: data after the one permitted trailing LF is refused, not truncated.
check "J8: max bytes + LF + one more byte is refused (nothing typed)" '{ head -c 2000 /dev/zero | tr "\0" a; printf "\nB"; } | refused'
check "J8: exactly max bytes + LF is accepted" 'rc=$({ head -c 2000 /dev/zero | tr "\0" a; printf "\n"; } | guard nudge); [ "$rc" = 0 ]'
check "J8: max+1 bytes + LF is refused" '{ head -c 2001 /dev/zero | tr "\0" a; printf "\n"; } | refused'
# J7: the token appearing in a non-user record is not delivery; the framed user record is.
tokof() { sed -n "s/.*token=\([0-9a-f]*\).*/\1/p" "$TMP/out" | head -1; }
append_rec() { # $1 file, $2 token, $3 kind (assistant|toolresult)
    python3 -I -c 'import json,sys,datetime
f,tok,kind=sys.argv[1:4]
ts=datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00","Z")
if kind=="assistant":
    rec={"type":"assistant","timestamp":ts,"message":{"role":"assistant","content":[{"type":"text","text":"unrelated diagnostic token="+tok}]}}
else:
    rec={"type":"user","timestamp":ts,"message":{"role":"user","content":[{"type":"tool_result","content":"[Seneschal nudge 00:00Z "+tok+"] J7 probe"}]}}
open(f,"a").write(json.dumps(rec)+"\n")' "$1" "$2" "$3"
}
echo swallow > "$MODE"
( sleep 2; append_rec "$TRDIR/s1.jsonl" "$(tokof)" assistant ) &
rc=$(printf 'J7 probe\n' | guard nudge); wait
check "J7: token quoted in an assistant record is UNVERIFIED (3)" '[ "$rc" = 3 ] && grep -q "framed line not seen" "$TMP/err" && grep -q "unrelated diagnostic token=$(tokof)" "$TRDIR/s1.jsonl"'
( sleep 2; append_rec "$TRDIR/s1.jsonl" "$(tokof)" toolresult ) &
rc=$(printf 'J7 probe\n' | guard nudge); wait
check "J7: token inside a tool_result user record is UNVERIFIED (3)" '[ "$rc" = 3 ]'
tok_old=$(tokof)
check "J7: a framed user record before the injection offset is not reused" 'printf "%s\n" "{\"type\":\"user\",\"timestamp\":\"2020-01-01T00:00:00Z\",\"message\":{\"role\":\"user\",\"content\":\"[Seneschal nudge 00:00Z $tok_old] J7 probe\"}}" > "$TMP/pre.jsonl"; python3 -I "$SEATDIR/tools/seneschal/nudge-verify.py" "$TMP/pre.jsonl" "$(wc -c < "$TMP/pre.jsonl")" "$tok_old"; [ $? = 1 ]'
echo echo > "$MODE"
check "J7: the framed user record is VERIFIED (positive control)" '[ "$(printf "J7 control\n" | guard nudge)" = 0 ]'

# J2 / J12: the transcript picker never falls back to mtime for a non-empty file.
clear_tr
python3 -I -c 'import json,sys
big={"type":"user","timestamp":"2020-01-01T00:00:00Z","message":{"role":"user","content":"x"*70000}}
open(sys.argv[1],"w").write(json.dumps(big)+"\n")' "$TRDIR/session-a.jsonl"
entry "$TRDIR/session-b.jsonl" "newer session"
sleep 1; touch "$TRDIR/session-a.jsonl"
check "J2: a >64KiB final record with an old timestamp does not win on mtime" '[ "$(basename "$("$CURTR" $SEAT)")" = session-b.jsonl ]'
printf '{"type":"user","timestamp":"not-a-date","message":{"role":"user","content":"x"}}\n' > "$TRDIR/session-c.jsonl"
check "J12: an unparseable timestamp makes selection ambiguous (exit 2, no path)" 'out=$("$CURTR" $SEAT 2>"$TMP/ct.err"); rc=$?; [ "$rc" = 2 ] && [ -z "$out" ] && grep -q "ambiguous" "$TMP/ct.err"'
printf 'garbage not json\n' > "$TRDIR/session-c.jsonl"
check "J2: a non-empty transcript with no timestamped record is ambiguous (2)" '"$CURTR" $SEAT >/dev/null 2>&1; [ $? = 2 ]'
: > "$TRDIR/session-c.jsonl"
check "J2: an EMPTY transcript still falls back to mtime (just-created session)" '[ "$(basename "$("$CURTR" $SEAT)")" = session-c.jsonl ]'
clear_tr; entry "$TRDIR/s1.jsonl" "session start"

# J1: unsupported or boundary-shaped records after the cutoff are ambiguous, not consent.
shape() { printf '%s\n' "$1" > "$TMP/shape.jsonl"; python3 -I "$LW" "$TMP/shape.jsonl" 0 2>/dev/null; echo $?; }
check "J1: system/compact_boundary after cutoff is ambiguous (2)" '[ "$(shape "{\"type\":\"system\",\"subtype\":\"compact_boundary\",\"timestamp\":\"2099-01-01T00:00:00Z\"}")" = 2 ]'
check "J1: unknown record type after cutoff is ambiguous (2)"    '[ "$(shape "{\"type\":\"mystery\",\"timestamp\":\"2099-01-01T00:00:00Z\"}")" = 2 ]'
check "J1 (V8-1 restored): undated unknown record type is ambiguous (2)" '[ "$(shape "{\"type\":\"mystery\"}")" = 2 ]'
check "V8-1: undated record with no type at all is ambiguous (2)" '[ "$(shape "{\"message\":{\"role\":\"user\",\"content\":\"Please do not clear this context.\"}}")" = 2 ]'
check "V8-1: undated unknown type carrying a user message is ambiguous (2)" '[ "$(shape "{\"type\":\"future-input\",\"message\":{\"role\":\"user\",\"content\":\"Please do not clear this context.\"}}")" = 2 ]'
check "V8-1: unknown type with a NUMERIC timestamp is ambiguous (2)" '[ "$(shape "{\"type\":\"mystery\",\"timestamp\":1796817660000}")" = 2 ]'
check "V8-1 control: undated KNOWN metadata type is benign (0)" '[ "$(shape "{\"type\":\"last-prompt\",\"lastPrompt\":\"x\"}")" = 0 ]'
check "F13: undated record with a boundary-shaped type is still ambiguous (2)" '[ "$(shape "{\"type\":\"mystery-compact-marker\"}")" = 2 ]'
check "F13: undated USER record is still ambiguous (2): input must be dated" '[ "$(shape "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"x\"}}")" = 2 ]'
check "J1: assistant record after cutoff is benign (0)"         '[ "$(shape "{\"type\":\"assistant\",\"timestamp\":\"2099-01-01T00:00:00Z\",\"message\":{\"role\":\"assistant\",\"content\":[]}}")" = 0 ]'
# F13 (clean room 2026-12-09): the record types Claude Code 2.1.340 actually writes, several undated.
# An honest sentinel over such a tail must pass; the same tail with one boundary-shaped undated record must not.
F13TAIL='{"type":"user","timestamp":"2000-01-01T00:00:00Z","message":{"role":"user","content":"before cutoff"}}
{"type":"last-prompt","lastPrompt":"before cutoff","leafUuid":"x","sessionId":"s"}
{"type":"data-flow-records","records":[]}
{"type":"mode","mode":"default"}
{"type":"permission-mode","permissionMode":"auto"}
{"type":"atis-latch","v":1}
{"type":"ai-title","title":"t","sessionId":"s"}
{"type":"tools-used","tools":[]}
{"type":"api-request-route","route":"x"}
{"type":"api-request-blob","blob":"x"}
{"type":"api-request-shape","shape":"x"}
{"type":"attachment","attachment":{"type":"x"}}
{"type":"api-request","timestamp":"2099-01-01T00:00:00Z","requestId":"r"}
{"type":"assistant","timestamp":"2099-01-01T00:00:01Z","message":{"role":"assistant","content":[]}}'
check "F13: real Claude Code 2.1.340 record types (undated metadata included) after cutoff are benign (0)" 'printf "%s\n" "$F13TAIL" > "$TMP/f13.jsonl"; python3 -I "$LW" "$TMP/f13.jsonl" 1000000000000000000; [ $? = 0 ]'
check "V8-1 e2e: the real tail plus Justice's four controlled records (unknown undated, typeless, unknown+message, numeric-stamped unknown) is ambiguous (2)" 'printf "%s\n%s\n%s\n%s\n%s\n" "$F13TAIL" "{\"type\":\"mystery\"}" "{\"type\":\"future-input\",\"message\":{\"role\":\"user\",\"content\":\"Please do not clear this context.\"}}" "{\"message\":{\"role\":\"user\",\"content\":\"Please do not clear this context.\"}}" "{\"type\":\"mystery\",\"timestamp\":1796817660000}" > "$TMP/f13e.jsonl"; python3 -I "$LW" "$TMP/f13e.jsonl" 1000000000000000000; [ $? = 2 ]'
check "F13 control: the same tail plus an undated boundary-shaped record is ambiguous (2)" 'printf "%s\n%s\n" "$F13TAIL" "{\"type\":\"compact-boundary-marker\"}" > "$TMP/f13b.jsonl"; python3 -I "$LW" "$TMP/f13b.jsonl" 1000000000000000000; [ $? = 2 ]'
check "F13 control: the same tail plus an unknown DATED record after the cutoff stays ambiguous (2), per J1" 'printf "%s\n%s\n" "$F13TAIL" "{\"type\":\"mystery\",\"timestamp\":\"2099-01-01T00:00:00Z\"}" > "$TMP/f13c.jsonl"; python3 -I "$LW" "$TMP/f13c.jsonl" 1000000000000000000; [ $? = 2 ]'
check "F13: the real tail plus the undated derived-from record (written at a human keystroke, R8.2) is benign (0)" 'printf "%s\n%s\n" "$F13TAIL" "{\"type\":\"derived-from\",\"v\":1,\"sessionId\":\"s\",\"sessions\":[{\"type\":\"claude_code_session\",\"id\":\"p\",\"via\":\"clear\"}]}" > "$TMP/f13d.jsonl"; python3 -I "$LW" "$TMP/f13d.jsonl" 1000000000000000000; [ $? = 0 ]'
check "J1: system record with a benign subtype is benign (0)"   '[ "$(shape "{\"type\":\"system\",\"subtype\":\"informational\",\"timestamp\":\"2099-01-01T00:00:00Z\"}")" = 0 ]'
check "J1: unknown record BEFORE the cutoff is ignored (0)"      'printf "%s\n" "{\"type\":\"mystery\",\"timestamp\":\"2000-01-01T00:00:00Z\"}" > "$TMP/shape.jsonl"; python3 -I "$LW" "$TMP/shape.jsonl" 4102444800000000000; [ $? = 0 ]'
# ...and end to end: a valid sentinel plus a compact_boundary after it must not release.
rm -f "$SOCK"; mksock "$SOCK"; : > "$INJ"; echo clearrotate > "$MODE"
sentinel "$good_sha" s1.jsonl; sleep 1
printf '{"type":"system","subtype":"compact_boundary","timestamp":"%s"}\n' "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" >> "$TRDIR/s1.jsonl"
check "J1: release with a compact_boundary after the sentinel -> ambiguous, kept, no clear" '[ "$(rel)" = 1 ] && grep -q "(ambiguous)" "$TMP/rel.err" && [ -f "$BED" ] && ! cleared'
sed -i '$d' "$TRDIR/s1.jsonl"; rm -f "$BED"

# J11: a human message earlier in the same second as the sentinel is BEFORE it.
clear_tr; entry "$TRDIR/s1.jsonl" "session start"
python3 -I -c 'import json,sys,datetime,os,time
f=sys.argv[1]; now=time.time(); base=int(now)+1
time.sleep(base-now)                      # start of a fresh second T
ts=datetime.datetime.fromtimestamp(base+0.1,datetime.timezone.utc).isoformat(timespec="milliseconds").replace("+00:00","Z")
open(f,"a").write(json.dumps({"type":"user","timestamp":ts,"message":{"role":"user","content":"last human word"}})+"\n")
bed=sys.argv[2]; open(bed,"w").write(sys.argv[3]+"\ns1.jsonl\n")
os.utime(bed,(base+0.9,base+0.9))          # sentinel at T+0.9' "$TRDIR/s1.jsonl" "$BED" "$good_sha"
: > "$INJ"
check "J11: human at T+0.1, sentinel at T+0.9 -> releases (not new-input)" '[ "$(rel)" = 0 ] && cleared && [ ! -f "$BED" ]'
clear_tr; entry "$TRDIR/s1.jsonl" "session start"

# J12: with the current generation unknown, an old sentinel is kept, not expired.
: > "$INJ"; sentinel "$good_sha" s1.jsonl; touch -d "7 hours ago" "$BED"
printf '{"type":"user","timestamp":"not-a-date","message":{"role":"user","content":"x"}}\n' > "$TRDIR/broken.jsonl"
check "J12: ambiguous transcript selection + 7h-old sentinel -> ambiguous refusal, sentinel KEPT" '[ "$(rel)" = 1 ] && grep -q "(ambiguous).*cannot choose" "$TMP/rel.err" && [ -f "$BED" ] && ! cleared'
rm -f "$TRDIR/broken.jsonl" "$BED"

# J10: a failed CR after /clear is PARTIAL (exit 4), consent kept, resumed with CR only.
cat > "$TMP/bin/dtach.fail-cr" <<EOF
#!/bin/sh
data=\$(cat; printf x); data=\${data%x}
printf '%s' "\$data" >> "$INJ"; printf '\n--\n' >> "$INJ"
[ "\$data" = "\$(printf '\r')" ] && exit 1
exit 0
EOF
chmod +x "$TMP/bin/dtach.fail-cr"; mv -f "$TMP/bin/dtach" "$TMP/bin/dtach.real"; cp -f "$TMP/bin/dtach.fail-cr" "$TMP/bin/dtach"
: > "$INJ"; sentinel "$good_sha" s1.jsonl
check "J10: CR write failure -> PARTIAL exit 4, sentinel kept, marker names the request" '[ "$(rel)" = 4 ] && grep -q "PARTIAL" "$TMP/rel.err" && [ -f "$BED" ] && grep -q "^$good_sha s1.jsonl [0-9a-f]\{64\} [0-9]\{10,\}$" "$BED.partial" && cleared'
mv -f "$TMP/bin/dtach.real" "$TMP/bin/dtach"; : > "$INJ"; echo clearrotate > "$MODE"
check "J10/V3-7: next pass refuses (partial), types nothing, keeps consent; no automatic resume" '[ "$(rel)" = 1 ] && grep -q "REFUSED (partial).*THIS request.*manual recovery" "$TMP/rel.err" && [ "$(inj_count)" = 0 ] && [ -f "$BED" ] && [ -f "$BED.partial" ]'
# V3-7: a marker from another request (another generation) is never resumed as this one
printf '%s\n' "$good_sha session-zz.jsonl 0000000000000000000000000000000000000000000000000000000000000000" > "$BED.partial"
check "V3-7: marker from a different request -> refused (partial), nothing typed, consent kept" '[ "$(rel)" = 1 ] && grep -q "REFUSED (partial).*different request" "$TMP/rel.err" && [ "$(inj_count)" = 0 ] && [ -f "$BED" ]'
rm -f "$BED.partial"
check "J10: after manual recovery (marker removed) the same request releases normally" '[ "$(rel)" = 0 ] && cleared && [ ! -f "$BED" ] && [ ! -f "$BED.partial" ] && grep -q "rotation=observed" "$TMP/rel.out"'
rm -f "$TRDIR/s9-after-clear.jsonl"

# J9: durability follows the default branch origin advertises NOW, not a cached origin/HEAD.
( cd "$SEATDIR" && git checkout -q -b replacement "$(git rev-parse HEAD~1)" 2>/dev/null && git push -q origin replacement && git checkout -q main ) 2>/dev/null
git -C "$TMP/origin.git" symbolic-ref HEAD refs/heads/replacement
git -C "$TMP/origin.git" branch -D main >/dev/null 2>&1
( cd "$SEATDIR" && git fetch -q origin 2>/dev/null )   # ordinary fetch: cached origin/HEAD still says main
: > "$INJ"; sentinel "$good_sha" s1.jsonl
check "J9: remote default moved to a branch without the diary commit -> durable-handoff refusal" '[ "$(rel)" = 1 ] && grep -q "(durable-handoff).*refs/heads/replacement" "$TMP/rel.err" && [ -f "$BED" ] && ! cleared'
rm -f "$BED"
( cd "$SEATDIR" && git push -q origin main ) 2>/dev/null; git -C "$TMP/origin.git" symbolic-ref HEAD refs/heads/main

# J6, behaviour level: an OFFLINE seat with a pending ring is woken by the doorbell
# itself through the real nudge.sh and guard (no nudge stub), the framed line lands
# as a USER record in its transcript, the verdict is VERIFIED and the ring leaves
# the outbox. The stub-forwarding check is not kept as a permanent assertion.
: > "$FIX"; echo '[]' > "$SENESCHAL_STATE/outbox.json"; echo '{}' > "$SENESCHAL_STATE/issue-state.json"; echo 0 > "$SENESCHAL_STATE/cursor"
printf 'alpha\nbeta\ntestseat\n' > "$SENESCHAL_SEATS"
row 1 comment i-7 gamma testseat open gamma gamma "wake up and look"
rm -f "$SOCK"; clear_tr; entry "$TRDIR/s1.jsonl" "session start"; echo echo > "$MODE"; : > "$INJ"
env -u SENESCHAL_NUDGE "$DB" > "$TMP/db6.out" 2>"$TMP/db6.err"; rc=$?
check "J6: offline seat -> doorbell wakes it (socket created) and delivers" '[ "$rc" = 0 ] && [ -S "$SOCK" ] && grep -q "^delivered seat=testseat issue=i-7 token=[0-9a-f]\{8\}" "$TMP/db6.out"'
check "J6: the ring is a framed USER record in the seat transcript" 'tok=$(sed -n "s/.*token=\([0-9a-f]*\).*/\1/p" "$TMP/db6.out" | head -1); python3 -I "$SEATDIR/tools/seneschal/nudge-verify.py" "$TRDIR/s1.jsonl" 0 "$tok" && grep -q "doorbell: comment by gamma on i-7" "$TRDIR/s1.jsonl"'
check "J6: VERIFIED ring left the outbox" '[ "$(tr -d " \n" < "$SENESCHAL_STATE/outbox.json")" = "[]" ]'
printf 'alpha\nbeta\n' > "$SENESCHAL_SEATS"; echo 7 > "$SENESCHAL_STATE/cursor"

# J4: existing state that cannot be read stops the run with nothing changed.
: > "$NLOG"; echo 7 > "$SENESCHAL_STATE/cursor"; echo '[]' > "$SENESCHAL_STATE/outbox.json"
row 11 comment i-1 gamma alpha open gamma gamma "new word at seq 11"
echo "seven" > "$SENESCHAL_STATE/cursor"
"$DB" >/dev/null 2>"$TMP/db.err"; rc=$?
check "J4: non-numeric cursor -> exit 1, cursor untouched, no fast-forward, no ring" '[ "$rc" = 1 ] && [ "$(cat "$SENESCHAL_STATE/cursor")" = seven ] && [ ! -s "$NLOG" ] && grep -q "unreadable state" "$TMP/db.err"'
echo 7 > "$SENESCHAL_STATE/cursor"
printf '[{"seat":"beta","issue":"i-9","reason":"r","seq":9,"attempt":1}]\n' > "$SENESCHAL_STATE/outbox.json"
chmod 000 "$SENESCHAL_STATE/outbox.json"
"$DB" >/dev/null 2>"$TMP/db.err"; rc=$?
chmod 644 "$SENESCHAL_STATE/outbox.json"
check "J4: unreadable outbox -> exit 1, outbox not replaced, cursor untouched, no ring" '[ "$rc" = 1 ] && grep -q "i-9" "$SENESCHAL_STATE/outbox.json" && [ "$(cat "$SENESCHAL_STATE/cursor")" = 7 ] && [ ! -s "$NLOG" ]'
echo 'not json' > "$SENESCHAL_STATE/issue-state.json"
"$DB" >/dev/null 2>"$TMP/db.err"; rc=$?
check "J4: corrupt issue-state -> exit 1, nothing changed" '[ "$rc" = 1 ] && [ "$(cat "$SENESCHAL_STATE/cursor")" = 7 ] && grep -q "i-9" "$SENESCHAL_STATE/outbox.json"'
echo '{}' > "$SENESCHAL_STATE/issue-state.json"
: > "$NLOG"; printf 'alpha\nbeta\n' > "$NOK"; "$DB" >/dev/null 2>&1
check "J4 control: with readable state the seq-11 comment rings alpha" 'grep -q "^alpha|doorbell: comment by gamma on i-1" "$NLOG"'

# J5: a journal truncation discards the issue-state cache; a retained in_review event rings.
: > "$FIX"; : > "$NLOG"
row 50 update i-50 beta beta in_review alpha
echo 49 > "$SENESCHAL_STATE/cursor"; echo '{"i-50":{"assignee":"beta","status":"in_review"}}' > "$SENESCHAL_STATE/issue-state.json"
BD_TRUNC=1 "$DB" >/dev/null 2>&1
check "J5: re-baseline clears issue-state and keeps the cursor at floor-1" '[ "$(tr -d " \n" < "$SENESCHAL_STATE/issue-state.json")" = "{}" ] && [ "$(cat "$SENESCHAL_STATE/cursor")" = 49 ]'
"$DB" >/dev/null 2>&1
check "J5: the retained in_review event rings the creator after re-baseline" 'grep -q "^alpha|doorbell: i-50 entered review" "$NLOG"'

# V8-2: NO cursor over a PRUNED journal is bootstrap, not recovery: fast-forward to head,
# ring nothing for the retained window, keep pending rings; a genuinely later event still rings.
: > "$FIX"; : > "$NLOG"; : > "$NOK"
row 60 update i-60 beta beta in_review alpha
echo '[{"seat":"beta","issue":"i-parked","reason":"parked","seq":3,"attempt":1}]' > "$SENESCHAL_STATE/outbox.json"
echo '{"i-60":{"assignee":"beta","status":"in_review"}}' > "$SENESCHAL_STATE/issue-state.json"
rm -f "$SENESCHAL_STATE/cursor"
BD_TRUNC=1 "$DB" >/dev/null 2>"$TMP/db.err"; rc=$?
check "V8-2: missing cursor + pruned journal -> exit 0, cursor at head (60), cache discarded, says fast-forward" '[ "$rc" = 0 ] && [ "$(cat "$SENESCHAL_STATE/cursor")" = 60 ] && [ "$(tr -d " \n" < "$SENESCHAL_STATE/issue-state.json")" = "{}" ] && grep -q "fast-forwarding" "$TMP/db.err"'
"$DB" >/dev/null 2>&1
check "V8-2: the retained seq-60 review event does NOT ring after bootstrap (no new event occurred)" '! grep -q "i-60" "$NLOG" && [ "$(cat "$SENESCHAL_STATE/cursor")" = 60 ]'
check "V8-2: the parked ring survived bootstrap and was retried" 'grep -q "\"issue\": \"i-parked\"" "$SENESCHAL_STATE/outbox.json" && grep -q "^beta|.*parked" "$NLOG"'
row 61 update i-61 beta beta in_review alpha
"$DB" >/dev/null 2>&1
check "V8-2: a genuinely later event (seq 61) still rings its creator" 'grep -q "^alpha|doorbell: i-61 entered review" "$NLOG" && [ "$(cat "$SENESCHAL_STATE/cursor")" = 61 ]'
rm -f "$SENESCHAL_STATE/cursor"
BD_TRUNC=1 "$DB" --dry-run >/dev/null 2>&1; rc=$?
check "V8-2: --dry-run bootstrap over a pruned journal writes no cursor" '[ "$rc" = 0 ] && [ ! -f "$SENESCHAL_STATE/cursor" ]'
echo 49 > "$SENESCHAL_STATE/cursor"; echo '{"i-60":{"assignee":"beta","status":"in_review"}}' > "$SENESCHAL_STATE/issue-state.json"
BD_TRUNC=1 "$DB" >/dev/null 2>&1; rc=$?
check "V8-2 control: an ESTABLISHED cursor below the floor still re-baselines to floor-1 with exit 1" '[ "$rc" = 1 ] && [ "$(cat "$SENESCHAL_STATE/cursor")" = 49 ]'

# J3: an overlapping poll does not replace the outbox under a running delivery.
: > "$FIX"; : > "$NLOG"; echo '[]' > "$SENESCHAL_STATE/outbox.json"; echo '{}' > "$SENESCHAL_STATE/issue-state.json"; echo 0 > "$SENESCHAL_STATE/cursor"
row 1 comment i-1 gamma alpha open gamma gamma "ring one"
printf 'alpha\n' > "$NOK"; echo 3 > "$TMP/nslow"
"$DB" >"$TMP/dbA.out" 2>&1 & pidA=$!
sleep 1
row 2 comment i-2 gamma beta open gamma gamma "ring two"
"$DB" >"$TMP/dbB.out" 2>"$TMP/dbB.err"; rcB=$?
wait $pidA
check "J3: the overlapping poll exits 75 busy and changes nothing" '[ "$rcB" = 75 ] && grep -q busy "$TMP/dbB.err" && [ "$(cat "$SENESCHAL_STATE/cursor")" = 1 ]'
: > "$TMP/nslow"; "$DB" >/dev/null 2>&1
check "J3: the next poll admits ring two; nothing was lost" 'grep -q "^beta|doorbell: comment by gamma on i-2" "$NLOG" && grep -q "\"issue\": \"i-2\"" "$SENESCHAL_STATE/outbox.json" && [ "$(cat "$SENESCHAL_STATE/cursor")" = 2 ]'
check "J3: --ack also takes the lock" 'exec 9>"$SENESCHAL_STATE/lock"; flock -n 9; "$DB" --ack beta >/dev/null 2>"$TMP/ack.err"; rc=$?; exec 9>&-; [ "$rc" = 75 ] && grep -q "\"issue\": \"i-2\"" "$SENESCHAL_STATE/outbox.json"'

# ---- 14. regressions for the v3 re-review (Justice, 2026-12-09, V3-1..V3-11) ----
# V3-1: deleting the cursor (manual re-baseline) also discards the issue-state cache.
: > "$FIX"; : > "$NLOG"; echo '[]' > "$SENESCHAL_STATE/outbox.json"
echo '{"i-60":{"assignee":"beta","status":"in_review"}}' > "$SENESCHAL_STATE/issue-state.json"; rm -f "$SENESCHAL_STATE/cursor"
row 60 update i-60 beta beta open alpha
"$DB" >/dev/null 2>&1
check "V3-1: first run after cursor deletion fast-forwards AND resets issue-state" '[ "$(cat "$SENESCHAL_STATE/cursor")" = 60 ] && [ "$(tr -d " \n" < "$SENESCHAL_STATE/issue-state.json")" = "{}" ] && [ ! -s "$NLOG" ]'
row 61 update i-60 beta beta in_review alpha; printf 'alpha\nbeta\n' > "$NOK"
"$DB" >/dev/null 2>&1
check "V3-1: the retained re-entry into review after re-baseline rings the creator" 'grep -q "^alpha|doorbell: i-60 entered review" "$NLOG"'
# V3-5: --dry-run --ack is refused and writes nothing.
printf '[{"seat":"alpha","issue":"i-5","reason":"r","seq":5,"attempt":1}]\n' > "$SENESCHAL_STATE/outbox.json"
"$DB" --dry-run --ack alpha >/dev/null 2>"$TMP/db.err"; rc=$?
check "V3-5: --dry-run --ack -> exit 2, outbox untouched" '[ "$rc" = 2 ] && grep -q incompatible "$TMP/db.err" && grep -q "i-5" "$SENESCHAL_STATE/outbox.json"'
"$DB" --ack --dry-run alpha >/dev/null 2>&1; rc=$?
check "V3-5: order of the flags does not matter" '[ "$rc" = 2 ] && grep -q "i-5" "$SENESCHAL_STATE/outbox.json"'
echo '[]' > "$SENESCHAL_STATE/outbox.json"
# V3-6: a blank or whitespace-only existing cursor is bad state, not sequence zero.
: > "$NLOG"; : > "$SENESCHAL_STATE/cursor"
"$DB" >/dev/null 2>"$TMP/db.err"; rc=$?
check "V3-6: zero-byte cursor -> exit 1, no replay, no wake, cursor untouched" '[ "$rc" = 1 ] && [ ! -s "$NLOG" ] && [ ! -s "$SENESCHAL_STATE/cursor" ] && grep -q "blank" "$TMP/db.err"'
printf ' \n\t\n' > "$SENESCHAL_STATE/cursor"
"$DB" >/dev/null 2>"$TMP/db.err"; rc=$?
check "V3-6: whitespace-only cursor -> exit 1, no replay" '[ "$rc" = 1 ] && [ ! -s "$NLOG" ] && [ "$(wc -c < "$SENESCHAL_STATE/cursor")" = 4 ]'
echo 61 > "$SENESCHAL_STATE/cursor"

# V3-4: Unicode line separators inside a JSON string are text, not record boundaries.
clear_tr
python3 -I -c 'import json,sys
A,B=sys.argv[1:3]
open(A,"w").write(json.dumps({"type":"user","timestamp":"2026-01-01T00:00:01Z","message":{"role":"user","content":"a"}})+"\n")
with open(B,"w",encoding="utf-8") as f:
    f.write(json.dumps({"type":"user","timestamp":"2026-01-01T00:00:00Z","message":{"role":"user","content":"b0"}})+"\n")
    f.write(json.dumps({"type":"user","timestamp":"2026-01-01T00:00:02Z","message":{"role":"user","content":"line sep and\u0085nel"}},ensure_ascii=False)+"\n")' "$TRDIR/session-a.jsonl" "$TRDIR/session-b.jsonl"
check "V3-4: literal U+2028/U+2029/U+0085 inside a record do not split it; B (newest) wins" '[ "$(basename "$("$CURTR" $SEAT)")" = session-b.jsonl ]'
# V3-10: an input record with a null/empty timestamp cannot borrow an older record's rank.
python3 -I -c 'import json,sys
B=sys.argv[1]
open(B,"w").write(json.dumps({"type":"user","timestamp":"2026-01-01T00:00:00Z","message":{"role":"user","content":"b0"}})+"\n"+json.dumps({"type":"user","timestamp":None,"message":{"role":"user","content":"undated input"}})+"\n")' "$TRDIR/session-b.jsonl"
check "V3-10: user record with timestamp=null -> ambiguous (2), nothing chosen" '"$CURTR" $SEAT >"$TMP/ct.out" 2>"$TMP/ct.err"; [ $? = 2 ] && [ ! -s "$TMP/ct.out" ] && grep -q "input record without a timestamp" "$TMP/ct.err"'
python3 -I -c 'import json,sys
B=sys.argv[1]
open(B,"w").write(json.dumps({"type":"user","timestamp":"2026-01-01T00:00:00Z","message":{"role":"user","content":"b0"}})+"\n"+json.dumps({"type":"user","timestamp":"","message":{"role":"user","content":"undated input"}})+"\n")' "$TRDIR/session-b.jsonl"
check "V3-10: user record with timestamp=\"\" -> ambiguous (2)" '"$CURTR" $SEAT >/dev/null 2>&1; [ $? = 2 ]'
python3 -I -c 'import json,sys
B=sys.argv[1]
open(B,"w").write(json.dumps({"type":"user","timestamp":"2026-01-01T00:00:03Z","message":{"role":"user","content":"b1"}})+"\n"+json.dumps({"type":"file-history-snapshot","snapshot":{}})+"\n")' "$TRDIR/session-b.jsonl"
check "V3-10 control: undated NON-input metadata after a dated record is skipped; B wins" '[ "$(basename "$("$CURTR" $SEAT)")" = session-b.jsonl ]'
# V3-11: two generations tied at the newest timestamp are ambiguous, not filename-ordered.
python3 -I -c 'import json,sys
for p in sys.argv[1:]:
    open(p,"w").write(json.dumps({"type":"user","timestamp":"2026-01-01T00:00:05.000Z","message":{"role":"user","content":"same"}})+"\n")' "$TRDIR/session-a.jsonl" "$TRDIR/session-b.jsonl"
check "V3-11: equal newest timestamps -> ambiguous (2), names both files" '"$CURTR" $SEAT >"$TMP/ct.out" 2>"$TMP/ct.err"; [ $? = 2 ] && [ ! -s "$TMP/ct.out" ] && grep -q "tied.*session-a.jsonl.*session-b.jsonl" "$TMP/ct.err"'
python3 -I -c 'import json,sys
open(sys.argv[1],"a").write(json.dumps({"type":"user","timestamp":"2026-01-01T00:00:05.001Z","message":{"role":"user","content":"later"}})+"\n")' "$TRDIR/session-b.jsonl"
check "V3-11 control: one millisecond later breaks the tie" '[ "$(basename "$("$CURTR" $SEAT)")" = session-b.jsonl ]'
clear_tr; entry "$TRDIR/s1.jsonl" "session start"

# V3-9: the boundary gate runs before any user-record exemption.
check "V3-9: isMeta user record with subtype compact_boundary after cutoff -> ambiguous (2)" '[ "$(shape "{\"type\":\"user\",\"isMeta\":true,\"subtype\":\"compact_boundary\",\"timestamp\":\"2099-01-01T00:00:00Z\",\"message\":{\"role\":\"user\",\"content\":\"x\"}}")" = 2 ]'
check "V3-9: tool_result-only user record with a reset-shaped subtype -> ambiguous (2)" '[ "$(shape "{\"type\":\"user\",\"subtype\":\"reset_boundary\",\"timestamp\":\"2099-01-01T00:00:00Z\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"content\":\"x\"}]}}")" = 2 ]'
check "V3-9: Seneschal-prefixed user record with a boundary subtype -> ambiguous (2)" '[ "$(shape "{\"type\":\"user\",\"subtype\":\"clear\",\"timestamp\":\"2099-01-01T00:00:00Z\",\"message\":{\"role\":\"user\",\"content\":\"[Seneschal nudge 00:00Z abcdef01] x\"}}")" = 2 ]'
check "V3-9 control: plain isMeta user record after cutoff stays benign (0)" '[ "$(shape "{\"type\":\"user\",\"isMeta\":true,\"timestamp\":\"2099-01-01T00:00:00Z\",\"message\":{\"role\":\"user\",\"content\":\"x\"}}")" = 0 ]'
# V3-8: the cutoff is never rounded into the future; same-millisecond input counts as after.
lwms() { # $1 record ms offset within second T, $2 cutoff ns offset -> late-word rc
    python3 -I -c 'import json,sys,datetime
f,ms=sys.argv[1],int(sys.argv[2]); T=1700000000
ts=datetime.datetime.fromtimestamp(T+ms/1000,datetime.timezone.utc).isoformat(timespec="milliseconds").replace("+00:00","Z")
open(f,"w").write(json.dumps({"type":"user","timestamp":ts,"message":{"role":"user","content":"h"}})+"\n")' "$TMP/ms.jsonl" "$1"
    python3 -I "$LW" "$TMP/ms.jsonl" $(( 1700000000 * 1000000000 + $2 )); echo $?
}
check "V3-8: human at T+0.901, sentinel at T+0.9006 -> after (1), not rounded away" '[ "$(lwms 901 900600000)" = 1 ]'
check "V3-8: human at T+0.900, sentinel at T+0.9006 (same ms) -> after (1), fail closed" '[ "$(lwms 900 900600000)" = 1 ]'
check "V3-8: human at T+0.899, sentinel at T+0.9006 -> before (0)" '[ "$(lwms 899 900600000)" = 0 ]'
check "V3-8: human at T+0.100, sentinel at T+0.900 -> before (0)" '[ "$(lwms 100 900000000)" = 0 ]'

# V3-2 / V3-3: one request, one flight. A `git` wrapper slows ls-remote so a
# second actor can act while a release is mid-check.
REALGIT=$(command -v git)
cat > "$TMP/bin/git" <<EOF
#!/bin/sh
[ "\$3" = ls-remote ] && [ -f "$TMP/slowgit" ] && sleep 3
exec "$REALGIT" "\$@"
EOF
chmod +x "$TMP/bin/git"
rm -f "$SOCK"; mksock "$SOCK"; : > "$INJ"; echo clearrotate > "$MODE"; rm -f "$BED" "$BED.partial"
unpushed_sha=$(diary_commit "late thought, not pushed")
sentinel "$good_sha" s1.jsonl; : > "$TMP/slowgit"
"$REL" "$SEAT" >"$TMP/relA.out" 2>"$TMP/relA.err" & pidA=$!
sleep 1; printf '%s\n%s\n' "$unpushed_sha" s1.jsonl > "$BED"     # the seat replaces its request mid-check
wait $pidA; rcA=$?
check "V3-2: sentinel replaced during the checks -> REFUSED (request-changed), nothing typed, new sentinel untouched" '[ "$rcA" = 1 ] && grep -q "REFUSED (request-changed)" "$TMP/relA.err" && ! cleared && [ "$(sed -n 1p "$BED")" = "$unpushed_sha" ]'
rm -f "$TMP/slowgit"
check "V3-2: the replacement request is then judged on its own (unpushed -> durable-handoff)" '[ "$(rel)" = 1 ] && grep -q "(durable-handoff).*not on origin" "$TMP/rel.err" && ! cleared'
rm -f "$BED"; ( cd "$SEATDIR" && git reset -q --hard "$good_sha" )
sentinel "$good_sha" s1.jsonl; : > "$TMP/slowgit"; : > "$INJ"
"$REL" "$SEAT" >"$TMP/relA.out" 2>"$TMP/relA.err" & pidA=$!
sleep 1; "$REL" "$SEAT" >"$TMP/relB.out" 2>"$TMP/relB.err"; rcB=$?
wait $pidA; rcA=$?
check "V3-3: a concurrent release is REFUSED (busy) while the first holds the lock" '[ "$rcB" = 1 ] && grep -q "REFUSED (busy)" "$TMP/relB.err"'
check "V3-3: the first release completes alone: exactly one /clear and one CR typed, sentinel consumed" '[ "$rcA" = 0 ] && grep -q "RELEASED" "$TMP/relA.out" && [ "$(grep -cx "/clear" "$INJ")" = 1 ] && [ "$(inj_count)" = 2 ] && [ ! -f "$BED" ]'
rm -f "$TMP/slowgit" "$TMP/bin/git" "$TRDIR/s9-after-clear.jsonl"
check "V3-3: after consumption a late caller finds no request (no-sentinel), types nothing" ': > "$INJ"; [ "$(rel)" = 1 ] && grep -q "(no-sentinel)" "$TMP/rel.err" && ! cleared'

# ---- 15. regressions for the v4 bounded check (Justice, 2026-12-09, V4-1, V4-2) ----
# V4-1: an unreadable record in ANY candidate transcript makes the selection ambiguous.
clear_tr
python3 -I -c 'import json,sys
A,B=sys.argv[1:3]
open(A,"w").write(json.dumps({"type":"user","timestamp":"2026-01-01T00:00:01Z","message":{"role":"user","content":"a"}})+"\n")
with open(B,"wb") as f:
    f.write((json.dumps({"type":"user","timestamp":"2026-01-01T00:00:00Z","message":{"role":"user","content":"b0"}})+"\n").encode())
    f.write(b"{\"type\":\"user\",\"timestamp\":\"2026-01-01T00:00:02Z\",\"message\":{\"role\":\"user\",\"con")   # truncated newest record' "$TRDIR/session-a.jsonl" "$TRDIR/session-b.jsonl"
check "V4-1: truncated newest record in B -> ambiguous (2), A is NOT chosen" '"$CURTR" $SEAT >"$TMP/ct.out" 2>"$TMP/ct.err"; [ $? = 2 ] && [ ! -s "$TMP/ct.out" ] && grep -q "unreadable record.*session-b" "$TMP/ct.err"'
python3 -I -c 'import json,sys
B=sys.argv[1]
with open(B,"wb") as f:
    f.write((json.dumps({"type":"user","timestamp":"2026-01-01T00:00:00Z","message":{"role":"user","content":"b0"}})+"\n").encode())
    f.write(b"{\"type\":\"user\",\"timestamp\":\"2026-01-01T00:00:02Z\",\"message\":{\"role\":\"user\",\"content\":\"\xff\xfe bad utf8\"}}\n")' "$TRDIR/session-b.jsonl"
check "V4-1: invalid UTF-8 record in B -> ambiguous (2)" '"$CURTR" $SEAT >/dev/null 2>&1; [ $? = 2 ]'
printf '%s\n' '{"type":"user","timestamp":"2026-01-01T00:00:00Z","message":{"role":"user","content":"b0"}}' '["not","an","object"]' > "$TRDIR/session-b.jsonl"
check "V4-1: non-object JSON record in B -> ambiguous (2)" '"$CURTR" $SEAT >/dev/null 2>&1; [ $? = 2 ]'
# end to end: an old sentinel for A must not clear while B is unreadable
rm -f "$SOCK"; mksock "$SOCK"; : > "$INJ"; echo clearrotate > "$MODE"; rm -f "$BED" "$BED.partial"
printf '%s\n' '{"type":"user","timestamp":"2026-01-01T00:00:00Z","message":{"role":"user","content":"b0"}}' > "$TRDIR/session-b.jsonl"; printf '{"type":"user","timestamp":"2026-01-01T00:00:02Z","mess' >> "$TRDIR/session-b.jsonl"
sentinel "$good_sha" session-a.jsonl
check "V4-1: release with A's sentinel while B is unreadable -> REFUSED (ambiguous), kept, no clear" '[ "$(rel)" = 1 ] && grep -q "(ambiguous).*cannot choose" "$TMP/rel.err" && [ -f "$BED" ] && ! cleared'
rm -f "$BED"; clear_tr; entry "$TRDIR/s1.jsonl" "session start"

# V4-2 (a): a replacement sentinel written during the CR call is not consumed.
cat > "$TMP/bin/dtach.replace-on-cr" <<EOF
#!/bin/sh
data=\$(cat; printf x); data=\${data%x}
printf '%s' "\$data" >> "$INJ"; printf '\n--\n' >> "$INJ"
if [ "\$data" = "\$(printf '\r')" ]; then printf 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\nsession-b.jsonl\n' > "$BED"; fi
exit 0
EOF
chmod +x "$TMP/bin/dtach.replace-on-cr"; mv -f "$TMP/bin/dtach" "$TMP/bin/dtach.real"; cp -f "$TMP/bin/dtach.replace-on-cr" "$TMP/bin/dtach"
: > "$INJ"; sentinel "$good_sha" s1.jsonl
check "V4-2a: sentinel replaced during the CR -> RELEASED for A, replacement B left in place, marker gone, note printed" '[ "$(rel)" = 0 ] && cleared && [ "$(sed -n 2p "$BED")" = session-b.jsonl ] && [ ! -f "$BED.partial" ] && grep -q "replaced after the keystrokes.*left in place" "$TMP/rel.err"'
mv -f "$TMP/bin/dtach.real" "$TMP/bin/dtach"; rm -f "$BED"
# V4-2 (b): same bytes, later mtime, is a different request (its own cutoff).
cat > "$TMP/bin/git" <<EOF
#!/bin/sh
[ "\$3" = ls-remote ] && [ -f "$TMP/slowgit" ] && sleep 3
exec "$REALGIT" "\$@"
EOF
chmod +x "$TMP/bin/git"
: > "$INJ"; echo clearrotate > "$MODE"; sentinel "$good_sha" s1.jsonl; : > "$TMP/slowgit"
"$REL" "$SEAT" >"$TMP/relA.out" 2>"$TMP/relA.err" & pidA=$!
sleep 0.5; entry "$TRDIR/s1.jsonl" "one more human word"
sleep 1; printf '%s\n%s\n' "$good_sha" s1.jsonl > "$BED"          # renewed consent: same bytes, later mtime
wait $pidA; rcA=$?
check "V4-2b: renewed sentinel (same bytes, later mtime) during the checks -> REFUSED (request-changed), kept, nothing typed" '[ "$rcA" = 1 ] && grep -q "REFUSED (request-changed)" "$TMP/relA.err" && [ -f "$BED" ] && ! cleared'
rm -f "$TMP/slowgit" "$TMP/bin/git"
check "V4-2b control: the renewed request is judged by its own cutoff (human word is before it) -> RELEASED" '[ "$(rel)" = 0 ] && cleared && [ ! -f "$BED" ]'
rm -f "$TRDIR/s9-after-clear.jsonl"

echo; echo "passed $PASS, failed $FAIL"
[ "$FAIL" = 0 ]
