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

mk_workdir lead h1 h2; setup_wd; launch >/dev/null 2>&1
check "every agent's settings carry one SessionStart hook, matcher compact" '^\[\["compact", \[".*/harness/rebrief\.py h1"\]\]\]$' hookcmd h1 all
check "the lead's runs rebrief.py lead" 'rebrief\.py lead$' hookcmd lead

start_gateway
out=$(fire h1 sess-1); first=$(cd "$W" && python3 harness/render.py h1 --resume | head -1)
[ "$(head -1 <<<"$out")" = "[harness] Your context was compacted. Your brief and the run's status follow." ] \
  && ok "the output opens with the [harness] line" || no "the output opens with the [harness] line" "$(head -3 <<<"$out")"
[ "$(sed -n 3p <<<"$out")" = "$first" ] && ok "then the rejoining brief's first line" || no "then the rejoining brief's first line" "$(sed -n 3p <<<"$out")"
check "the brief says why: a compaction" 'Your session.s context was compacted' echo "$out"
check "a team status digest follows the brief" '## The run now \(`team status`\)' echo "$out"
check "the digest is the gateway's own answer" 'done on main \(0/3\)' echo "$out"
check "the digest comes after the brief" '^ok$' python3 -c "import sys; t = sys.stdin.read(); print('ok' if t.index('Why you are rejoining') < t.index('## The run now') else 'no')" <<<"$out"
n=$(wc -c <<<"$out"); [ "$n" -lt 9100 ] && ok "the output is under Claude Code's limit ($n characters)" || no "the output is under Claude Code's limit" "$n"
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
python3 -c "open('$W/docs/helper.md','a').write('\n## Padding\n\n' + 'word ' * 4000 + '\n')"
start_gateway
out=$(fire h1 sess-5); n=$(wc -c <<<"$out")
[ "$n" -le 9001 ] && ok "a long brief is cut to fit ($n characters)" || no "a long brief is cut to fit" "$n"
check "the cut is marked, naming the section cut" 'Cut here to fit .*the section "Padding" of your brief' echo "$out"
check "the marker says which board table holds the orders" 'team sql "SELECT \* FROM announce"' echo "$out"
refute "and points at nothing an agent cannot read" 'harness/|render\.py' echo "$out"
check "the opening paragraph is kept" '^You are `h1`, a helper' sed -n 3p <<<"$out"
check "the Limits section is kept (fixes-1 #6)" '^## Limits$' echo "$out"
check "and Why you are rejoining" '^## Why you are rejoining$' echo "$out"
check "and the journey, which fits" '^## The journey$' echo "$out"
check "and the digest is kept whole" 'done on main \(0/3\)' echo "$out"
check "the digest comes last" '^ok$' python3 -c "import sys; t = sys.stdin.read(); print('ok' if t.index('## Limits') < t.index('## Why you are rejoining') < t.index('## The run now') else 'no')" <<<"$out"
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
