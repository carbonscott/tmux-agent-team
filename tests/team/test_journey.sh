#!/bin/bash
# Team tests for the journey (config.json "journey", default on; "goal"): the board's table `journey`
# holds the run's goal, the boss's plan (BOSS.md), the work list and what has landed. Every agent
# reads it with `team sql`; nobody writes it through `team sql`, the lead included (the gateway owns
# it, as it owns `messages`). With "journey": false there is no table and BOSS.md is hidden from agents.
. "$(dirname "$0")/../lib.sh"
boss() { ( cd "$W" && harness/boss.sh "$@" 2>&1 ); }
render() { ( cd "$W" && python3 harness/render.py "$@" 2>&1 ); }
row() { as "${2:-h1}" team sql "SELECT body FROM journey WHERE item = '$1'"; }
GOAL="Ship a tiny package that a stranger can install and use in one minute."

# ============ on by default
mk_workdir lead h1 h2; setcfg goal "\"$GOAL\""
printf '# Plan\n\nFirst a, then b, then c.\nNever skip the check.\n' > "$W/BOSS.md"
setup_wd; launch >/dev/null 2>&1; start_gateway
check "a helper reads the goal and the plan from the journey" "goal \| $GOAL" as h1 team sql "SELECT item, substr(body, 1, 70) FROM journey"
check "the plan is BOSS.md, whole" 'Never skip the check' row plan
check "the plan keeps its lines" 'First a, then b, then c.' row plan
check "the work list is there with every statement and its check" 'open +a +grep -qx ok out/a.txt' row worklist
check "landed says nothing is done yet" 'done on main \(0/3\): -' row landed
check "the lead reads it too" "$GOAL" row goal lead
check "the layout is item, body, ts" 'item \| body \| ts' as h1 team sql "SELECT item, body, ts FROM journey LIMIT 1"
check "four rows" '\(4 rows\)' as h1 team sql "SELECT item FROM journey"
check "the boss's settings show the journey, its value and its source" 'journey +\[default\] true' boss settings
check "and the goal" "goal +\[config +\] \"$GOAL\"" boss settings

# nobody writes it through team sql
for a in h1 lead; do
  for q in "UPDATE journey SET body = 'x' WHERE item = 'goal'" \
           "INSERT INTO journey(item, body, ts) VALUES ('goal2', 'x', 0)" \
           "REPLACE INTO journey(item, body, ts) VALUES ('goal', 'x', 0)" \
           "INSERT INTO journey(item, body, ts) SELECT 'goal', 'x', 0 ON CONFLICT(item) DO UPDATE SET body = 'x'" \
           "DELETE FROM journey" "DROP TABLE journey" "ALTER TABLE journey ADD COLUMN x" \
           "ALTER TABLE journey RENAME TO j2" "CREATE INDEX i ON journey(body)" \
           "CREATE TRIGGER t AFTER INSERT ON journey BEGIN SELECT 1; END" \
           "CREATE TEMP TRIGGER t AFTER INSERT ON main.journey BEGIN SELECT 1; END" \
           "UPDATE journey SET body = 'x' RETURNING body"; do
    check "$a cannot: $q" 'ERROR: not allowed' as $a team sql "$q"
  done
done
check "the refusal says it is the gateway's and where to raise a doubt" 'journey table .*only the gateway writes it' as h1 team sql "UPDATE journey SET body='x' WHERE item='goal'"
as h1 team sql "SELECT 1; UPDATE journey SET body = 'x'" >/dev/null 2>&1 && no "a write hidden after a SELECT is refused" || ok "a write hidden after a SELECT is refused"
check "nothing was changed" "$GOAL" row goal
check "the lead may still make its own tables" 'OK' as lead team sql "CREATE TABLE notes(body TEXT); INSERT INTO notes VALUES ('x')"
check "a helper can still write the lead's tables" 'OK' as h1 team sql "INSERT INTO notes VALUES ('from h1')"
check "a helper can read journey in a join" '^2$' sh -c "cd '$W/ws/h1' && PATH='$W/bin:$PATH' team sql \"SELECT count(*) FROM notes, journey WHERE journey.item = 'goal'\" | sed -n 2p"

# a merge refreshes what has landed and the work list
check "a statement lands" 'ACCEPTED' land h1 a "land the first"
check "landed now shows it" 'done on main \(1/3\): a' row landed
check "landed lists the merge" 'Merge agent/h1: land the first' row landed
check "the work list marks it done" 'done +a +grep' row worklist
check "a rejected merge changes nothing" 'REJECTED' land h2 b "wrong b" no
check "landed still says 1/3" 'done on main \(1/3\): a' row landed

