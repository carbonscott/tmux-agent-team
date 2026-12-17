#!/bin/bash
# The Claude Code version pin, on the cases a review of it broke: each section fails on the code before its fix.
#   bash tests/team/test_pin_safety.sh [section ...]     (default: every section)
# P5 a pinned run whose state/claude.json is lost, cut short or broken stays pinned: every start path
#    refuses, saying how to pin again; a run set up before pins (no record anywhere) runs plain claude
# P8 `claude` on PATH that is a script of an npm package (cli.js, its files beside it) is not linked alone
#    into the tools folder: it is recorded where it is, and setup says so
. "$(dirname "$0")/../lib.sh"
want() { case " ${SECTIONS:-all} " in *" all "*|*" $1 "*) return 0;; esac; return 1; }
SECTIONS="$*"
unset DISABLE_AUTOUPDATER
export TEAM_CLAUDE_VERSIONS_DIR=$REPO/tests/stubs/versions
agent() { rm -f "$STUB_DIR/claude.runs.jsonl"; ( cd "$W" && timeout 30 bash harness/run-agent.sh "$@" ) </dev/null 2>&1; }
started() { [ -s "$STUB_DIR/claude.runs.jsonl" ]; }
marker() { python3 -c "import json, sys; print(json.load(open(sys.argv[1])).get('claude', {}).get('version'))" "$W/paths.pin.json"; }
REPIN='harness/py harness/claudepin\.py --repin'

if want P5; then
mk_workdir lead h1; setup_wd; launch >/dev/null 2>&1
S=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['session'])" "$W/config.json")
P=$W/tools/claude-9.0.2/claude
check "P5 setup marks the run pinned in a second place: paths.pin.json" '^9\.0\.2$' marker
cp "$W/state/claude.json" "$TOP/claude.json.good"
printf '# BOSS.md\n\nteam: %s\n\n## Log\n' "$W" > "$W/BOSS.md"
for how in deleted cut broken incomplete; do
  case $how in
    deleted) rm -f "$W/state/claude.json";;
    cut) head -c 20 "$TOP/claude.json.good" > "$W/state/claude.json";;
    broken) printf '\x00\xff not json' > "$W/state/claude.json";;
    incomplete) echo '{"version": "9.0.2"}' > "$W/state/claude.json";;
  esac
  out=$(cd "$W" && harness/py harness/claudepin.py --bin 2>&1); rc=$?
  [ $rc -ne 0 ] && ok "P5 claude.json $how: claudepin --bin refuses (exit $rc)" || no "P5 claude.json $how: claudepin --bin refuses" "rc=$rc $out"
  refute "P5 claude.json $how: and prints no program to start" '^claude$' echo "$out"
  check "P5 claude.json $how: saying the run is pinned and how to pin again" "refused: this run is pinned to Claude Code 9\.0\.2 .*state/claude\.json.*$REPIN" echo "$out"
  out=$(agent h1)
  started && no "P5 claude.json $how: run-agent.sh starts no claude" "$(cat "$STUB_DIR/claude.runs.jsonl")" || ok "P5 claude.json $how: run-agent.sh starts no claude"
  check "P5 claude.json $how: run-agent.sh shows the refusal" "refused: this run is pinned.*--repin" echo "$out"
