#!/bin/bash
# The Claude Code version pin: setup.sh records the run's version in state/claude.json (config.json
# "claude_version", or the version `claude` on PATH is), with the binary hard-linked into the tools
# folder; every session of the run (run-agent.sh, boss.sh restart, launch-boss.sh, the commands arm-boss
# prints) runs that binary with DISABLE_AUTOUPDATER=1, and the settings carry it too. A missing binary is
# refused, a later setup keeps the pin, and a run set up before pins runs plain `claude` as before.
# The stub claude (tests/stubs/claude, 9.0.2) and its copies in tests/stubs/versions/ (9.0.1, 9.0.2, and 9.0.9,
# which answers --version with nonsense) stand in for Claude Code and the installer's versions folder.
. "$(dirname "$0")/../lib.sh"
unset DISABLE_AUTOUPDATER
export TEAM_CLAUDE_VERSIONS_DIR=$REPO/tests/stubs/versions
rec() { python3 -c "import json, sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])" "$W/state/claude.json" "$1"; }
lastrun() { tail -1 "$STUB_DIR/claude.runs.jsonl" 2>/dev/null; }
agent() { rm -f "$STUB_DIR/claude.runs.jsonl"; ( cd "$W" && timeout 30 bash harness/run-agent.sh "$@" ) </dev/null 2>&1; }
show() { ( cd "$W" && harness/boss.sh settings ); }
inode() { stat -c %i "$1"; }

# --- the default: the version `claude` on PATH is
mk_workdir lead h1; setup_wd
P=$W/tools/claude-9.0.2/claude
check "setup records the PATH version (9.0.2) in state/claude.json" '^9\.0\.2$' rec version
check "  with the binary in the tools folder" "^$P\$" rec path
check "  and says so, and how" "^claude version: pinned this run to Claude Code 9\.0\.2: $P, a (hard link|copy \(a hard link was impossible: .*\)) of $REPO/tests/stubs/claude" cat "$TOP/setup.log"
if [ "$(rec how)" = "hard link" ]; then
  [ "$(inode "$P")" = "$(inode "$REPO/tests/stubs/claude")" ] && ok "  a hard link: the same inode" || no "  a hard link: the same inode"
else ok "  a copy (another filesystem): $(rec how)"; fi
check "the first line of boss.sh settings that starts with state is the state folder" "^  state +$W/state " sh -c "cd '$W' && harness/boss.sh settings | grep -E '^\s*state\s' | head -1"
check "boss.sh settings shows claude_version with its source" '^  claude_version +\[default\] ""' show
check "  and the pin: version, path, how, and the version installed now" "^claude code: pinned 9\.0\.2 at $P \(hard link|copy\); installed now: 9\.0\.2\$" show
check "the agents' settings turn the updater off" '^1$' python3 -c "import json; print(json.load(open('$W/harness/settings/h1.json'))['env']['DISABLE_AUTOUPDATER'])"
# run-agent.sh: the recorded binary, the updater off
out=$(agent h1)
check "run-agent.sh runs the recorded binary" "\"bin\": \"$P\"" lastrun
check "  with DISABLE_AUTOUPDATER=1" '"DISABLE_AUTOUPDATER": "1"' lastrun
check "  as team-h1 with its settings" '"--name", "team-h1"' cat "$STUB_DIR/claude.argv.json"

