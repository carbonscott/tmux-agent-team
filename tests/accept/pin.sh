#!/bin/bash
# Acceptance: a run records its Claude Code version at setup (state/claude.json), and every session of the
# run runs that binary with the updater off; a run without the record runs plain `claude` as before.
. "$(dirname "$0")/../lib.sh"
unset DISABLE_AUTOUPDATER
export TEAM_CLAUDE_VERSIONS_DIR=$REPO/tests/stubs/versions      # stub versions 9.0.1 and 9.0.2; `claude` on PATH is 9.0.2
rec() { python3 -c "import json, sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])" "$W/state/claude.json" "$1"; }
run() { rm -f "$STUB_DIR/claude.runs.jsonl"; ( cd "$W" && timeout 30 bash harness/run-agent.sh "$@" ) </dev/null >/dev/null 2>&1; tail -1 "$STUB_DIR/claude.runs.jsonl"; }

mk_workdir lead h1; setup_wd
check "the default records the version claude on PATH is" '^9\.0\.2$' rec version
check "state/claude.json names the binary, in the tools folder" "^$W/tools/claude-9\.0\.2/claude\$" rec path
check "the state folder conf.py --show lists first holds it" "^  state +$W/state " sh -c "cd '$W' && harness/py harness/conf.py --show | grep -E '^\s*state\s' | head -1"

mk_workdir lead h1; setcfg claude_version '"9.0.1"'; setup_wd
check "claude_version picks another version" '^9\.0\.1$' rec version
check "an agent runs it, with DISABLE_AUTOUPDATER=1" "\"bin\": \"$W/tools/claude-9\.0\.1/claude\", \"version\": \"9\.0\.1\", \"DISABLE_AUTOUPDATER\": \"1\"" run h1
check "a restarted agent too" "\"version\": \"9\.0\.1\", \"DISABLE_AUTOUPDATER\": \"1\"" run h1 --restart
check "boss.sh settings shows the pin and the version installed now" '^claude code: pinned 9\.0\.1 at .*; installed now: 9\.0\.2$' sh -c "cd '$W' && harness/boss.sh settings"
setcfg claude_version '"9.0.2"'; ( cd "$W" && ./setup.sh >/dev/null 2>&1 )
check "a second setup keeps the pin" '^9\.0\.1$' rec version

mk_workdir lead h1; setcfg claude_version '"9.0.7"'
check "a version that is not installed is refused, naming the ones found" 'Versions found in .*: 9\.0\.1 9\.0\.2' sh -c "cd '$W' && ./setup.sh 2>&1"
[ ! -e "$W/state/claude.json" ] && ok "  and nothing is recorded" || no "  and nothing is recorded"

mk_workdir lead h1; setup_wd; rm -f "$W/state/claude.json"     # a run set up before pins: no record, and no mark
python3 -c "import json, sys; d = json.load(open(sys.argv[1])); d.pop('claude', None); json.dump(d, open(sys.argv[1], 'w'))" "$W/paths.pin.json"
check "a run with no record runs plain claude from PATH, the updater untouched" "\"bin\": \"$REPO/tests/stubs/claude\", \"version\": \"9\.0\.2\", \"DISABLE_AUTOUPDATER\": null" run h1
finish
