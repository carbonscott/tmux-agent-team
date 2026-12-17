#!/bin/bash
# The branch line: `team status`, `team wait` and the brief after a compaction tell an agent about
# its own unsubmitted work, "your branch: N commits not on main, the oldest <age> old ...": the
# commits reachable from its workspace's HEAD that are not on central.git's main. It reports and
# never refuses: it is never in a reply whose exit status is not 0, and a broken or hostile
# workspace gives no line and no delay.
. "$(dirname "$0")/../lib.sh"
hookcmd() { python3 -c "import json, sys; print(json.load(open(sys.argv[1]))['hooks']['SessionStart'][0]['hooks'][0]['command'])" "$W/harness/settings/$1.json"; }
fire() { echo "{\"session_id\": \"$2\", \"source\": \"compact\"}" | sh -c "$(hookcmd "$1")"; }
# commit <agent> <file> <content> [seconds ago]: one commit in the agent's workspace, its committer time set back
commit() { as "$1" sh -c 'mkdir -p out && echo "$2" > "out/$1" && git add -A out &&
  GIT_COMMITTER_DATE="$(( $(date +%s) - $3 )) +0000" git commit -q -m "$1"' sh "$2" "$3" "${4:-0}"; }
line() { as "$1" team status | grep '^your branch:'; }
AGE='[0-9]+ (s|min|h|d)( [0-9]+ (min|h))?'

mk_workdir lead h1 h2; setup_wd; launch >/dev/null 2>&1; start_gateway

# 0 commits
out=$(as h1 team status); rc=$?
check "nothing unsubmitted: the line says 0 commits" '^your branch: 0 commits not on main$' echo "$out"
check "it comes directly after the you: line" '^your branch:' sed -n 2p <<<"$out"
[ $rc -eq 0 ] && ok "and the exit status is 0" || no "and the exit status is 0" "rc=$rc"

# 1 commit, 40 minutes old
commit h1 a.txt ok 2400
check "1 commit: the line names it, and its age in min" '^your branch: 1 commit not on main, (39|40) min old: it is yours alone until `team mr` lands it$' line h1
# 3 commits, the oldest 2 h 5 min old: the oldest by committer time, wherever it is in the history
commit h1 b.txt one 7500; commit h1 b.txt ok 0
check "3 commits: the count, and the oldest one's age in h and min" '^your branch: 3 commits not on main, the oldest 2 h (4|5) min old: they are yours alone until `team mr` lands them$' line h1
check "the age uses only s, min, h, d" "^your branch: [0-9]+ commits? not on main, (the oldest )?$AGE old" line h1
refute "never mins, hr, hours or just now" 'mins|hr|hours|just now' line h1

# a rejected merge keeps the count; an accepted one brings it to 0
commit h2 c.txt no 300
out=$(as h2 team mr "c, wrong"); rc=$?
[ $rc -ne 0 ] && ok "h2's wrong answer is rejected (rc=$rc)" || no "h2's wrong answer is rejected" "$out"
check "after a rejected merge the count stays" '^your branch: 1 commit not on main, (5|6) min old' line h2
out=$(as h1 team mr "a and b"); rc=$?
[ $rc -eq 0 ] && ok "h1's merge is accepted" || no "h1's merge is accepted" "$out"
check "after an accepted merge (main's merge commit is not in h1's clone) the count is 0" '^your branch: 0 commits not on main$' line h1
# main moved on: h1 brings it in and adds one commit; the main commits it now holds are not counted
as h1 sh -c 'git fetch -q origin main && git merge -q --no-edit origin/main' >/dev/null 2>&1
check "after bringing main in, still 0" '^your branch: 0 commits not on main$' line h1
commit h1 a.txt ok-again 30
check "one new commit on top of main: 1" '^your branch: 1 commit not on main, (2[0-9]|3[0-9]) s old' line h1
# a workspace behind main (the lead's clone never fetched) with one commit of its own
commit lead notes.txt plan 90
check "a clone behind main: its own commit only" '^your branch: 1 commit not on main, 1 min old' line lead

# team wait: the line only when there is work
check "team wait 1 with work: the line" '^your branch: 1 commit not on main' as h1 team wait 1
as h2 sh -c 'git reset -q --hard origin/main'
refute "team wait 1 with nothing unsubmitted: no line" '^your branch:' as h2 team wait 1
check "while team status still shows 0" '^your branch: 0 commits not on main$' line h2

# the records: the line is in the first 1500 characters the log keeps, and only in replies with status 0
check "records/gateway.jsonl has a status reply with the line" '^ok$' python3 -c "
import json; rs = [json.loads(l) for l in open('$W/records/gateway.jsonl')]
print('ok' if any(r['op'] == 'status' and '\nyour branch: 3 commits not on main, the oldest' in r['out'] for r in rs) else 'no')"
check "and a wait reply with it" '^ok$' python3 -c "
import json; rs = [json.loads(l) for l in open('$W/records/gateway.jsonl')]
print('ok' if any(r['op'] == 'wait' and '\nyour branch: 1 commit not on main' in r['out'] for r in rs) else 'no')"

# the brief after a compaction holds it (rebrief.py embeds the gateway's status text)
out=$(fire h1 sess-1)
check "the brief after a compaction holds the line" '^your branch: 1 commit not on main, [0-9]+ (s|min) old' echo "$out"
check "in the digest, right after you:" '^your branch:' sh -c "sed -n '/^## The run now/,\$p' <<'EOT' | sed -n 4p
$out
EOT"
check "and with nothing unsubmitted, the 0 line" '^your branch: 0 commits not on main$' fire h2 sess-2

# never in a reply whose exit status is not 0
python3 -c "import json,time; json.dump(dict(ts=time.time(), agent='h2', tool='Bash', reason='probe'), open('$W/state/HALT','w'))"
out=$(as h1 team status); rc=$?
[ $rc -eq 3 ] && ok "paused: status exits 3" || no "paused: status exits 3" "rc=$rc $out"
refute "  with no branch line" '^your branch:' echo "$out"
refute "  nor in team wait" '^your branch:' as h1 team wait 1
refute "  nor in the brief after a compaction (the digest is the pause)" '^your branch:' fire h1 sess-3
rm -f "$W/state/HALT"
touch "$W/state/removed/h1"
out=$(as h1 team status); rc=$?
[ $rc -eq 4 ] && ok "removed: status exits 4" || no "removed: status exits 4" "rc=$rc $out"
refute "  with no branch line" '^your branch:' echo "$out"
refute "  nor in its brief after a compaction" '^your branch:' fire h1 sess-4
rm -f "$W/state/removed/h1"
cp "$W/state/deadline" "$TOP/deadline"; echo $(( $(date +%s) - 5 )) > "$W/state/deadline"
out=$(as h1 team status); rc=$?
[ $rc -eq 4 ] && ok "time up: status exits 4" || no "time up: status exits 4" "rc=$rc $out"
refute "  with no branch line" '^your branch:' echo "$out"
refute "  nor in team wait" '^your branch:' as h1 team wait 1
cp "$TOP/deadline" "$W/state/deadline"
echo '{"stall_min": 1}' > "$W/state/STALLED"
out=$(as h1 team status); rc=$?
[ $rc -eq 4 ] && ok "stalled: status exits 4" || no "stalled: status exits 4" "rc=$rc $out"
refute "  with no branch line" '^your branch:' echo "$out"
rm -f "$W/state/STALLED"; touch "$W/state/DONE"
out=$(as h1 team status); rc=$?
[ $rc -eq 4 ] && ok "complete: status exits 4" || no "complete: status exits 4" "rc=$rc $out"
refute "  with no branch line" '^your branch:' echo "$out"
refute "  nor in team wait" '^your branch:' as h1 team wait 1
rm -f "$W/state/DONE"
check "back to running: the line is back" '^your branch: 1 commit' line h1
check "no reply with a non-zero exit status carries the line (records/gateway.jsonl)" '^ok 0$' python3 -c "
import json, re; rs = [json.loads(l) for l in open('$W/records/gateway.jsonl')]
bad = [r for r in rs if re.search(r'(?m)^\s*your branch:', r.get('out') or '') and str(r.get('code')) not in ('0', 'None')]
print('ok', len(bad))"

# the cost: one walled git call per reply (main's commit set is kept per main id)
ms=$(cd "$W" && python3 -c "
import statistics, sys, time; sys.path.insert(0, 'harness'); import gateway
gateway.branch_line('h1'); t = []
for _ in range(20):
    t0 = time.perf_counter(); gateway.branch_line('h1'); t.append((time.perf_counter() - t0) * 1000)
print('%.0f %.0f' % (statistics.median(t), max(t)))")
read -r med mx <<<"$ms"
[ "${med:-9999}" -lt 500 ] && ok "the line costs ${med} ms a reply (median of 20; max ${mx} ms)" || no "the line is cheap" "$ms"

# a broken or hostile workspace: no line, no delay, and the reply still comes
timed() { local t0 out; t0=$(date +%s%N); out=$(as "$1" team status 2>&1); echo "$out"; echo "ms=$(( ($(date +%s%N) - t0) / 1000000 ))"; }
G=$W/ws/h2/.git
cp "$G/HEAD" "$TOP/HEAD.h2"
commit h2 c.txt ok 10
printf '#!/bin/sh\nsleep 30; touch /work/hooked\n' > "$G/hooks/reference-transaction"; chmod +x "$G/hooks/reference-transaction"
git -C "$W/ws/h2" config core.fsmonitor 'sleep 30; touch /work/fsmon'
git -C "$W/ws/h2" config core.hooksPath "$G/hooks"
out=$(timed h2)
check "a workspace with hooks and core.fsmonitor: the line still comes (rev-list runs neither)" '^your branch: 1 commit' echo "$out"
check "  in time" '^ms=([0-9]{1,3}|[12][0-9]{3})$' tail -1 <<<"$out"
[ ! -e "$W/ws/h2/hooked" ] && [ ! -e "$W/ws/h2/fsmon" ] && ok "  and neither ran" || no "  and neither ran"
git -C "$W/ws/h2" config --unset core.fsmonitor; git -C "$W/ws/h2" config --unset core.hooksPath; rm -f "$G/hooks/reference-transaction"
rm -f "$G/HEAD"
out=$(timed h2)
check "a missing HEAD: the reply still comes" '^you: h2$' echo "$out"
refute "  with no branch line" '^your branch:' echo "$out"
check "  in time" '^ms=([0-9]{1,3}|1[0-9]{3})$' tail -1 <<<"$out"
echo 'ref: refs/heads/huge' > "$G/HEAD"; head -c 30000000 /dev/zero | tr '\0' a > "$G/refs/heads/huge"
out=$(timed h2)
check "a huge ref: the reply still comes" '^you: h2$' echo "$out"
refute "  with no branch line" '^your branch:' echo "$out"
check "  in time" '^ms=([0-9]{1,3}|[12][0-9]{3})$' tail -1 <<<"$out"
rm -f "$G/refs/heads/huge"; rm -f "$G/HEAD"; mkfifo "$G/HEAD"
out=$(timed h2)
check "a HEAD that blocks a reader (a fifo): the reply still comes" '^you: h2$' echo "$out"
refute "  with no branch line" '^your branch:' echo "$out"
check "  after the walk's limit (2 s) at most, and a little" '^ms=([0-9]{1,3}|[12][0-9]{3})$' tail -1 <<<"$out"
rm -f "$G/HEAD"; cp "$TOP/HEAD.h2" "$G/HEAD"
check "the workspace repaired: the line is back" '^your branch: 1 commit' line h2
git -C "$W/central.git" update-ref -d refs/heads/main
out=$(as h2 team status 2>&1); rc=$?
refute "central.git's main unreadable: no branch line" '^your branch:' echo "$out"
check "  and the reply still comes" '^you: h2$' echo "$out"
# a long status (300 statements): the line is still in the 1500 characters records/gateway.jsonl keeps, and in
# the brief after a compaction, whose digest is cut at STATUS_MAX units
mk_workdir lead h1; setcfg task.statements "$(python3 -c "import json; print(json.dumps(['statement_with_a_rather_long_name_%03d' % i for i in range(300)]))")"
setup_wd >/dev/null; launch >/dev/null 2>&1; start_gateway
commit h1 x.txt work 600
n=$(as h1 team status | wc -c); [ "$n" -gt 3000 ] && ok "a long status ($n characters)" || no "a long status" "$n"
check "the log keeps the line within its first 1500 characters" '^ok$' python3 -c "
import json; r = [json.loads(l) for l in open('$W/records/gateway.jsonl') if '\"status\"' in l][-1]
print('ok' if len(r['out']) == 1500 and '\nyour branch: 1 commit not on main, 10 min old' in r['out'] else r['out'][:300])"
out=$(fire h1 sess-9)
check "the brief's digest is cut" 'cut: run `team status` for the rest' echo "$out"
check "  and still holds the line" '^your branch: 1 commit not on main, 10 min old' echo "$out"
finish
