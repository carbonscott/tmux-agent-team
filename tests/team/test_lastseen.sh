#!/bin/bash
# lastseen: boss.sh status prints, for every agent, the minutes since its last record in
# records/actions.jsonl (its own or its subagents'), "never" or "removed", and marks an agent
# silent longer than timing.silent_min as (silent) while the run goes. seen.py --line is the
# one-line view boss-hook.py prints per team.
. "$(dirname "$0")/../lib.sh"
act() {   # act <agent> <seconds ago> [subagent]: one record as the monitor writes it
  python3 -c "
import json, sys, time
r = dict(ts=round(time.time() - float(sys.argv[2]), 3), agent=sys.argv[1], session='s', tool='Bash', input={}, decision='allow', reason='')
if len(sys.argv) > 3: r['subagent'] = sys.argv[3]
open(sys.argv[4], 'a').write(json.dumps(r) + '\n')" "$1" "$2" "${3:-}" "$W/records/actions.jsonl"; }
mk_workdir lead h1 h2 h3; setup_wd; launch >/dev/null 2>&1
S=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['session'])" "$W/config.json")
st() { ( cd / && bash "$W/harness/boss.sh" status 2>&1 ); }

check "with no records, every agent is never seen" "^\[$S\] last seen: lead never, h1 never, h2 never, h3 never\$" st
act lead 10; act h1 200; act h2 30 Explore; act h1 900
check "minutes since each agent's newest record, subagents' included" "^\[$S\] last seen: lead 0 min ago, h1 3 min ago, h2 0 min ago, h3 never\$" st
touch "$W/state/removed/h3"
check "a removed agent is shown as removed" "h3 removed\$" st
setcfg timing.silent_min 2
check "an agent quiet longer than timing.silent_min is marked (silent)" "h1 3 min ago \(silent\), h2 0 min ago" st
python3 -c "import time; open('$W/state/started','w').write(str(time.time() - 600))"; rm -f "$W/state/removed/h3"
check "an agent never seen, that long after the start, is silent too" "h3 never \(silent\)\$" st
check "the setting is listed by boss.sh settings" 'silent_min +2 +\[config\]' sh -c "cd '$W' && harness/boss.sh settings"

# a long file: read from its end, across many blocks, with a bad line in the way
python3 - "$W/records/actions.jsonl" <<'PY'
import json, sys, time
with open(sys.argv[1], "a") as f:
    f.write(json.dumps(dict(ts=time.time() - 420, agent="h3", tool="Bash")) + "\n")
    for i in range(6000):
        f.write(json.dumps(dict(ts=time.time() - 60, agent="h2", tool="Read", input={"file_path": "x" * 40})) + "\n")
    f.write('{"ts": "not a number", "agent": "lead"\n{"agent": "h1"}\n')
PY
check "the newest record is found behind 6000 others and a broken line" "last seen: lead 0 min ago, h1 3 min ago \(silent\), h2 0 min ago, h3 7 min ago \(silent\)\$" st
check "seen.py agrees with a full read of the file" '^ok$' sh -c "cd '$W/harness' && python3 -c \"
import json, seen
full = {}
for l in open('$W/records/actions.jsonl'):
    try:
        d = json.loads(l); full[d['agent']] = max(full.get(d['agent'], 0), float(d['ts']))
    except Exception: pass
print('ok' if seen.last_actions(block=97) == full else (seen.last_actions(block=97), full))\""

# the one-line view of the run
check "--line: session, state, done, time left, last seen" "^\[$S\] RUNNING, 0/3 done, (29|30) min left, last seen: lead 0 min ago, " sh -c "cd / && python3 '$W/harness/seen.py' --line"
python3 -c "import json,time; json.dump(dict(ts=time.time(), agent='h1', tool='Bash', reason='probe'), open('$W/state/HALT','w'))"
check "--line during a pause says HALT" "^\[$S\] HALT, 0/3 done" python3 "$W/harness/seen.py" --line
refute "a paused run marks nobody silent" 'silent' python3 "$W/harness/seen.py" --line
rm -f "$W/state/HALT"
echo '["a", "b"]' > "$W/state/landed.json"; date +%s > "$W/state/DONE"
check "--line after the finish says DONE, with what is done" "^\[$S\] DONE, 2/3 done, " python3 "$W/harness/seen.py" --line
refute "a finished run marks nobody silent" 'silent' st
rm -f "$W/state/DONE"; rm -f "$STUB_DIR/session"
check "--line with no session says INTERRUPTED" "^\[$S\] INTERRUPTED, " python3 "$W/harness/seen.py" --line

mk_workdir lead h1; setup_wd
check "--line before launch says NEW, not started" "^\[tat-[^]]*\] NEW, 0/3 done, not started, last seen: lead never, h1 never\$" python3 "$W/harness/seen.py" --line
finish
