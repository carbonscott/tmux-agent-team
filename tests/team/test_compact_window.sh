#!/bin/bash
# Team tests for the compaction window: config.json compact_window (the lead and every helper, default 400000),
# agent_compact_windows (single agents) and boss_compact_window (the boss's own session, default 1000000). Each
# agent's settings carry its window as a top-level autoCompactWindow, and no carried modelSettings entry keeps a
# window of its own (it would beat the top-level key); boss.settings.json carries the boss's; bad values are
# refused; a stray CLAUDE_CODE_AUTO_COMPACT_WINDOW or CLAUDE_AUTOCOMPACT_PCT_OVERRIDE never reaches a session;
# a config.json without the keys sets up and launches as before.
. "$(dirname "$0")/../lib.sh"
conf() { ( cd "$W" && python3 harness/conf.py "$@" 2>&1 ); }
win() { python3 -c "import json, sys; v = json.load(open(sys.argv[1])).get('autoCompactWindow'); print(type(v).__name__, v)" "$1"; }
ms() { python3 -c "import json, sys; print(json.dumps(json.load(open(sys.argv[1])).get('modelSettings'), sort_keys=True))" "$1"; }
notes() { printf '# BOSS.md\n\nteam: %s\n\n## Log\n' "$W" > "$W/BOSS.md"; }
arm() { ( cd "$W" && bash harness/boss.sh arm-boss "$W/BOSS.md" 2>&1 ); }
unset CLAUDE_CODE_AUTO_COMPACT_WINDOW CLAUDE_AUTOCOMPACT_PCT_OVERRIDE

# --- the defaults: a config.json that names none of the keys
mk_workdir lead h1 h2
refute "the template's config.json names none of the keys" 'compact_window' cat "$W/config.json"
setup_wd && ok "a config.json without the keys sets up" || no "a config.json without the keys sets up"
for a in lead h1 h2; do
  check "$a's settings carry autoCompactWindow 400000, a number" '^int 400000$' win "$W/harness/settings/$a.json"