done
# with claude.json deleted: every other start path
rm -f "$W/state/claude.json"
echo "x team-h1 y" > "$STUB_DIR/pane"; : > "$STUB_DIR/calls.log"
( cd / && bash "$W/harness/boss.sh" restart h1 >/dev/null 2>&1 )
cmd=$(sed -n "s/^tmux respawn-pane -k -t =$S:=h1 -c [^ ]* //p" "$STUB_DIR/calls.log")
check "P5 boss.sh restart respawns the window with run-agent.sh" 'run-agent\.sh h1 --restart$' echo "$cmd"
rm -f "$STUB_DIR/claude.runs.jsonl"; out=$( cd "$W/ws/h1" && timeout 30 bash -c "$cmd" </dev/null 2>&1 )
started && no "P5 boss.sh restart: the new window starts no claude" "$(cat "$STUB_DIR/claude.runs.jsonl")" || ok "P5 boss.sh restart: the new window starts no claude"
check "P5 and shows the refusal"                            "refused: this run is pinned" echo "$out"
out=$(cd "$W" && harness/py harness/mk_settings.py 2>&1); rc=$?      # launch.sh runs it before any window
[ $rc -ne 0 ] && ok "P5 mk_settings.py refuses (exit $rc): launch.sh stops there" || no "P5 mk_settings.py refuses" "$out"
check "P5 saying why"                                       "refused: this run is pinned.*--repin" echo "$out"
rm -f "$STUB_DIR/session"; : > "$STUB_DIR/calls.log"
out=$(BOSS_START_WAIT_S=1 bash "$W/harness/launch-boss.sh" --no-rc 2>&1); rc=$?
[ $rc -eq 2 ] && ok "P5 launch-boss.sh refuses (exit 2)" || no "P5 launch-boss.sh refuses (exit 2)" "rc=$rc $out"
check "P5 with the refusal"                                 "refused: this run is pinned.*--repin" echo "$out"
refute "P5 and starts no boss session"                      'new-session' cat "$STUB_DIR/calls.log"
out=$(cd / && bash "$W/harness/boss.sh" arm-boss "$W/BOSS.md" 2>&1); rc=$?
[ $rc -ne 0 ] && ok "P5 boss.sh arm-boss refuses (exit $rc)" || no "P5 boss.sh arm-boss refuses" "rc=$rc $out"
refute "P5 and prints no command with plain claude"        'start the boss session with: +claude' echo "$out"
check "P5 saying why"                                       "refused: this run is pinned.*--repin" echo "$out"
out=$(cd "$W" && ./setup.sh 2>&1); rc=$?
[ $rc -ne 0 ] && ok "P5 setup.sh refuses (exit $rc)" || no "P5 setup.sh refuses" "$out"
check "P5 saying how to pin again"                          "refused: this run is pinned.*--repin" echo "$out"
check "P5 its settings still turn the updater off"         '^1$' python3 -c "import json; print(json.load(open('$W/harness/settings/h1.json'))['env'].get('DISABLE_AUTOUPDATER'))"
check "P5 boss.sh settings says the record is lost"        '^claude code: pinned 9\.0\.2 \(paths\.pin\.json\), but .*state/claude\.json is missing' sh -c "cd '$W' && harness/boss.sh settings"
# --repin, on purpose: pinned again, and everything starts again
out=$(cd "$W" && harness/py harness/claudepin.py --repin 2>&1); rc=$?
[ $rc -eq 0 ] && ok "P5 --repin pins it again" || no "P5 --repin pins it again" "$out"
check "P5 saying what it was"                               'pinned this run to Claude Code 9\.0\.2 \(was 9\.0\.2, its record lost\)' echo "$out"
( cd "$W" && ./setup.sh >/dev/null 2>&1 ) && ok "P5 then setup.sh succeeds" || no "P5 then setup.sh succeeds"
agent h1 >/dev/null
check "P5 and run-agent.sh starts the pinned binary"       "\"bin\": \"$P\", \"version\": \"9\.0\.2\", \"DISABLE_AUTOUPDATER\": \"1\"" tail -1 "$STUB_DIR/claude.runs.jsonl"
# a run pinned before the marker existed (claude.json only): kept pinned, and setup marks it
python3 -c "import json, sys; d = json.load(open(sys.argv[1])); d.pop('claude'); json.dump(d, open(sys.argv[1], 'w'))" "$W/paths.pin.json"
check "P5 a record without the mark: --bin runs it"        "^$P\$" sh -c "cd '$W' && harness/py harness/claudepin.py --bin"
( cd "$W" && ./setup.sh >/dev/null 2>&1 ) && ok "P5 setup.sh keeps it" || no "P5 setup.sh keeps it"
check "P5 and marks it in paths.pin.json"                  '^9\.0\.2$' marker
# a run set up before pins: no record anywhere, plain claude from PATH as before
mk_workdir lead h1; setup_wd
rm -f "$W/state/claude.json"; rm -rf "$W"/tools/claude-*
python3 -c "import json, sys; d = json.load(open(sys.argv[1])); d.pop('claude', None); json.dump(d, open(sys.argv[1], 'w'))" "$W/paths.pin.json"
check "P5 an old run (no record, no mark): --bin prints plain claude" '^claude$' sh -c "cd '$W' && harness/py harness/claudepin.py --bin"
out=$(cd "$W" && ./setup.sh 2>&1); rc=$?
[ $rc -eq 0 ] && ok "P5 setup.sh succeeds on it" || no "P5 setup.sh succeeds on it" "$out"
check "P5 saying it is not pinned"                          'set up before Claude Code versions were pinned' echo "$out"
refute "P5 its settings leave the updater alone"           'DISABLE_AUTOUPDATER' cat "$W/harness/settings/h1.json"
agent h1 >/dev/null
check "P5 run-agent.sh runs plain claude from PATH"        "\"bin\": \"$REPO/tests/stubs/claude\", \"version\": \"9\.0\.2\", \"DISABLE_AUTOUPDATER\": null" tail -1 "$STUB_DIR/claude.runs.jsonl"
fi

