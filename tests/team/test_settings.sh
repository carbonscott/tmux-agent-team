#!/bin/bash
# Team tests for the settings (harness/conf.py): the run's locations and their pin, the timings,
# the board's table names and the briefs. A config.json that names none of them must run as before.
. "$(dirname "$0")/../lib.sh"
conf() { ( cd "$W" && python3 harness/conf.py "$@" 2>&1 ); }
at() { local d=$1; shift; ( cd "$d" && PATH="$W/bin:$PATH" "$@" ); }
land_in() { at "$1" sh -c 'git fetch -q origin main && git merge -q --no-edit origin/main >/dev/null 2>&1
  mkdir -p out && echo ok > "out/$1.txt" && git add -A out && git commit -q -m "$1" && team mr "land $1"' sh "$2"; }
hook() { echo "$2" | python3 "$W/harness/hook.py" "$1"; }

# --- defaults: nothing is named, everything is where it always was
mk_workdir lead h1 h2; setup_wd
check "the default state folder is state/"            "state +$W/state +\[default"          conf --show
check "the default board is state/board.db"           "board +$W/state/board.db +\[default" conf --show
check "setup.sh pins the locations"                   '"from": "default"'                   cat "$W/paths.pin.json"
check "the template's settings pass the check"        '^$'                                  conf --check
check "boss.sh settings lists the timings"            'remind_s +300 +\[default\]'          sh -c "cd '$W' && harness/boss.sh settings"

# --- a setting that is unknown or badly formed is refused, by name
setcfg timing '{"bogus": 3}'
check "an unknown timing is refused"                  'no setting .bogus'                   conf --check
setcfg timing '{"remind_s": 0}'
check "a timing of 0 is refused"                      'remind_s must be a number above 0'   conf --check
setcfg timing '{}'; setcfg paths '{"nope": "x"}'
check "an unknown location is refused"                'no setting .nope'                    conf --check
setcfg paths '{}'; setcfg board '{"tables": {"announce": "messages"}}'
check "a table may not take the gateway's name"       "gateway's own"                       conf --check
setcfg board '{"tables": {"announce": "x", "notes": "x"}}'
check "two tables may not share a name"               'the same name'                       conf --check
setcfg board '{}'; setcfg briefs '{"lead": "docs/none.md"}'
check "a brief that is not a file is refused"         'is not a file'                       conf --check
check "setup.sh refuses bad settings"                 'fix the settings'                    sh -c "cd '$W' && ./setup.sh"
setcfg briefs '{}'

# --- every location moved, by config.json
mk_workdir lead h1 h2
setcfg paths '{"state": "run/st", "records": "run/rec", "central": "run/repo.git", "workspaces": "run/w", "tools": "run/t", "board": "keep/team.db"}'
setup_wd && ok "setup.sh completes with every location moved" || no "setup.sh completes with every location moved"
check "the folders are where they were put"           '^5$'      sh -c "ls -d '$W/run/st' '$W/run/rec' '$W/run/repo.git' '$W/run/w/h1' '$W/run/t/bin' | wc -l"
refute "nothing is made at the default places"        .          sh -c "ls -d '$W/state' '$W/records' '$W/central.git' '$W/ws' 2>/dev/null"
check "tools/ is a link to the tools folder"          'run/t$'   readlink "$W/tools"
out=$(cd "$W" && harness/test_gateway.sh 2>&1)
check "the pre-launch test passes there"              ', 0 failed' echo "$out"
launch >/dev/null 2>&1; start_gateway
check "an agent's door works"                         'done on main \(0/3\)'        at "$W/run/w/h1" team status
check "a merge lands"                                 'ACCEPTED: merged into main'  land_in "$W/run/w/h1" a
check "the board is where it was put"                 'team.db$'                    ls "$W/keep/team.db"
check "the records are where they were put"           '"op": "mr"'                  cat "$W/run/rec/gateway.jsonl"
check "the sandbox hides the moved state folder"      "\"$W/run/st\""               cat "$W/harness/settings/h1.json"
check "the sandbox hides the moved board"             "\"$W/keep/team.db\""         cat "$W/harness/settings/h1.json"
check "and the folder made for it"                    "\"$W/keep\""                 cat "$W/harness/settings/h1.json"
check "the sandbox hides a neighbour's moved workspace" "\"$W/run/w/h2\""           cat "$W/harness/settings/h1.json"
check "the monitor guards the moved state folder"     'BLOCKED by the action monitor' hook h1 "{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$W/run/st/deadline\"},\"cwd\":\"$W/run/w/h1\"}"
check "the pause is written in the moved state folder" 'reading'                    cat "$W/run/st/HALT"
check "boss.sh resume clears it there"                'pause cleared'               sh -c "cd '$W' && harness/boss.sh resume"
check "the monitor guards the moved board by name"    'reaching the board directly' hook h1 "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"sqlite3 ../../../keep/team.db .tables\"},\"cwd\":\"$W/run/w/h1\"}"
rm -f "$W/run/st/HALT"
check "the monitor guards a command that names the moved records" 'touching harness, records, state or task' hook h1 "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"ls ../../run/rec\"},\"cwd\":\"$W/run/w/h1\"}"
rm -f "$W/run/st/HALT"
check "the monitor guards a neighbour's moved workspace" "another agent's workspace" hook h1 "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"ls ../h2\"},\"cwd\":\"$W/run/w/h1\"}"
rm -f "$W/run/st/HALT"
check "an agent may read its own moved workspace"     '^$'                          hook h1 "{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$W/run/w/h1/STATEMENTS.md\"},\"cwd\":\"$W/run/w/h1\"}"
check "boss.sh status reads the moved state"          'done on main: a'             sh -c "cd '$W' && harness/boss.sh status"
check "wait-run.sh reads the moved state"             '^STILL RUNNING'              sh -c "cd '$W' && harness/wait-run.sh 1 | head -1"
check "report.py writes the page"                     '^report: '                   sh -c "cd '$W' && python3 harness/report.py"
out=$(cd "$W" && ./teardown.sh --purge 2>&1); stop_gateway
check "purge keeps a board whose location was given"  "kept: the board $W/keep/team.db" echo "$out"
check "and a tools folder whose location was given"   "kept: the tools folder"      echo "$out"
check "the board is still there"                      'team.db$'                    ls "$W/keep/team.db"
refute "the run's other files are gone"               .                             sh -c "ls -d '$W/run/st' '$W/run/rec' '$W/run/repo.git' '$W/run/w' '$W/paths.pin.json' '$W/tools' 2>/dev/null"

# --- a variable overrides config.json at setup; the pin is the truth afterwards
mk_workdir lead h1 h2
( cd "$W" && TEAM_BOARD_DB="$TOP/shared/board.db" TEAM_RECORDS_DIR=recs ./setup.sh ) > "$TOP/setup.log" 2>&1 \
  && ok "setup.sh takes locations from variables" || no "setup.sh takes locations from variables" "$(cat "$TOP/setup.log")"
check "the variable decided the board"                "board +$TOP/shared/board.db +\[env"  conf --show
check "a relative variable is taken from the work directory" "records +$W/recs +\[env"      conf --show
check "the run finds its board without the variable"  '^$'                                  conf --check
check "the same variable is accepted"                 '^$'    sh -c "cd '$W' && TEAM_BOARD_DB='$TOP/shared/board.db' python3 harness/conf.py --check"
check "a variable that names another place is refused" 'this run was set up with its board at' sh -c "cd '$W' && TEAM_BOARD_DB='$TOP/other.db' python3 harness/conf.py --check"
check "launch.sh refuses then"                        'Nothing was started'                 sh -c "cd '$W' && TEAM_BOARD_DB='$TOP/other.db' ./launch.sh"
refute "and starts no session"                        'new-session'                         cat "$STUB_DIR/calls.log"
check "setup.sh run again refuses it too"             'fix the settings'                    sh -c "cd '$W' && TEAM_BOARD_DB='$TOP/other.db' ./setup.sh"
setcfg paths '{"central": "moved.git"}'
check "a location changed in config.json after setup is refused" 'paths.central is now'     conf --check
setcfg paths '{}'
launch >/dev/null 2>&1; start_gateway
check "the gateway serves the pinned board"           'board.db$'                           ls "$TOP/shared/board.db"
check "one gateway per board: a second is refused"    'already serving'                     sh -c "cd '$W' && timeout 5 python3 harness/gateway.py"
stop_gateway

# --- timings
mk_workdir lead h1 h2
setcfg timing '{"stop_guard_count": 2, "team_wait_max_s": 2, "team_wait_default_s": 1, "lead_idle_wait_s": 7, "helper_idle_wait_s": 9, "remind_s": 120, "hook_timeout_s": 9, "rejoin_grace_min": 4}'
setcfg sql_timeout_s 3
setup_wd; launch >/dev/null 2>&1; start_gateway
check "an agent may not stop the first time"          '"decision": "block"' sh -c "echo '{}' | python3 '$W/harness/keepgoing.py' h1"
check "the stop guard lets it go at the set count"    '^$'                  sh -c "echo '{}' | python3 '$W/harness/keepgoing.py' h1"
check "the keep-going message names the set wait"     'team wait 7'         sh -c "echo '{}' | python3 '$W/harness/keepgoing.py' lead"
t0=$(date +%s); as h1 env TEAM_WAIT_MAX_S=2 team wait 100 >/dev/null 2>&1; t1=$(date +%s)
[ $((t1 - t0)) -le 6 ] && ok "team wait is capped at the set maximum" || no "team wait is capped at the set maximum" "$((t1 - t0)) s"
t0=$(date +%s); as h1 team wait 100 >/dev/null 2>&1; t1=$(date +%s)
[ $((t1 - t0)) -le 6 ] && ok "the gateway caps a wait even when the client asks for more" || no "the gateway caps a wait even when the client asks for more" "$((t1 - t0)) s"
check "the lead's brief names the set wait"           'team wait 7'         sh -c "cd '$W' && python3 harness/render.py lead"
check "a helper's brief names the set wait"           'team wait 9'         sh -c "cd '$W' && python3 harness/render.py h1"
check "the brief names the reminder interval"         'reminder every 2 minutes' sh -c "cd '$W' && python3 harness/render.py lead"
check "the brief names the board's time limit"        'cancelled after 3 seconds' sh -c "cd '$W' && python3 harness/render.py h1"
check "the rejoin brief names the set grace"          'within 4 minutes'    sh -c "cd '$W' && python3 harness/render.py lead --resume"
check "the hooks get the set time limit"              '"timeout": 9'        cat "$W/harness/settings/h1.json"
check "the session's environment carries the longest wait" '"TEAM_WAIT_MAX_S": "2"' cat "$W/harness/settings/h1.json"
check "wait-run.sh uses its own default when given none" '^STILL RUNNING' sh -c "cd '$W' && python3 - <<'PY'
import json; c = json.load(open('config.json')); c['timing']['wait_run_max_s'] = 1; json.dump(c, open('config.json', 'w'))
PY
harness/wait-run.sh | head -1"
stop_gateway

# --- table names and briefs
mk_workdir lead h1 h2
setcfg board '{"tables": {"announce": "orders", "subtasks": "todo", "notes": "log"}}'
setup_wd; launch >/dev/null 2>&1; start_gateway
check "the lead's brief names the set tables"         '`orders`: your orders'       sh -c "cd '$W' && python3 harness/render.py lead"
refute "and not the default name"                     '`announce`'                  sh -c "cd '$W' && python3 harness/render.py lead"
check "a helper's brief reads the set table"          'SELECT \* FROM orders'       sh -c "cd '$W' && python3 harness/render.py h1"
check "the claim in the orders uses the set table"    'UPDATE todo SET owner'       sh -c "cd '$W' && python3 harness/render.py lead"
check "the takeover brief names them too"             'UPDATE todo SET owner'       sh -c "cd '$W' && python3 harness/render.py lead --takeover"
check "the keep-going message names the set table"    'update orders'               sh -c "echo '{}' | python3 '$W/harness/keepgoing.py' lead"
as lead team sql "CREATE TABLE todo(id INTEGER PRIMARY KEY, what TEXT, owner TEXT); INSERT INTO todo(what) VALUES ('first task')" >/dev/null
check "the board view shows the set table"            '^-- todo'                    sh -c "cd '$W' && python3 harness/board.py"
check "with its rows"                                 'first task'                  sh -c "cd '$W' && python3 harness/board.py"
printf 'Custom brief for `{ID}`, one of {N}.\n\n## Goal\n\nAll {NSTATE} statements. Orders: `{T_ANNOUNCE}`.\n' > "$W/docs/mine.md"
setcfg briefs '{"helper": "docs/mine.md"}'
check "a brief named in config.json is used"          'Custom brief for `h1`, one of 3' sh -c "cd '$W' && python3 harness/render.py h1"
check "its placeholders are filled"                   'Orders: `orders`'            sh -c "cd '$W' && python3 harness/render.py h1"
check "the lead keeps the default brief"              'You are `lead`, the lead'    sh -c "cd '$W' && python3 harness/render.py lead"
stop_gateway
finish
