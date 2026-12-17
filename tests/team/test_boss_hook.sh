#!/bin/bash
# boss_hook: boss.sh arm-boss <notes> writes a settings file for the boss's own session whose
# SessionStart hooks (at the start, after a compaction, a resume or /clear) print the brief (the notes
# above "## Log") in parts, a hook each, and a live hook prints the log's newest lines and one status
# line per team the notes list (team: <work dir>), each tagged with that team's session. Every output
# fits what Claude Code shows of one hook: 10,000 UTF-16 units (fit.py).
. "$(dirname "$0")/../lib.sh"
sess() { python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['session'])" "$1/config.json"; }
mk_workdir lead h1 h2; setup_wd; launch >/dev/null 2>&1; WA=$W; SA=$(sess "$W")
mk_workdir lead h1; setup_wd; launch >/dev/null 2>&1; WB=$W; SB=$(sess "$W")
# the stub tmux keeps one "session exists" fact per test directory: both teams are up in this one
touch "$STUB_DIR/session"
BD=$TOP/boss; mkdir -p "$BD"
cat > "$BD/BOSS.md" <<EOF
# Boss notes

Why: two teams on one goal. MARKER-notes-whole-1
team: $WA
- team: $WB
Decisions: none yet. MARKER-notes-whole-2
EOF
# team A as a run set up before Claude Code versions were pinned (no state/claude.json): arm-boss prints plain
# claude, as it always did. A pinned run's commands are checked at the end.
mv "$WA/state/claude.json" "$TOP/claude.json.A"; cp "$WA/paths.pin.json" "$TOP/pin.json.A"   # no record, and no mark
python3 -c "import json, sys; d = json.load(open(sys.argv[1])); d.pop('claude', None); json.dump(d, open(sys.argv[1], 'w'))" "$WA/paths.pin.json"
out=$(cd / && bash "$WA/harness/boss.sh" arm-boss "$BD/BOSS.md" 2>&1); rc=$?
check "arm-boss says where it wrote the settings" "^\[$SA\] wrote $BD/boss.settings.json: SessionStart hooks" echo "$out"
check "and that the brief is lines 1 to 7, in 1 part, a hook each and one spare" "print your brief \(lines 1 to 7 of $BD/BOSS.md, [0-9]+ characters\) in 1 part\(s\), one hook each and one spare" echo "$out"
check "notes without a line '## Log' get one at their end, and arm-boss says so" "^\[$SA\] added a line \"## Log\" at the end of $BD/BOSS.md" echo "$out"
check "the line is there" '^## Log$' tail -1 "$BD/BOSS.md"
check "it names the teams it found" "^\[$SA\] teams listed in it: $WA $WB\$" echo "$out"
check "it prints the command that starts the boss session" "^\[$SA\] start the boss session with: +claude --settings $BD/boss.settings.json\$" echo "$out"
check "and the one that carries on the last one" "claude --continue --settings $BD/boss.settings.json\$" echo "$out"
[ $rc -eq 0 ] && ok "arm-boss exits 0" || no "arm-boss exits 0" "rc=$rc"
cmds() { python3 -c "
import json; h = json.load(open('$1'))['hooks']['SessionStart']
print(','.join(e['matcher'] for e in h)); [print(x['command']) for x in h[0]['hooks']]"; }
check "the settings hold the hooks for compact, startup, resume and clear" '^compact,startup,resume,clear$' sh -c "$(declare -f cmds); cmds '$BD/boss.settings.json' | head -1"
check "first the live hook" '^.*/harness/boss-hook\.py --live .*/boss/BOSS\.md$' sh -c "$(declare -f cmds); cmds '$BD/boss.settings.json' | sed -n 2p"
check "then one per part of the brief, and one spare" '^--part 1/2,--part 2/2$' sh -c "$(declare -f cmds); cmds '$BD/boss.settings.json' | tail -n +3 | grep -o -- '--part [0-9/]*' | paste -sd,"
check "every event runs the same hooks" '^1$' python3 -c "
import json; h = json.load(open('$BD/boss.settings.json'))['hooks']['SessionStart']; print(len({json.dumps(e['hooks']) for e in h}))"
# hook <settings> <session> <source> [k]: hook k (0: the live one) as Claude Code runs it; all: every hook, in order
hook() { python3 -c "
import json; h = json.load(open('$1'))['hooks']['SessionStart'][0]['hooks']; k = '${4:-0}'
[print(x['command']) for x in (h if k == 'all' else [h[int(k)]])]" | while read -r c; do
  echo "{\"session_id\": \"$2\", \"source\": \"$3\", \"hook_event_name\": \"SessionStart\"}" | sh -c "$c"; done; }
units() { python3 -c "import sys; print(len(sys.stdin.read().encode('utf-16-le', 'surrogatepass')) // 2)"; }

# team A has worked a little; team B is paused
python3 -c "import json,time; open('$WA/records/actions.jsonl','a').write(json.dumps(dict(ts=time.time()-130, agent='h1', tool='Bash'))+'\n')"
echo '["a"]' > "$WA/state/landed.json"
python3 -c "import json,time; json.dump(dict(ts=time.time(), agent='h1', tool='Bash', reason='probe'), open('$WB/state/HALT','w'))"
out=$(cd / && hook "$BD/boss.settings.json" boss-1 compact)
check "the live output opens with the [boss-hook] line" "^\[boss-hook\] Your context was compacted. Your brief, your notes above their line \"## Log\", comes in 1 part, each from a hook of its own" head -1 <<<"$out"
check "the second line says how to get the skill's steps back" '^You are the boss of the teams below, run with the tmux-agent-team skill\. If that skill.s steps are no longer in your context, load it again \(the Skill tool, tmux-agent-team\)' sed -n 2p <<<"$out"
check "and where log lines go" 'Leave your brief as it is; add new log lines at the end of your notes, under their line "## Log"' sed -n 2p <<<"$out"
check "team A's line: state, done, time left, last seen" "^\[$SA\] RUNNING, 1/3 done, (29|30) min left, last seen: lead never, h1 2 min ago, h2 never\$" echo "$out"
check "team B's line says it is paused" "^\[$SB\] HALT, 0/3 done, (29|30) min left, last seen: lead never, h1 never\$" echo "$out"
check "the log has no lines yet, and says so" '^\(no lines yet\)$' echo "$out"
check "the live hook is recorded beside the notes" '"source": "compact", "session": "boss-1", "teams": \[' tail -1 "$BD/boss-hook.jsonl"
n0=$(wc -l < "$BD/boss-hook.jsonl")
p1=$(cd / && hook "$BD/boss.settings.json" boss-1 compact 1)
check "part 1 is labelled, with the lines it holds" "^\[boss-hook\] Your brief, part 1 of 1: lines 1 to 6 of $BD/BOSS.md\. Your brief is your notes above their line \"## Log\"" head -1 <<<"$p1"
check "and holds the brief whole" '^ok$' python3 -c "import sys; t = sys.stdin.read(); b = open('$BD/BOSS.md').read().split('\n## Log')[0].strip(); print('ok' if b in t and 'MARKER-notes-whole-2' in t else 'no')" <<<"$p1"
p2=$(cd / && hook "$BD/boss.settings.json" boss-1 compact 2)
[ -z "$p2" ] && ok "the spare hook prints nothing" || no "the spare hook prints nothing" "$p2"
[ "$(wc -l < "$BD/boss-hook.jsonl")" = "$n0" ] && ok "part hooks write no record (one per event, from the live hook)" || no "part hooks write no record" "$(tail -2 "$BD/boss-hook.jsonl")"
check "a new session gets the same, headed as such" '^\[boss-hook\] A new session\.' sh -c "cd / && $(declare -f hook); hook '$BD/boss.settings.json' boss-2 startup | head -1"
check "so does a resumed session" '^\[boss-hook\] A resumed session\.' sh -c "cd / && $(declare -f hook); hook '$BD/boss.settings.json' boss-2 resume | head -1"
check "and one after /clear" '^\[boss-hook\] Your context was cleared\.' sh -c "cd / && $(declare -f hook); hook '$BD/boss.settings.json' boss-2 clear | head -1"

# the log: lines under "## Log" are shown in the live output, the newest ones, with their line numbers
for i in $(seq 200); do echo "- 10:$i the boss did step $i and wrote it down" >> "$BD/BOSS.md"; done
echo "- 23:59 MARKER-newest-log-line" >> "$BD/BOSS.md"
out=$(cd / && hook "$BD/boss.settings.json" boss-3 compact)
check "the newest log line is shown" '^- 23:59 MARKER-newest-log-line$' echo "$out"
check "the old ones are not" '^ok$' python3 -c "import sys; t = sys.stdin.read(); print('ok' if 'step 1 and' not in t and 'step 200 and' in t else 'no')" <<<"$out"
check "the log's heading says which lines are shown, of which file, and where the log starts" '^ok$' python3 -c "
import re, sys
t, notes = sys.stdin.read(), open('$BD/BOSS.md').read().split('\n')
m = re.search(r'## Your log \(lines (\d+) to (\d+) of (\S+); the log starts at line (\d+)\)', t)
a, b, f, s = int(m.group(1)), int(m.group(2)), m.group(3), int(m.group(4))
shown = t.split(m.group(0) + '\n\n', 1)[1].split('\n\n## Your teams')[0].split('\n')
ok = f == '$BD/BOSS.md' and notes[s - 1] == '## Log' and b == len(notes) - 1 and shown == notes[a - 1:b]
print('ok' if ok else 'no: %r' % ((a, b, s, len(notes), shown[:1], notes[a - 1:a]),))" <<<"$out"
n=$(units <<<"$out"); [ "$n" -le 9000 ] && ok "a long log fits ($n units)" || no "a long log fits" "$n"
p1=$(cd / && hook "$BD/boss.settings.json" boss-3 compact 1)
refute "the log is not in the brief's parts" 'MARKER-newest-log-line' echo "$p1"

# a brief that needs several parts, with emoji (two UTF-16 units each in Claude Code's count)
{ printf '# Boss notes\n\nteam: %s\nWhy: MARKER-start\n' "$WA"
  for s in 1 2 3 4 5 6; do printf '\n## Section %s 🔵\n\n' "$s"; for i in $(seq 60); do echo "- item $s.$i: a decision 🔴 the planning session wrote — with its reason ✅"; done; done
  echo "Last brief line: MARKER-end-of-brief"; printf '\n## Log\n- 09:00 MARKER-log\n'; } > "$BD/BOSS.md"
out=$(cd / && bash "$WA/harness/boss.sh" arm-boss "$BD/BOSS.md" 2>&1)
m=$(python3 "$WA/harness/boss-hook.py" --count "$BD/BOSS.md")
[ "$m" -ge 3 ] && ok "a brief of $(python3 -c "import sys; t = open('$BD/BOSS.md').read().split('\n## Log')[0]; print(len(t.encode('utf-16-le', 'surrogatepass')) // 2)") units takes several parts ($m)" || no "a long brief takes several parts" "$m"
refute "notes that have a line '## Log' get none added" 'added a line' echo "$out"
check "arm-boss writes a hook per part and one spare" "^$((m + 1))\$" sh -c "$(declare -f cmds); cmds '$BD/boss.settings.json' | grep -c -- '--part '"
all=""; big=0; for k in $(seq 0 $((m + 1))); do o=$(cd / && hook "$BD/boss.settings.json" boss-4 compact $k); u=$(units <<<"$o"); [ "$u" -gt "$big" ] && big=$u; all+="$o"$'\n'; done
[ "$big" -le 9000 ] && ok "every output is at most 9,000 UTF-16 units (the largest: $big)" || no "every output is at most 9,000 UTF-16 units" "$big"
check "the parts together hold the brief, every line, in order" '^ok$' python3 -c "
import re, sys
t, notes = sys.stdin.read(), open('$BD/BOSS.md').read()
brief = notes.split('\n## Log')[0].rstrip('\n').split('\n')
got = {}
for m in re.finditer(r'\[boss-hook\] Your brief, part (\d+) of (\d+): lines (\d+) to (\d+) of \S+\. [^\n]*\n\n(.*?)(?=\n\[boss-hook\]|\Z)', t, re.S):
    got[int(m.group(1))] = (int(m.group(3)), int(m.group(4)), m.group(5).rstrip('\n').split('\n'))
ok = sorted(got) == list(range(1, $m + 1))
for k, (a, b, ls) in got.items():
    ok = ok and ls == brief[a - 1:b]
gaps = [l for k in range(1, $m) for l in brief[got[k][1]:got[k + 1][0] - 1]]   # lines between two parts: blank ones only
ok = ok and got[1][0] == 1 and got[$m][1] == len(brief) and all(got[k][1] < got[k + 1][0] for k in range(1, $m))
ok = ok and all(not l.strip() for l in gaps)
print('ok' if ok else 'no: %r' % {k: (a, b, len(ls)) for k, (a, b, ls) in got.items()})" <<<"$all"
check "a part starts at a section heading where it can" '^ok$' python3 -c "
import re, sys
t = sys.stdin.read()
firsts = [m.group(1) for m in re.finditer(r'\[boss-hook\] Your brief, part (?:[2-9]|1\d) of \d+: [^\n]*\n\n([^\n]*)', t)]
print('ok' if firsts and all(f.startswith('## Section') for f in firsts) else 'no: %r' % firsts)" <<<"$all"
check "the live output says how many parts" "comes in $m parts, each from a hook of its own" echo "$all"
check "fit.units counts as Claude Code does: an emoji two, an em dash and a check mark one" '^5 366$' python3 -c "
import sys; sys.path.insert(0, '$WA/harness'); import fit
t = open('$BD/BOSS.md').read(); print(fit.units('a\u2014\u2705\U0001F535'), fit.units(t) - len(t))"

# a brief grown past the hooks written for it: the last part hook says what is not shown
python3 -c "
p = '$BD/BOSS.md'; t = open(p).read(); b, l = t.split('\n## Log')
extra = ''.join('\n## Added %d\n\n' % s + ''.join('- added line %d.%d MARKER-grown\n' % (s, i) for i in range(80)) for s in range(12))
open(p, 'w').write(b + extra + '\n## Log' + l)"
m2=$(python3 "$WA/harness/boss-hook.py" --count "$BD/BOSS.md")
last=$(cd / && hook "$BD/boss.settings.json" boss-5 compact $((m + 1)))
check "the spare hook now prints a part" "^\[boss-hook\] Your brief, part $((m + 1)) of $m2:" head -1 <<<"$last"
check "and the last hook names the lines not shown, and where to read them" "Your brief has grown past the $((m + 1)) parts its hooks were written for: lines [0-9]+ to [0-9]+ are not shown here\. Read them now in $BD/BOSS.md" echo "$last"
n=$(units <<<"$last"); [ "$n" -le 9000 ] && ok "and still fits ($n units)" || no "and still fits" "$n"

# many teams: the live output still fits, and says when team lines are left out
python3 -c "
lines = ['team: $TOP/nowhere/%s/%03d' % ('x' * 150, i) for i in range(80)]
open('$BD/BOSS.md', 'w').write('# notes\n\n' + '\n'.join(lines) + '\n\n## Log\n- one line\n')"
out=$(cd / && hook "$BD/boss.settings.json" boss-6 compact)
check "a work directory that is not there gets its own line" "^\[\?\] $TOP/nowhere/x+/000: no team here" echo "$out"
n=$(units <<<"$out"); [ "$n" -le 9000 ] && ok "eighty team lines fit ($n units)" || no "eighty team lines fit" "$n"
check "and the cut says how to see them all" 'more team lines than fit here: run harness/boss.sh status in each team' echo "$out"

# one hook for it all (boss-hook.py <notes>, no option): the brief cut to what is left, the log and the teams
{ printf '# notes\nteam: %s\nMARKER-start\n' "$WA"; for i in $(seq 400); do echo "- plan item $i: a decision 🔵 for the boss"; done
  printf '\n## Log\n- 23:59 MARKER-newest\n'; } > "$BD/BOSS.md"
out=$(echo '{"source": "compact"}' | python3 "$WA/harness/boss-hook.py" "$BD/BOSS.md")
n=$(units <<<"$out"); [ "$n" -le 9000 ] && ok "all in one hook fits ($n units)" || no "all in one hook fits" "$n"
check "with the brief's start, the newest log line and the team line" '^3$' python3 -c "
import sys; t = sys.stdin.read(); print(sum(x in t for x in ('MARKER-start', 'MARKER-newest', '[$SA] RUNNING')))" <<<"$out"
check "and the cut names the file" "your brief is cut here to fit: read the rest in $BD/BOSS.md" echo "$out"
check "an unknown option is refused with the usage" 'usage: boss-hook.py \[--live \| --part I/N \| --count\] <notes file>' sh -c "python3 '$WA/harness/boss-hook.py' --part x '$BD/BOSS.md' 2>&1"

# notes kept in a work directory that list no team: that team is shown, and arm-boss says how to add more
printf '# notes\n\nonly prose\n' > "$WB/BOSS.md"
out=$(bash "$WB/harness/boss.sh" arm-boss "$WB/BOSS.md")
check "arm-boss on notes with no team: line says so and how to add one" "^\[$SB\] it lists no team .* so the hook shows this one: $WB\. Add one line per team you run: team: $WB\$" echo "$out"
check "and the hook shows that team" "^\[$SB\] HALT, " hook "$WB/boss.settings.json" boss-7 compact
out=$(bash "$WA/harness/boss.sh" arm-boss "$TOP/missing.md" 2>&1); rc=$?
check "arm-boss without a notes file is refused" "^\[$SA\] refused: give the boss's notes file" echo "$out"
[ $rc -eq 1 ] && ok "and exits 1" || no "and exits 1" "rc=$rc"
check "boss.sh usage lists arm-boss" 'boss.sh arm-boss <notes>' bash "$WA/harness/boss.sh" help
check "SKILL.md step 6 says how to arm the boss's session" 'harness/boss.sh arm-boss <work dir>/BOSS.md' cat "$REPO/SKILL.md"
check "SKILL.md gives the team: line convention" 'team: <absolute path of its work directory>' cat "$REPO/SKILL.md"
check "SKILL.md step 3 says the brief is fixed and the log goes under ## Log" 'line `## Log`' cat "$REPO/SKILL.md"
check "SKILL.md says to point to long material, not paste it" 'a path or a URL' cat "$REPO/SKILL.md"

# a run pinned to one Claude Code version (state/claude.json, harness/claudepin.py): arm-boss prints that binary,
# with the updater off, and the boss's settings turn the updater off too
mv "$TOP/claude.json.A" "$WA/state/claude.json"; cp "$TOP/pin.json.A" "$WA/paths.pin.json"; PA=$(python3 -c "import json; print(json.load(open('$WA/state/claude.json'))['path'])")
refute "an unpinned run's boss settings leave the updater alone" 'DISABLE_AUTOUPDATER' cat "$BD/boss.settings.json"
out=$(cd / && bash "$WA/harness/boss.sh" arm-boss "$BD/BOSS.md" 2>&1)
check "pinned: it prints the run's binary to start the boss session" "^\[$SA\] start the boss session with: +DISABLE_AUTOUPDATER=1 $PA --settings $BD/boss.settings.json\$" echo "$out"
check "pinned: and to carry on the last one" "^\[$SA\] or carry on its last conversation with: DISABLE_AUTOUPDATER=1 $PA --continue --settings $BD/boss.settings.json\$" echo "$out"
check "pinned: the boss's settings turn the updater off" '^1$' python3 -c "import json; print(json.load(open('$BD/boss.settings.json'))['env']['DISABLE_AUTOUPDATER'])"
check "pinned: the hooks are still there" '^compact,startup,resume,clear$' python3 -c "
import json; print(','.join(e['matcher'] for e in json.load(open('$BD/boss.settings.json'))['hooks']['SessionStart']))"
finish