# --- claude_version picks another version from the versions folder
mk_workdir lead h1; setcfg claude_version '"9.0.1"'; setup_wd
P1=$W/tools/claude-9.0.1/claude
check "claude_version 9.0.1: recorded" '^9\.0\.1$' rec version
check "  from the versions folder" "^$TEAM_CLAUDE_VERSIONS_DIR/9\.0\.1\$" rec source
check "  boss.sh settings: claude_version [config]" '^  claude_version +\[config \] "9\.0\.1"' show
check "  and the pin beside the version installed now" "^claude code: pinned 9\.0\.1 at $P1 .*installed now: 9\.0\.2\$" show
agent h1 >/dev/null
check "run-agent.sh runs 9.0.1" "\"bin\": \"$P1\", \"version\": \"9\.0\.1\", \"DISABLE_AUTOUPDATER\": \"1\"" lastrun
# a second setup keeps the pin, even when config.json asks for another now
ts=$(rec ts); setcfg claude_version '"9.0.2"'
out=$( cd "$W" && ./setup.sh 2>&1 ); rc=$?
[ $rc -eq 0 ] && ok "a second setup.sh succeeds" || no "a second setup.sh succeeds" "$out"
check "  and keeps the recorded pin" '^claude version: this run is pinned to Claude Code 9\.0\.1 .*: kept$' echo "$out"
check "  saying that config.json now asks for another, and how to change it on purpose" 'NOTE config.json "claude_version" is now 9\.0\.2, but a run keeps its pin\. To change it on purpose: harness/py harness/claudepin\.py --repin' echo "$out"
[ "$(rec version) $(rec ts)" = "9.0.1 $ts" ] && ok "  state/claude.json is unchanged" || no "  state/claude.json is unchanged" "$(cat "$W/state/claude.json")"
# boss.sh restart: the fresh session runs the recorded binary
launch >/dev/null 2>&1; S=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['session'])" "$W/config.json")
echo "x team-h1 y" > "$STUB_DIR/pane"; : > "$STUB_DIR/calls.log"
out=$( cd / && bash "$W/harness/boss.sh" restart h1 2>&1 ); rc=$?
[ $rc -eq 0 ] && ok "boss.sh restart h1" || no "boss.sh restart h1" "rc=$rc $out"
cmd=$(sed -n "s/^tmux respawn-pane -k -t =$S:=h1 -c [^ ]* //p" "$STUB_DIR/calls.log")
check "  respawns the window with run-agent.sh" 'run-agent\.sh h1 --restart$' echo "$cmd"
rm -f "$STUB_DIR/claude.runs.jsonl"; ( cd "$W/ws/h1" && timeout 30 bash -c "$cmd" ) </dev/null >/dev/null 2>&1
check "  and that window runs the recorded binary, with the updater off" "\"bin\": \"$P1\", \"version\": \"9\.0\.1\", \"DISABLE_AUTOUPDATER\": \"1\"" lastrun
check "  with the rejoining brief" 'The boss restarted your session alone' cat "$STUB_DIR/claude.argv.json"
# the boss: launch-boss.sh starts the recorded binary with the updater off; arm-boss's settings and commands too
printf '# BOSS.md\n\nteam: %s\n\n## Log\n' "$W" > "$W/BOSS.md"; rm -f "$STUB_DIR/session"; : > "$STUB_DIR/calls.log"
out=$(BOSS_START_WAIT_S=1 bash "$W/harness/launch-boss.sh" --no-rc 2>&1)
nl=$(grep 'new-session' "$STUB_DIR/calls.log")
check "launch-boss.sh starts the recorded binary, the updater off" "new-session -d -s boss-$S .* export DISABLE_AUTOUPDATER=1; $P1 --name boss-$S --settings $W/boss.settings.json -- " echo "$nl"
check "  and says what it started" "started the tmux session boss-$S in $W: DISABLE_AUTOUPDATER=1 $P1 --name boss-$S" echo "$out"
check "boss.settings.json turns the updater off" '^1$' python3 -c "import json; print(json.load(open('$W/boss.settings.json'))['env']['DISABLE_AUTOUPDATER'])"
out=$(bash "$W/harness/boss.sh" arm-boss "$W/BOSS.md" 2>&1)
check "arm-boss prints the recorded binary to start the boss with" "start the boss session with: +DISABLE_AUTOUPDATER=1 $P1 --settings $W/boss.settings.json\$" echo "$out"
check "  and to carry on its conversation" "carry on its last conversation with: DISABLE_AUTOUPDATER=1 $P1 --continue --settings" echo "$out"
# a missing recorded binary is refused: nothing falls back to another version
mv "$P1" "$TOP/pinned.bak"
out=$(agent h1)
check "a missing recorded binary: run-agent.sh refuses with a clear line" "refused: this run is pinned to Claude Code 9\.0\.1, but its binary $P1 is missing .*Nothing falls back to another version" echo "$out"
[ ! -s "$STUB_DIR/claude.runs.jsonl" ] && ok "  and starts no claude at all" || no "  and starts no claude at all" "$(cat "$STUB_DIR/claude.runs.jsonl")"
rm -f "$STUB_DIR/session"; out=$(BOSS_START_WAIT_S=1 bash "$W/harness/launch-boss.sh" 2>&1); rc=$?
[ $rc -eq 2 ] && ok "  launch-boss.sh refuses too (exit 2)" || no "  launch-boss.sh refuses too (exit 2)" "rc=$rc $out"
check "  with the same line" 'refused: this run is pinned to Claude Code 9\.0\.1, but its binary .* is missing' echo "$out"
out=$( cd "$W" && ./setup.sh 2>&1 ); rc=$?
[ $rc -ne 0 ] && ok "  and setup.sh refuses (rc=$rc)" || no "  and setup.sh refuses" "$out"
check "  naming the missing binary" "the recorded binary $P1 is missing" echo "$out"
check "boss.sh settings marks it MISSING" "^claude code: pinned 9\.0\.1 at $P1 \(.*, MISSING\)" show
# a binary that is not the recorded version is refused as well
cp "$TEAM_CLAUDE_VERSIONS_DIR/9.0.2" "$P1"
out=$(agent h1)
check "a recorded path holding another version: refused" "refused: this run is pinned to Claude Code 9\.0\.1, but $P1 says it is 9\.0\.2" echo "$out"
mv "$TOP/pinned.bak" "$P1"
# --repin: on purpose
out=$( cd "$W" && harness/py harness/claudepin.py --repin 2>&1 )
check "--repin records config.json's version now, saying what it was" '^claude version: pinned this run to Claude Code 9\.0\.2 \(was 9\.0\.1\)' echo "$out"
check "  and what to do next" 'run \./setup\.sh .*then start the sessions again' echo "$out"
check "  state/claude.json has it" '^9\.0\.2$' rec version

