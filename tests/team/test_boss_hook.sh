#!/bin/bash
# boss_hook: boss.sh arm-boss <notes> writes a settings file for the boss's own session whose
# SessionStart hook (after a compaction) prints the notes file whole and one status line per
# team the notes list (team: <work dir>), each tagged with that team's session.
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
out=$(cd / && bash "$WA/harness/boss.sh" arm-boss "$BD/BOSS.md" 2>&1); rc=$?
check "arm-boss says where it wrote the settings" "^\[$SA\] wrote $BD/boss.settings.json: a SessionStart hook" echo "$out"
check "it names the teams it found" "^\[$SA\] teams listed in it: $WA $WB\$" echo "$out"
check "it prints the command that starts the boss session" "^\[$SA\] start the boss session with: +claude --settings $BD/boss.settings.json\$" echo "$out"
check "and the one that carries on the last one" "claude --continue --settings $BD/boss.settings.json\$" echo "$out"
[ $rc -eq 0 ] && ok "arm-boss exits 0" || no "arm-boss exits 0" "rc=$rc"
check "the settings hold a SessionStart hook for compact (and startup) running boss-hook.py with the notes" '^compact,startup .*/harness/boss-hook\.py .*/boss/BOSS\.md$' python3 -c "
import json; h = json.load(open('$BD/boss.settings.json'))['hooks']['SessionStart']
print(','.join(e['matcher'] for e in h), h[0]['hooks'][0]['command'])"
hook() { echo "{\"session_id\": \"$2\", \"source\": \"$3\", \"hook_event_name\": \"SessionStart\"}" | sh -c "$(python3 -c "
import json; print(json.load(open('$1'))['hooks']['SessionStart'][0]['hooks'][0]['command'])")"; }

# team A has worked a little; team B is paused
python3 -c "import json,time; open('$WA/records/actions.jsonl','a').write(json.dumps(dict(ts=time.time()-130, agent='h1', tool='Bash'))+'\n')"
echo '["a"]' > "$WA/state/landed.json"
python3 -c "import json,time; json.dump(dict(ts=time.time(), agent='h1', tool='Bash', reason='probe'), open('$WB/state/HALT','w'))"
out=$(cd / && hook "$BD/boss.settings.json" boss-1 compact)
check "the output opens with the [boss-hook] line" "^\[boss-hook\] Your context was compacted. Your notes \($BD/BOSS.md\) and one status line per team follow.\$" head -1 <<<"$out"
check "the notes are there whole" '^ok$' python3 -c "import sys; t = sys.stdin.read(); print('ok' if open('$BD/BOSS.md').read().strip() in t else 'no')" <<<"$out"
check "team A's line: state, done, time left, last seen" "^\[$SA\] RUNNING, 1/3 done, (29|30) min left, last seen: lead never, h1 2 min ago, h2 never\$" echo "$out"
check "team B's line says it is paused" "^\[$SB\] HALT, 0/3 done, (29|30) min left, last seen: lead never, h1 never\$" echo "$out"
check "the team lines come after the notes" '^ok$' python3 -c "import sys; t = sys.stdin.read(); print('ok' if t.index('MARKER-notes-whole-2') < t.index('[$SA] RUNNING') else 'no')" <<<"$out"
check "the hook is recorded beside the notes" '"source": "compact", "session": "boss-1", "teams": \[' tail -1 "$BD/boss-hook.jsonl"
check "a new session gets the same, headed as such" '^\[boss-hook\] A new session\.' sh -c "cd / && $(declare -f hook); hook '$BD/boss.settings.json' boss-2 startup | head -1"

# a team that is not there, and a notes file over the limit
echo "team: $TOP/nowhere" >> "$BD/BOSS.md"
python3 -c "open('$BD/BOSS.md','a').write('\n' + 'note ' * 5000 + '\n')"
out=$(cd / && hook "$BD/boss.settings.json" boss-3 compact); n=$(wc -c <<<"$out")
check "a work directory that is not there gets its own line" "^\[\?\] $TOP/nowhere: no team here" echo "$out"
[ "$n" -lt 9100 ] && ok "long notes are cut to fit ($n characters)" || no "long notes are cut to fit" "$n"
check "the cut says where to read the rest" "notes are cut here: .* read the rest in $BD/BOSS.md" echo "$out"
check "and every team line is kept" "^\[$SB\] HALT" echo "$out"

# notes kept in a work directory that list no team: that team is shown, and arm-boss says how to add more
printf '# notes\n\nonly prose\n' > "$WB/BOSS.md"
out=$(bash "$WB/harness/boss.sh" arm-boss "$WB/BOSS.md")
check "arm-boss on notes with no team: line says so and how to add one" "^\[$SB\] it lists no team .* so the hook shows this one: $WB\. Add one line per team you run: team: $WB\$" echo "$out"
check "and the hook shows that team" "^\[$SB\] HALT, " hook "$WB/boss.settings.json" boss-4 compact
out=$(bash "$WA/harness/boss.sh" arm-boss "$TOP/missing.md" 2>&1); rc=$?
check "arm-boss without a notes file is refused" "^\[$SA\] refused: give the boss's notes file" echo "$out"
[ $rc -eq 1 ] && ok "and exits 1" || no "and exits 1" "rc=$rc"
check "boss.sh usage lists arm-boss" 'boss.sh arm-boss <notes>' bash "$WA/harness/boss.sh" help
check "SKILL.md step 6 says how to arm the boss's session" 'harness/boss.sh arm-boss <work dir>/BOSS.md' cat "$REPO/SKILL.md"
check "SKILL.md gives the team: line convention" 'team: <absolute path of its work directory>' cat "$REPO/SKILL.md"
finish