if want P8; then
mk_workdir lead h1
# an npm install: <prefix>/bin/claude -> ../lib/node_modules/@anthropic-ai/claude-code/cli.js, with its package beside it
N=$TOP/npm; PKG=$N/lib/node_modules/@anthropic-ai/claude-code
mkdir -p "$N/bin" "$PKG/vendor"; cp "$REPO/tests/stubs/claude" "$PKG/cli.js"; chmod +x "$PKG/cli.js"
echo '{"name": "@anthropic-ai/claude-code", "version": "9.0.2", "bin": {"claude": "cli.js"}}' > "$PKG/package.json"
echo 'a file cli.js needs' > "$PKG/vendor/ripgrep"
ln -s ../lib/node_modules/@anthropic-ai/claude-code/cli.js "$N/bin/claude"
( cd "$W" && PATH="$N/bin:$PATH" ./setup.sh ) > "$TOP/setup.log" 2>&1 || no "P8 setup with an npm install of claude" "$(tail -3 "$TOP/setup.log")"
rec() { python3 -c "import json, sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])" "$W/state/claude.json" "$1"; }
check "P8 the record names cli.js where it is, not a link of it alone" "^$PKG/cli\.js\$" rec path
check "P8 recorded in place"                                '^in place$' rec how
refute "P8 nothing is linked into the tools folder"         'claude' sh -c "ls '$W/tools/claude-9.0.2' 2>/dev/null"
check "P8 setup says so, and why"                           "pinned this run to Claude Code 9\.0\.2: $PKG/cli\.js, recorded in place: .*npm package" cat "$TOP/setup.log"
check "P8 --bin gives it"                                   "^$PKG/cli\.js\$" sh -c "cd '$W' && harness/py harness/claudepin.py --bin"
agent h1 >/dev/null
check "P8 and run-agent.sh runs it, the updater off"       "\"bin\": \"$PKG/cli\.js\", \"version\": \"9\.0\.2\", \"DISABLE_AUTOUPDATER\": \"1\"" tail -1 "$STUB_DIR/claude.runs.jsonl"
sed -i 's/^VERSION = "9.0.2"/VERSION = "9.0.3"/' "$PKG/cli.js"      # npm updates the install in place
out=$(cd "$W" && harness/py harness/claudepin.py --bin 2>&1); rc=$?
[ $rc -ne 0 ] && ok "P8 an update in place is refused (exit $rc)" || no "P8 an update in place is refused" "$out"
check "P8 saying what it found"                             "pinned to Claude Code 9\.0\.2, but $PKG/cli\.js says it is 9\.0\.3" echo "$out"
fi

finish