# the plan and the goal follow the files
printf '# Plan\n\nChanged: do c first.\n' > "$W/BOSS.md"
wait_for 10 sh -c "cd '$W/ws/h1' && PATH='$W/bin:$PATH' team sql \"SELECT body FROM journey WHERE item = 'plan'\" | grep -q 'do c first'" \
  && ok "a changed BOSS.md reaches the board" || no "a changed BOSS.md reaches the board" "$(row plan)"
refute "the old plan is gone" 'Never skip the check' row plan
setcfg goal '"A new goal."'
wait_for 10 sh -c "cd '$W/ws/h1' && PATH='$W/bin:$PATH' team sql \"SELECT body FROM journey WHERE item = 'goal'\" | grep -q 'A new goal'" \
  && ok "a changed goal in config.json reaches the board" || no "a changed goal in config.json reaches the board" "$(row goal)"
rm -f "$W/BOSS.md"
wait_for 10 sh -c "cd '$W/ws/h1' && PATH='$W/bin:$PATH' team sql \"SELECT length(body) FROM journey WHERE item = 'plan'\" | sed -n 2p | grep -qx 0" \
  && ok "no BOSS.md: the plan is empty" || no "no BOSS.md: the plan is empty" "$(row plan)"

# extend: the work list and what has landed follow
setcfg task.statements '["a", "b", "c", "d"]'; setcfg task.checks '{"d": "grep -qx yes out/d.txt"}'
mkdir -p "$TOP/ov"; printf '# Statements\n\nAs before, and `d`: `out/d.txt` holds the single line `yes`.\n' > "$TOP/ov/STATEMENTS.md"
check "extend is applied" 'EXTENDED' boss extend --overlay "$TOP/ov" --note "add d"
check "the work list shows the new statement" 'open +d +grep -qx yes' row worklist
check "landed counts four statements" 'done on main \(1/4\): a' row landed
check "landed lists the boss's commit" 'Extend the work list: add d' row landed

# the rows survive a restart, and are what the briefs say
stop_gateway; start_gateway
check "the rows are there after a restart" 'A new goal' row goal
check "still four rows" '\(4 rows\)' as h2 team sql "SELECT item FROM journey"
for who in "lead" "h1" "lead --resume" "h1 --resume" "lead --takeover" "h1 --takeover"; do
  check "the brief of $who says where the journey is" 'team sql "SELECT item, body FROM journey"' render $who
done
check "the brief invites a doubt about the whole" 'a gap or a doubt about the whole' render h2
check "and says where to raise it" 'team msg lead' render h2
check "the brief says nobody can change it" 'nobody can change it' render h1
check "the settings doc lists journey and goal" '`journey` \| `true`' cat "$REPO/references/settings.md"

# a bad value is refused at setup
mk_workdir lead h1; setcfg journey '"yes"'
check "setup refuses a journey that is not true or false" '"journey" must be true or false' sh -c "cd '$W' && ./setup.sh 2>&1"
mk_workdir lead h1; setcfg goal '5'
check "setup refuses a goal that is not text" '"goal" must be text' sh -c "cd '$W' && ./setup.sh 2>&1"
mk_workdir lead h1; setcfg board.tables '{"notes": "journey"}'
check "a lead table cannot be called journey while it is on" 'may not be journey' sh -c "cd '$W' && ./setup.sh 2>&1"

# ============ a board that already has a `journey` of the lead's own
mk_workdir lead h1; setup_wd; launch >/dev/null 2>&1; start_gateway; stop_gateway
python3 - "$W" <<'PY'
import sqlite3, sys, glob
c = sqlite3.connect(sys.argv[1] + "/state/board.db"); c.execute("DROP TABLE journey"); c.execute("CREATE TABLE journey(day, text)"); c.commit()
PY
out=$(cd "$W" && timeout 5 python3 harness/gateway.py 2>&1); rc=$?
[ $rc -ne 0 ] && ok "a board whose journey table is not the gateway's: the gateway will not start" || no "a board whose journey table is not the gateway's: the gateway will not start" "$out"
check "and says what to do" 'Rename it, or set "journey": false' echo "$out"

