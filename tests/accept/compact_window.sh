#!/bin/bash
# Acceptance: every session of a run takes its compaction window from config.json. The lead and every helper
# get compact_window (default 400000) or their own in agent_compact_windows, as a top-level autoCompactWindow in
# their settings, with no per-model window carried over from the owner's settings to beat it; the boss's session
# gets boss_compact_window (default 1000000) in boss.settings.json. Bad values are refused; an old config.json
# without the keys sets up as before.
. "$(dirname "$0")/../lib.sh"
win() { python3 -c "import json, sys; print(json.load(open(sys.argv[1])).get('autoCompactWindow'))" "$1"; }
unset CLAUDE_CODE_AUTO_COMPACT_WINDOW CLAUDE_AUTOCOMPACT_PCT_OVERRIDE
mk_workdir lead h1 h2; cc=$TOP/cc; mkdir -p "$cc"
echo '{"model": "opus", "modelSettings": {"claude-opus-5-5": {"effortLevel": "xhigh", "autoCompactWindow": 1000000}}}' > "$cc/settings.json"
CLAUDE_CONFIG_DIR=$cc setup_wd && ok "a config.json without the keys sets up" || no "a config.json without the keys sets up"
check "the defaults: 400000 for the lead"            '^400000$'  win "$W/harness/settings/lead.json"
check "  and for a helper"                           '^400000$'  win "$W/harness/settings/h2.json"
check "the owner's per-model window is not carried; its effort is" '^\{"claude-opus-5-5": \{"effortLevel": "xhigh"\}\}$' python3 -c "
import json; print(json.dumps(json.load(open('$W/harness/settings/h1.json'))['modelSettings']))"
printf '# BOSS.md\n\nteam: %s\n\n## Log\n' "$W" > "$W/BOSS.md"; ( cd "$W" && harness/boss.sh arm-boss "$W/BOSS.md" >/dev/null )
check "the boss's default: 1000000 in boss.settings.json" '^1000000$' win "$W/boss.settings.json"
check "boss.sh settings shows every session's window" '^compaction windows \(tokens\): lead=400000 h1=400000 h2=400000 boss=1000000$' sh -c "cd '$W' && harness/boss.sh settings"

setcfg compact_window 500000; setcfg agent_compact_windows '{"h1": 150000}'; setcfg boss_compact_window 300000
( cd "$W" && CLAUDE_CONFIG_DIR=$cc harness/py harness/mk_settings.py >/dev/null && harness/boss.sh arm-boss "$W/BOSS.md" >/dev/null )
check "a run-wide value"                             '^500000$'  win "$W/harness/settings/lead.json"
check "one agent's own"                              '^150000$'  win "$W/harness/settings/h1.json"
check "the boss's own"                               '^300000$'  win "$W/boss.settings.json"
check "boss.sh settings: each with its value and source" '  compact_window +\[config \] 500000 .*agent_compact_windows +\[config \] \{"h1": 150000\} .*boss_compact_window +\[config \] 300000 ' sh -c "cd '$W' && harness/boss.sh settings | tr '\n' ' '"

setcfg compact_window 90000
check "under 100000 is refused"                      'compact_window" must be a whole number of tokens of at least 100000' sh -c "cd '$W' && ./setup.sh 2>&1"
setcfg compact_window '"400k"'
check "a string is refused"                          'compact_window" must be a whole number of tokens of at least 100000, not "400k"' sh -c "cd '$W' && ./setup.sh 2>&1"
setcfg compact_window 400000; setcfg agent_compact_windows '{"h7": 150000}'
check "an agent not in the run is refused"           'names "h7", which is not an agent of this run' sh -c "cd '$W' && ./setup.sh 2>&1"
finish