# --- refusals at setup
mk_workdir lead h1; setcfg claude_version '"9.0.7"'
out=$( cd "$W" && ./setup.sh 2>&1 ); rc=$?
[ $rc -ne 0 ] && ok "a version that is not in the versions folder is refused (rc=$rc)" || no "a missing version is refused" "$out"
check "  naming the versions found" "\"claude_version\" is 9\.0\.7, but $TEAM_CLAUDE_VERSIONS_DIR/9\.0\.7 is not there\. Versions found in $TEAM_CLAUDE_VERSIONS_DIR: 9\.0\.1 9\.0\.2 9\.0\.9\$" echo "$out"
[ ! -e "$W/state/claude.json" ] && ok "  and records nothing" || no "  and records nothing"
[ ! -d "$W/central.git" ] && ok "  and sets nothing else up" || no "  and sets nothing else up"
setcfg claude_version '"9.0.9"'
out=$( cd "$W" && ./setup.sh 2>&1 ); rc=$?
check "a binary whose own --version says something else is refused" "$TEAM_CLAUDE_VERSIONS_DIR/9\.0\.9 says it is nothing, not 9\.0\.9" echo "$out"
[ $rc -ne 0 ] && ok "  (rc=$rc)" || no "  rc" "$rc"
setcfg claude_version '"../9.0.1"'
check "a value that is not a version is refused by the settings check" '"claude_version" must be a version such as "2\.1\.350"' sh -c "cd '$W' && ./setup.sh 2>&1"
setcfg claude_version '"9.0.1"'
( cd "$W" && ./setup.sh >/dev/null 2>&1 ) && ok "fixed, setup.sh then succeeds" || no "fixed, setup.sh then succeeds"
check "  and records 9.0.1" '^9\.0\.1$' rec version

# --- a hard link is impossible (the tools folder on another filesystem): a copy, said so
if [ -d /dev/shm ] && [ -w /dev/shm ]; then
  SHM=$(mktemp -d /dev/shm/tat-pin.XXXXXX)
  mk_workdir lead h1; TEAM_TOOLS_DIR=$SHM/tools setup_wd
  check "tools on another filesystem: the binary is copied, and setup says so" "a copy \(a hard link was impossible: .*\) of $REPO/tests/stubs/claude" cat "$TOP/setup.log"
  check "  state/claude.json says copy" '^copy$' rec how
  agent h1 >/dev/null
  check "  and the agents run that copy" "\"bin\": \"$SHM/tools/claude-9\.0\.2/claude\"" lastrun
  rm -rf "$SHM"