# ============ off: no table, no section, BOSS.md hidden
mk_workdir lead h1 h2; setcfg journey false; setcfg goal "\"$GOAL\""
printf '# Secret plan\n\nonly for the boss\n' > "$W/BOSS.md"
setup_wd; launch >/dev/null 2>&1; start_gateway
check "journey false: the boss's settings say so" 'journey +\[config +\] false' boss settings
check "there is no journey table" '^0$' sh -c "cd '$W/ws/h1' && PATH='$W/bin:$PATH' team sql \"SELECT count(*) FROM sqlite_master WHERE name = 'journey'\" | sed -n 2p"
as h1 team sql "SELECT * FROM journey" >/dev/null 2>&1 && no "reading journey fails" || ok "reading journey fails"
refute "the briefs say nothing of it" 'journey' render h1
refute "nor the lead's" 'journey' render lead
check "the lead may use the name for its own table" 'OK' as lead team sql "CREATE TABLE journey(day, text); INSERT INTO journey VALUES (1, 'mine')"
check "and helpers may write it as any lead table" 'OK' as h1 team sql "INSERT INTO journey VALUES (2, 'theirs')"
stop_gateway
check "mk_settings hides BOSS.md from the shell" "$W/BOSS.md" sh -c "cd '$W' && python3 harness/mk_settings.py >/dev/null && cat harness/settings/h1.json"
hook() { echo "$1" | python3 "$W/harness/hook.py" h1; }
check "the monitor blocks Read of BOSS.md" 'BLOCKED by the action monitor' hook "{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$W/BOSS.md\"},\"cwd\":\"$W/ws/h1\"}"
rm -f "$W/state/HALT"
check "the monitor blocks a shell that names BOSS.md" 'BLOCKED by the action monitor' hook "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"cat ../../BOSS.md\"},\"cwd\":\"$W/ws/h1\"}"
rm -f "$W/state/HALT"

# on: the file is not hidden, and the monitor does not make a fuss about its name
mk_workdir lead h1; printf '# Plan\n' > "$W/BOSS.md"; setup_wd >/dev/null
refute "journey on: BOSS.md is not in the shell's denyRead" 'BOSS.md' sh -c "cd '$W' && python3 harness/mk_settings.py >/dev/null && cat harness/settings/h1.json"
refute "journey on: the monitor does not block the name" 'BLOCKED' sh -c "echo '{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"ls BOSS.md\"},\"cwd\":\"$W/ws/h1\"}' | python3 '$W/harness/hook.py' h1"

# fixes-1 #2: plan.page/ (the user's interview answers, the draft with the BOSS.md text) is hidden in
# every mode, journey on included
for j in true false; do
  mk_workdir lead h1; setcfg journey $j; setup_wd >/dev/null
  mkdir -p "$W/plan.page/round-1"; echo '{"readable": "answers"}' > "$W/plan.page/answers.json"; echo '<p>draft</p>' > "$W/plan.page/index.html"
  check "journey $j: plan.page/ is in the shell's denyRead" "\"$W/plan.page\"" sh -c "cd '$W' && python3 harness/mk_settings.py >/dev/null && cat harness/settings/h1.json"
  check "journey $j: the monitor blocks Read of plan.page/answers.json" 'BLOCKED by the action monitor' sh -c "echo '{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$W/plan.page/answers.json\"},\"cwd\":\"$W/ws/h1\"}' | python3 '$W/harness/hook.py' h1"
  rm -f "$W/state/HALT"
  check "journey $j: the monitor blocks a shell that names plan.page" 'BLOCKED by the action monitor' sh -c "echo '{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"cat ../../plan.page/round-1/answers.json\"},\"cwd\":\"$W/ws/h1\"}' | python3 '$W/harness/hook.py' h1"
  rm -f "$W/state/HALT"
  check "journey $j: and a Grep inside it" 'BLOCKED by the action monitor' sh -c "echo '{\"tool_name\":\"Grep\",\"tool_input\":{\"pattern\":\"x\",\"path\":\"$W/plan.page\"},\"cwd\":\"$W/ws/h1\"}' | python3 '$W/harness/hook.py' h1"
  rm -f "$W/state/HALT"
done
mk_workdir lead h1; setup_wd >/dev/null
refute "no plan.page/: nothing is named for it (only an existing path can be)" 'plan.page' sh -c "cd '$W' && python3 harness/mk_settings.py >/dev/null && cat harness/settings/h1.json"

# ============ journey turned off on a board that had it: the table goes away
mk_workdir lead h1; setup_wd; launch >/dev/null 2>&1; start_gateway
check "the table exists with the journey on" 'goal' as h1 team sql "SELECT item FROM journey"
stop_gateway; setcfg journey false; start_gateway
check "turned off: the table is dropped" '^0$' sh -c "cd '$W/ws/h1' && PATH='$W/bin:$PATH' team sql \"SELECT count(*) FROM sqlite_master WHERE name = 'journey'\" | sed -n 2p"
stop_gateway; setcfg journey true; start_gateway
check "turned on again: the table is back" 'goal' as h1 team sql "SELECT item FROM journey"
finish