done
check "setup.sh says each agent's window"            '^compaction window \(autoCompactWindow\), in tokens: lead 400000, h1 400000, h2 400000$' cat "$TOP/setup.log"
show=$(conf --show)
check "--show: compact_window, its default"          '^  compact_window +\[default\] 400000   \(the compaction window of the lead and every helper' echo "$show"
check "--show: agent_compact_windows, its default"   '^  agent_compact_windows +\[default\] \{\}   \(' echo "$show"
check "--show: boss_compact_window, its default"     "^  boss_compact_window +\[default\] 1000000   \(the compaction window of the boss's own session" echo "$show"
check "--show: one line with every session's window" '^compaction windows \(tokens\): lead=400000 h1=400000 h2=400000 boss=1000000$' echo "$show"
# the judges read --show by these patterns (first match): they still find the state folder, the board and its archive
for kv in "state $W/state" "board $W/state/board.db" "archive $W/state/board.archive.db"; do
  k=${kv%% *}; want=${kv#* }
  got=$(python3 -c "import re, sys; m = re.search(r'^\s*%s\s+(\S+)' % sys.argv[1], sys.argv[2], re.M); print(m.group(1) if m else '')" "$k" "$show")
  [ "$got" = "$want" ] && ok "--show: the first line matching ^\\s*$k\\s+ still names $want" || no "--show: ^\\s*$k\\s+ names $want" "got: $got"
done
notes; out=$(arm)
check "boss.settings.json carries the boss's window, 1000000" '^int 1000000$' win "$W/boss.settings.json"
check "arm-boss says the boss's window"              "^\[[^]]*\] the boss's compaction window: 1000000 tokens" echo "$out"
check "boss.settings.json keeps its hooks"           '^compact,startup,resume,clear$' python3 -c "
import json; print(','.join(e['matcher'] for e in json.load(open('$W/boss.settings.json'))['hooks']['SessionStart']))"
launch >/dev/null 2>&1 && ok "a config.json without the keys launches" || no "a config.json without the keys launches" "$(launch 2>&1 | tail -3)"
check "  and the launch wrote the windows again"     '^int 400000$' win "$W/harness/settings/h2.json"

# --- a run-wide value, one agent's own, the boss's own
mk_workdir lead h1 h2
setcfg compact_window 600000; setcfg agent_compact_windows '{"h1": 150000}'; setcfg boss_compact_window 300000
setup_wd && ok "setup with all three keys" || no "setup with all three keys"
check "the lead takes the run-wide value"            '^int 600000$' win "$W/harness/settings/lead.json"
check "h2 too"                                       '^int 600000$' win "$W/harness/settings/h2.json"
check "h1 takes its own"                             '^int 150000$' win "$W/harness/settings/h1.json"
show=$(conf --show)
check "--show marks compact_window as config"        '^  compact_window +\[config \] 600000 ' echo "$show"
check "--show marks agent_compact_windows as config" '^  agent_compact_windows +\[config \] \{"h1": 150000\} ' echo "$show"
check "--show marks boss_compact_window as config"   '^  boss_compact_window +\[config \] 300000 ' echo "$show"
check "--show: every session's window"               '^compaction windows \(tokens\): lead=600000 h1=150000 h2=600000 boss=300000$' echo "$show"
notes; arm >/dev/null
check "boss.settings.json carries 300000"            '^int 300000$' win "$W/boss.settings.json"
setcfg compact_window 400000.0; setcfg agent_compact_windows '{"lead": 2e5}'
check "a whole number written as 400000.0 or 2e5 passes the check" '^$' conf --check
( cd "$W" && python3 harness/mk_settings.py >/dev/null )
check "  and is written as a whole number"           '^int 200000$' win "$W/harness/settings/lead.json"
check "  the others take 400000"                     '^int 400000$' win "$W/harness/settings/h1.json"
setcfg compact_window 100000
check "100000, the smallest, passes"                 '^$' conf --check

# --- bad values are refused, by name
for v in 99999 0 -400000 '"400k"' '"400000"' true null 150000.5 '[400000]'; do
  setcfg compact_window "$v"
  check "compact_window $v is refused"               "\"compact_window\" must be a whole number of tokens of at least 100000, not " conf --check
done
setcfg compact_window 400000
for v in 50000 '"1M"' false; do
  setcfg boss_compact_window "$v"
  check "boss_compact_window $v is refused"          "\"boss_compact_window\" must be a whole number of tokens of at least 100000" conf --check
done
setcfg boss_compact_window 1000000; setcfg agent_compact_windows '{"h1": 150000}'
check "agent_compact_windows for an agent of the run passes" '^$' conf --check
setcfg agent_compact_windows '{"h9": 150000}'
check "an agent that is not in the run is refused"   '"agent_compact_windows" names "h9", which is not an agent of this run \(the agents: lead, h1, h2\)' conf --check
setcfg agent_compact_windows '{"h1": "150k"}'
check "a string is refused"                          '"agent_compact_windows".h1 must be a whole number of tokens of at least 100000, not "150k"' conf --check
setcfg agent_compact_windows '{"h1": 99000}'
check "under 100000 is refused"                      '"agent_compact_windows".h1 must be a whole number of tokens of at least 100000, not 99000' conf --check
setcfg agent_compact_windows '[150000]'
check "a list is refused"                            '"agent_compact_windows" must be an object' conf --check
setcfg agent_compact_windows '{"h1": 1000}'
check "setup.sh stops on a bad window"               'fix the settings' sh -c "cd '$W' && ./setup.sh 2>&1"
launch_out=$(cd "$W" && ./launch.sh 2>&1)
check "launch.sh refuses it too"                     'agent_compact_windows".h1 must be .* Nothing was started' sh -c "printf '%s' \"\$1\" | tr '\n' ' '" _ "$launch_out"
setcfg agent_compact_windows '{}'; setcfg boss_compact_window '"big"'
check "arm-boss refuses a bad boss window"           'refused: "boss_compact_window" must be a whole number' arm
setcfg boss_compact_window 1000000

# --- the owner's per-model windows are not carried over (they would beat the top-level key); their other keys are
cc=$TOP/cc; mkdir -p "$cc"
cat > "$cc/settings.json" <<'JSON'
{"model": "opus", "autoCompactWindow": 900000,
 "modelSettings": {"claude-opus-5-5": {"effortLevel": "xhigh", "autoCompactWindow": 1000000},
                   "claude-fable-5-2": {"autoCompactWindow": "auto"}, "claude-opus-5": {"effortLevel": "medium"}}}
JSON
mk_workdir lead h1; setcfg agent_compact_windows '{"h1": 150000}'
CLAUDE_CONFIG_DIR=$cc setup_wd
for a in lead h1; do
  check "$a: no modelSettings entry keeps an autoCompactWindow; the other keys stay" \
    '^\{"claude-fable-5-2": \{\}, "claude-opus-5": \{"effortLevel": "medium"\}, "claude-opus-5-5": \{"effortLevel": "xhigh"\}\}$' ms "$W/harness/settings/$a.json"
done
check "the lead's window is the run's, not the owner's" '^int 400000$' win "$W/harness/settings/lead.json"
check "h1's is its own"                              '^int 150000$' win "$W/harness/settings/h1.json"
check "the owner's model is still carried over"      '^"opus"$' python3 -c "import json; print(json.dumps(json.load(open('$W/harness/settings/h1.json'))['model']))"
check "the owner's settings file is left as it was"  '"autoCompactWindow": 1000000' cat "$cc/settings.json"
mk_workdir lead h1; setcfg model '"claude-sonnet-5"'; CLAUDE_CONFIG_DIR=$cc setup_wd
check "with config.json model set: no modelSettings, the run's window" '^null int 400000$' sh -c "echo \$(python3 -c \"import json; print(json.dumps(json.load(open('$W/harness/settings/h1.json')).get('modelSettings')))\") \$(python3 -c \"import json; v = json.load(open('$W/harness/settings/h1.json'))['autoCompactWindow']; print(type(v).__name__, v)\")"

# --- a stray variable in the shell that starts a session never reaches it
mk_workdir lead h1; setup_wd
rm -f "$STUB_DIR/claude.runs.jsonl"
( cd "$W" && CLAUDE_CODE_AUTO_COMPACT_WINDOW=123456 CLAUDE_AUTOCOMPACT_PCT_OVERRIDE=50 timeout 30 bash harness/run-agent.sh h1 ) </dev/null >/dev/null 2>&1
check "run-agent.sh: neither variable reaches the agent's claude" '"CLAUDE_CODE_AUTO_COMPACT_WINDOW": null, "CLAUDE_AUTOCOMPACT_PCT_OVERRIDE": null' tail -1 "$STUB_DIR/claude.runs.jsonl"
rm -f "$STUB_DIR/claude.runs.jsonl"
( cd "$W" && CLAUDE_CODE_AUTO_COMPACT_WINDOW=123456 CLAUDE_AUTOCOMPACT_PCT_OVERRIDE=50 timeout 30 bash harness/run-agent.sh h1 --restart ) </dev/null >/dev/null 2>&1
check "  nor a restarted one's"                     '"CLAUDE_CODE_AUTO_COMPACT_WINDOW": null, "CLAUDE_AUTOCOMPACT_PCT_OVERRIDE": null' tail -1 "$STUB_DIR/claude.runs.jsonl"
notes; rm -f "$STUB_DIR/session"; : > "$STUB_DIR/calls.log"
CLAUDE_CODE_AUTO_COMPACT_WINDOW=123456 BOSS_START_WAIT_S=1 bash "$W/harness/launch-boss.sh" --no-rc >/dev/null 2>&1
nl=$(grep 'new-session' "$STUB_DIR/calls.log")
check "launch-boss.sh: the boss's session unsets both before claude starts" " -c $W unset CLAUDE_CODE_AUTO_COMPACT_WINDOW CLAUDE_AUTOCOMPACT_PCT_OVERRIDE; .*--settings $W/boss.settings.json" echo "$nl"
cmd=$(sed -n "s/^tmux new-session -d -s [^ ]* -x 200 -y 50 -c [^ ]* //p" "$STUB_DIR/calls.log" | sed 's/; echo .\[claude exited.*//')
rm -f "$STUB_DIR/claude.runs.jsonl"
( cd "$W" && CLAUDE_CODE_AUTO_COMPACT_WINDOW=123456 CLAUDE_AUTOCOMPACT_PCT_OVERRIDE=50 timeout 30 bash -c "$cmd" ) </dev/null >/dev/null 2>&1
check "  run as the pane runs it, the boss's claude gets neither" '"CLAUDE_CODE_AUTO_COMPACT_WINDOW": null, "CLAUDE_AUTOCOMPACT_PCT_OVERRIDE": null' tail -1 "$STUB_DIR/claude.runs.jsonl"
check "  and its settings carry the boss's window"  '^int 1000000$' win "$W/boss.settings.json"
finish