else ok "no /dev/shm here: the copy case is not shown"; fi

# --- a run set up before pins (no state/claude.json): plain `claude` from PATH, the updater untouched
# (nor the mark setup now leaves in paths.pin.json: a pinned run whose record is lost is refused, test_pin_safety.sh)
mk_workdir lead h1; setup_wd
rm -f "$W/state/claude.json"; rm -rf "$W"/tools/claude-*
python3 -c "import json, sys; d = json.load(open(sys.argv[1])); d.pop('claude', None); json.dump(d, open(sys.argv[1], 'w'))" "$W/paths.pin.json"
out=$( cd "$W" && ./setup.sh 2>&1 ); rc=$?
[ $rc -eq 0 ] && ok "an old run: setup.sh still succeeds" || no "an old run: setup.sh still succeeds" "$out"
check "  and says it is not pinned, and how to pin it" 'set up before Claude Code versions were pinned: its sessions run `claude` from PATH, as before\. To pin it: harness/py harness/claudepin\.py --repin' echo "$out"
[ ! -e "$W/state/claude.json" ] && ok "  and records nothing (no silent pin)" || no "  and records nothing" "$(cat "$W/state/claude.json")"
refute "  its agents' settings leave the updater alone" 'DISABLE_AUTOUPDATER' cat "$W/harness/settings/h1.json"
check "  boss.sh settings says not pinned" '^claude code: not pinned \(set up before pins: `claude` from PATH\); installed now: 9\.0\.2$' show
agent h1 >/dev/null
check "  run-agent.sh runs plain claude from PATH" "\"bin\": \"$REPO/tests/stubs/claude\", \"version\": \"9\.0\.2\", \"DISABLE_AUTOUPDATER\": null" lastrun
launch >/dev/null 2>&1; S=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['session'])" "$W/config.json")
echo "x team-h1 y" > "$STUB_DIR/pane"; : > "$STUB_DIR/calls.log"
( cd / && bash "$W/harness/boss.sh" restart h1 >/dev/null 2>&1 )
cmd=$(sed -n "s/^tmux respawn-pane -k -t =$S:=h1 -c [^ ]* //p" "$STUB_DIR/calls.log")
rm -f "$STUB_DIR/claude.runs.jsonl"; ( cd "$W/ws/h1" && timeout 30 bash -c "$cmd" ) </dev/null >/dev/null 2>&1
check "  a restart runs plain claude too" "\"bin\": \"$REPO/tests/stubs/claude\", \"version\": \"9\.0\.2\", \"DISABLE_AUTOUPDATER\": null" lastrun
printf '# BOSS.md\n\nteam: %s\n\n## Log\n' "$W" > "$W/BOSS.md"; rm -f "$STUB_DIR/session"; : > "$STUB_DIR/calls.log"
BOSS_START_WAIT_S=1 bash "$W/harness/launch-boss.sh" --no-rc >/dev/null 2>&1
nl=$(grep 'new-session' "$STUB_DIR/calls.log")
check "  launch-boss.sh starts plain claude" "new-session -d -s boss-$S -x 200 -y 50 -c $W unset CLAUDE_CODE_AUTO_COMPACT_WINDOW CLAUDE_AUTOCOMPACT_PCT_OVERRIDE; claude --name boss-$S --settings " echo "$nl"
refute "  with the updater untouched" 'DISABLE_AUTOUPDATER' echo "$nl"
refute "  boss.settings.json leaves the updater alone" 'DISABLE_AUTOUPDATER' cat "$W/boss.settings.json"
check "  arm-boss prints plain claude" 'start the boss session with: +claude --settings' bash "$W/harness/boss.sh" arm-boss "$W/BOSS.md"
out=$( cd "$W" && harness/py harness/claudepin.py --repin 2>&1 )
check "--repin pins an old run on purpose" '^claude version: pinned this run to Claude Code 9\.0\.2 \(was not pinned\)' echo "$out"
finish
