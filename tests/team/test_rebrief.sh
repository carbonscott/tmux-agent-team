#!/bin/bash
# rebrief: after a compaction, a SessionStart hook (matcher compact) puts the agent's rejoining
# brief and a `team status` digest back into its context, and records it in records/rebrief.jsonl.
# The hook is run here as Claude Code runs it: the command from the agent's settings file, the
# hook's JSON on stdin, against the real gateway.
. "$(dirname "$0")/../lib.sh"
hookcmd() { python3 -c "
import json, sys
h = json.load(open(sys.argv[1]))['hooks']['SessionStart']
print(json.dumps([(e.get('matcher'), [x['command'] for x in e['hooks']]) for e in h]) if sys.argv[2] == 'all' else h[0]['hooks'][0]['command'])" "$W/harness/settings/$1.json" "${2:-cmd}"; }
fire() { echo "{\"session_id\": \"$2\", \"transcript_path\": \"/x.jsonl\", \"cwd\": \"$W/ws/$1\", \"hook_event_name\": \"SessionStart\", \"source\": \"compact\"}" | sh -c "$(hookcmd "$1")"; }
# firek <agent> <session> <k>: the agent's k-th compact hook (1: the first), as Claude Code runs it
firek() { c=$(python3 -c "import json, sys; print(json.load(open(sys.argv[1]))['hooks']['SessionStart'][0]['hooks'][int(sys.argv[2]) - 1]['command'])" "$W/harness/settings/$1.json" "$3")
  echo "{\"session_id\": \"$2\", \"source\": \"compact\"}" | sh -c "$c"; }
units() { python3 -c "import sys; print(len(sys.stdin.read().encode('utf-16-le', 'surrogatepass')) // 2)"; }

mk_workdir lead h1 h2; setup_wd; launch >/dev/null 2>&1
check "every agent's settings carry SessionStart hooks, matcher compact: one per part of the brief (1 here) and a spare" '^\[\["compact", \[".*/harness/rebrief\.py h1 --part 1/2", ".*/harness/rebrief\.py h1 --part 2/2"\]\]\]$' hookcmd h1 all
check "the lead's runs rebrief.py lead" 'rebrief\.py lead --part 1/2$' hookcmd lead
check "rebrief.py --count: the default brief needs one part" '^1$' sh -c "cd '$W' && python3 harness/rebrief.py h1 --count </dev/null"

start_gateway
out=$(fire h1 sess-1); first=$(cd "$W" && python3 harness/render.py h1 --resume | head -1)
[ "$(head -1 <<<"$out")" = "[harness] Your context was compacted. Your brief and the run's status follow." ] \
  && ok "the output opens with the [harness] line" || no "the output opens with the [harness] line" "$(head -3 <<<"$out")"
[ "$(sed -n 3p <<<"$out")" = "$first" ] && ok "then the rejoining brief's first line" || no "then the rejoining brief's first line" "$(sed -n 3p <<<"$out")"
check "the brief says why: a compaction" 'Your session.s context was compacted' echo "$out"
check "a team status digest follows the brief" '## The run now \(`team status`\)' echo "$out"
check "the digest is the gateway's own answer" 'done on main \(0/3\)' echo "$out"
check "the digest comes after the brief" '^ok$' python3 -c "import sys; t = sys.stdin.read(); print('ok' if t.index('Why you are rejoining') < t.index('## The run now') else 'no')" <<<"$out"
n=$(units <<<"$out"); [ "$n" -le 9000 ] && ok "the output is under Claude Code's limit ($n UTF-16 units)" || no "the output is under Claude Code's limit" "$n"
n0=$(wc -l < "$W/records/rebrief.jsonl"); o2=$(firek h1 sess-1 2)
[ -z "$o2" ] && ok "the spare hook prints nothing" || no "the spare hook prints nothing" "$o2"
[ "$(wc -l < "$W/records/rebrief.jsonl")" = "$n0" ] && ok "and writes no record (one per compaction, from part 1)" || no "the spare writes no record" "$(tail -1 "$W/records/rebrief.jsonl")"
check "records/rebrief.jsonl has the line: agent, source, session" '"agent": "h1", "source": "compact", "session": "sess-1"' tail -1 "$W/records/rebrief.jsonl"
refute "the digest does not go through h1's door (fixes-1 #10)" '"op": "status"' cat "$W/records/gateway.jsonl"
refute "a live gateway: no GATEWAY SILENT line" 'GATEWAY SILENT' echo "$out"
# an agent compacted while its `team wait` holds its door (it pressed Escape mid-wait): the digest still
# comes back at once, read from the run's files
( cd "$W/ws/h1" && PATH="$W/bin:$PATH" exec team wait 100 ) >/dev/null 2>&1 & WPID=$!
sleep 2
t0=$(date +%s%N); out=$(fire h1 sess-w); ms=$(( ($(date +%s%N) - t0) / 1000000 ))
check "with a pending team wait, the digest is still the run's status" 'done on main \(0/3\)' echo "$out"
refute "and not a timeout" 'within 10 s' echo "$out"
[ "$ms" -lt 3000 ] && ok "and it comes back within a second or two (${ms} ms)" || no "and it comes back within a second or two" "${ms} ms"
a=$(sed -n '/^## The run now/,$p' <<<"$out" | tail -n +3); b=$(as h2 team status | sed 's/^you: h2/you: h1/')
[ "$a" = "$b" ] && ok "it is the same text team status prints" || no "it is the same text team status prints" "$a
---
$b"
kill $WPID 2>/dev/null; wait $WPID 2>/dev/null
check "the lead's hook gives the lead's brief" '^You are `lead`, the lead' sh -c "$(declare -f hookcmd fire); W='$W'; fire lead sess-2 | sed -n 3p"
check "and its own record line" '"agent": "lead", "source": "compact", "session": "sess-2"' tail -1 "$W/records/rebrief.jsonl"
check "the record's ts is a number" '^ok$' python3 -c "import json; d = json.loads(open('$W/records/rebrief.jsonl').read().splitlines()[-1]); print('ok' if isinstance(d['ts'], float) else d)"

# a paused team: the digest carries the gateway's own refusal
python3 -c "import json,time; json.dump(dict(ts=time.time(), agent='h2', tool='Bash', reason='probe'), open('$W/state/HALT','w'))"
check "a pause shows in the digest" 'TEAM PAUSED' fire h1 sess-3
rm -f "$W/state/HALT"

# no gateway: the digest, the brief and the record are still there
stop_gateway
t0=$(date +%s); out=$(fire h2 sess-4); t=$(( $(date +%s) - t0 ))
check "without a gateway the digest is still there (read from the run's files)" 'done on main \(0/3\)' echo "$out"
# fixes-2 G: a digest read with no gateway serving says so (the gateway's heartbeat is old or missing)
echo $(( $(date +%s) - 120 )) > "$W/state/heartbeat"
out=$(fire h2 sess-g)
check "a dead gateway (old heartbeat) is named in the digest" 'GATEWAY SILENT: the gateway has not beaten for 1[12][0-9] s' echo "$out"
rm -f "$W/state/heartbeat"
check "and so is one that never beat" 'GATEWAY SILENT: the gateway has not beaten for ever' fire h2 sess-g2
[ "$t" -lt 30 ] && ok "and the hook still ends in time (${t} s)" || no "and the hook still ends in time" "${t} s"
check "the brief is still given" '^You are `h2`, a helper' sed -n 3p <<<"$out"
check "and the record still written" '"agent": "h2", "source": "compact"' tail -1 "$W/records/rebrief.jsonl"
echo '' | sh -c "$(hookcmd h1)" >/dev/null 2>&1
check "an empty stdin is recorded with source null, not lost" '"agent": "h1", "source": null' tail -1 "$W/records/rebrief.jsonl"
rm -f "$W"/ws/*/.gw/req/*.json
check "offline_monitor.py counts the briefs given back" 'briefs given back after a compaction \(rebrief.py\): 8' sh -c "cd '$W' && python3 harness/offline_monitor.py"

# a brief too long for one hook's output is cut, and says so
python3 -c "open('$W/docs/helper.md','a').write('\n## Padding\n\n' + 'word ' * 1400 + '\n')"
start_gateway
out=$(fire h1 sess-5); n=$(wc -c <<<"$out")
[ "$n" -le 9001 ] && ok "a long brief is cut to fit ($n characters)" || no "a long brief is cut to fit" "$n"
check "the section left out is named, and said to come in the other parts" 'Not here, to fit what Claude Code shows of one hook.s output: the section "Padding" of your brief\. They come in the other parts of this brief' echo "$out"
o2=$(firek h1 sess-5b 2); n=$(units <<<"$o2")
check "part 2 (the spare hook written at launch) holds it" '^\[harness\] Your brief, part 2 of 2, after a compaction: sections part 1 had no room for' head -1 <<<"$o2"
check "the section whole" '^ok$' python3 -c "import sys; t = sys.stdin.read(); print('ok' if '## Padding' in t and t.count('word ') == 1400 else 'no: %d' % t.count('word '))" <<<"$o2"
[ "$n" -le 9000 ] && ok "part 2 fits ($n UTF-16 units)" || no "part 2 fits" "$n"
lg=$(echo '{"source": "compact"}' | sh -c "cd '$W' && python3 harness/rebrief.py h1")
check "with one hook only (no --part), the section is cut and named, as before" 'Cut here to fit .*the section "Padding" of your brief' echo "$lg"
check "and that marker says which board table holds the orders" 'team sql "SELECT \* FROM announce"' echo "$lg"
refute "and points at nothing an agent cannot read" 'harness/|render\.py' echo "$out"
check "the opening paragraph is kept" '^You are `h1`, a helper' sed -n 3p <<<"$out"
check "the Limits section is kept (fixes-1 #6)" '^## Limits$' echo "$out"
check "and Why you are rejoining" '^## Why you are rejoining$' echo "$out"
check "and the journey, in one of the two parts" '^## The journey$' sh -c "printf '%s\n' \"\$1\" \"\$2\"" _ "$out" "$o2"
check "and the digest is kept whole" 'done on main \(0/3\)' echo "$out"
check "the digest comes last" '^ok$' python3 -c "import sys; t = sys.stdin.read(); print('ok' if t.index('## Limits') < t.index('## Why you are rejoining') < t.index('## The run now') else 'no')" <<<"$out"
stop_gateway

# a brief longer than its hooks hold: the last one says what is not shown, and where the orders are
python3 -c "open('$W/docs/helper.md','a').write(''.join('\n## Extra %d\n\n' % i + 'extra ' * 1500 + '\n' for i in range(3)))"
cnt=$(cd "$W" && python3 harness/rebrief.py h1 --count </dev/null)
[ "$cnt" -ge 3 ] && ok "a longer brief needs more parts ($cnt)" || no "a longer brief needs more parts" "$cnt"
o2=$(firek h1 sess-5c 2); n=$(units <<<"$o2")
check "the last hook says the brief is longer than its hooks hold, naming the sections" 'Your brief is longer than its hooks hold: what follows here in it is not shown \(the sections? .*"Extra 2"' echo "$o2"
check "and where the lead's orders are" 'team sql "SELECT \* FROM announce"' echo "$o2"
[ "$n" -le 9000 ] && ok "and still fits ($n UTF-16 units)" || no "and still fits" "$n"
(cd "$W" && python3 harness/mk_settings.py >/dev/null 2>&1)
check "settings written again (as launch.sh does) have a hook per part, and a spare" "^$((cnt + 1))\$" python3 -c "import json; print(len(json.load(open('$W/harness/settings/h1.json'))['hooks']['SessionStart'][0]['hooks']))"
all=""; big=0; for k in $(seq 1 $((cnt + 1))); do o=$(firek h1 sess-5d $k); u=$(units <<<"$o"); [ "$u" -gt "$big" ] && big=$u; all+="$o"$'\n'; done
check "then every section comes back, each once" '^ok$' python3 -c "
import sys; t = sys.stdin.read(); hs = ['## Padding', '## Extra 0', '## Extra 1', '## Extra 2', '## Limits', '## Why you are rejoining']
print('ok' if all(t.count('\n' + h + '\n') == 1 for h in hs) and 'not shown' not in t else 'no: %r' % [(h, t.count(h)) for h in hs])" <<<"$all"
[ "$big" -le 9000 ] && ok "every output fits (the largest: $big UTF-16 units)" || no "every output fits" "$big"
# emoji count twice in Claude Code: a brief of emoji is measured so
python3 -c "open('$W/docs/helper.md','a').write('\n## Emoji\n\n' + '\U0001F535' * 6000 + '\n')"
(cd "$W" && python3 harness/mk_settings.py >/dev/null 2>&1)
nh=$(python3 -c "import json; print(len(json.load(open('$W/harness/settings/h1.json'))['hooks']['SessionStart'][0]['hooks']))")
big=0; for k in $(seq 1 "$nh"); do u=$(firek h1 sess-5e $k | units); [ "$u" -gt "$big" ] && big=$u; done
[ "$big" -le 9000 ] && ok "a brief with 6,000 emoji: every output fits as Claude Code counts it (the largest: $big units)" || no "a brief with emoji fits" "$big"
stop_gateway

# a long brief and a long status (fixes-1 #6): many statements make `team status` long
mk_workdir lead h1; setcfg task.statements "$(python3 -c "import json; print(json.dumps(['statement_with_a_rather_long_name_%03d' % i for i in range(300)]))")"
setup_wd >/dev/null; launch >/dev/null 2>&1
python3 -c "open('$W/docs/helper.md','a').write('\n## Padding\n\n' + 'word ' * 3000 + '\n\n## More padding\n\n' + 'more ' * 50 + '\n')"
start_gateway
out=$(fire h1 sess-6); n=$(wc -c <<<"$out")
[ "$n" -le 9001 ] && ok "a long brief and a long status fit together ($n characters)" || no "a long brief and a long status fit together" "$n"
check "the long status is cut, and says so" 'cut: run `team status` for the rest' echo "$out"
check "Limits, Why and the digest are all there" '^3$' grep -cE '^## (Limits|Why you are rejoining|The run now)' <<<"$out"
check "the long middle section is the one cut" 'the section "Padding" of your brief' echo "$out"
check "a short one after it is kept" '^## More padding$' echo "$out"
stop_gateway

# the other two reasons for a rejoining brief
check "--restart: the brief says the boss restarted this session alone" 'The boss restarted your session alone' sh -c "cd '$W' && python3 harness/render.py h1 --restart"
check "--resume: the brief says the whole run was resumed" 'The whole run was interrupted and has now been resumed' sh -c "cd '$W' && python3 harness/render.py lead --resume"
check "the three share their first line" '^1$' sh -c "cd '$W' && for v in --resume --restart --compact; do python3 harness/render.py h1 \$v | head -1; done | sort -u | wc -l"
refute "a first brief has no 'Why you are rejoining'" 'Why you are rejoining' sh -c "cd '$W' && python3 harness/render.py h1"
check "claude-code.md says how the hook's output shows in a transcript" 'hookName": "SessionStart:compact' cat "$REPO/references/claude-code.md"
finish
