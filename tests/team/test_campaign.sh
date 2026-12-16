#!/bin/bash
# Team tests for a run that goes on past its first work list: boss.sh extend (a running team is
# given new work), launch.sh --relaunch (a new team on the same repository and board), a board
# that an earlier team used, the final check (task.final_check), and a run seeded from a repository.
. "$(dirname "$0")/../lib.sh"
num() { python3 -c "import sys;print(float(open(sys.argv[1]).read().strip()))" "$1"; }
ago() { python3 -c "import time,sys; open(sys.argv[1],'w').write(str(time.time() - float(sys.argv[2])))" "$W/state/$1" "$2"; }
near() { python3 -c "import sys; d = float(sys.argv[1]) - float(sys.argv[2]); print('ok' if abs(d - float(sys.argv[3])) <= 30 else d)" "$@"; }
boss() { ( cd "$W" && harness/boss.sh "$@" 2>&1 ); }
verify() { ( cd "$W" && python3 harness/verify.py 2>&1 ); }
render() { ( cd "$W" && python3 harness/render.py "$@" 2>&1 ); }
stop_team() { ( cd "$W" && ./teardown.sh ) >/dev/null 2>&1; stop_gateway; }

# ============ a running team is given new work
mk_workdir lead h1 h2; setup_wd; launch >/dev/null 2>&1; start_gateway
land h1 a >/dev/null; land h1 b >/dev/null
check "the first list completes"                      'RUN COMPLETE'                land h2 c
ago DONE 120; D0=$(num "$W/state/deadline")
setcfg task.statements '["a", "b", "c", "d"]'; setcfg task.checks '{"d": "grep -qx yes out/d.txt"}'
mkdir -p "$TOP/ov"; printf '# Statements\n\nAs before, and `d`: `out/d.txt` holds the single line `yes`.\n' > "$TOP/ov/STATEMENTS.md"
: > "$STUB_DIR/calls.log"
out=$(boss extend --overlay "$TOP/ov" --note "add d")
check "the running gateway applies the new list"      'EXTENDED: the work list has 4 statements \(added: d; removed: -\)' echo "$out"
check "the boss's files land on main as one commit"   "the boss's commit: 1 file"   echo "$out"
check "what is done is worked out again"              'done on main \(3/4\): a b c' echo "$out"
check "every line names the team"                     "^\[tat-"                     echo "$out"
refute "the run is no longer complete"                .                             sh -c "ls '$W/state/DONE' 2>/dev/null"
check "the time the team sat complete is given back"  '^ok$'                        near "$(num "$W/state/deadline")" "$D0" 120
check "and the page will count it"                    '"kind": "idle"'              tail -1 "$W/records/resumes.jsonl"
check "the agents are told, each in its window"       'send-keys -t =tat-.*:=h2 -l \[boss\] The boss changed the work list' cat "$STUB_DIR/calls.log"
check "the reminders, which stop at completion, are started again" 'send-keys -t =tat-.*:=reminders -l bash .*harness/remind.sh' cat "$STUB_DIR/calls.log"
check "an agent sees the new statement open"          'still open: d'               as h1 team status
check "team checks gives its check"                   'open +d +grep -qx yes out/d.txt' as h1 team checks
check "and the others' checks"                        'done +a +grep -qx ok out/a.txt' as h1 team checks
check "an agent may not stop any more"                '"decision": "block"'         sh -c "echo '{}' | python3 '$W/harness/keepgoing.py' h1"
check "the boss's file is on main"                    'holds the single line `yes`' as h1 sh -c 'git fetch -q origin main && git show origin/main:STATEMENTS.md'
check "a wrong answer to the new statement is rejected" 'REJECTED by the check'     land h1 d "wrong d" ok
check "a right one completes the run again"           'RUN COMPLETE'                land h1 d "right d" yes
check "verify.py passes on the extended run"          '4 of 4 statements pass'      verify
check "the boss's own change does not count as a frozen file changed" 'PASS  frozen files' verify
check "the change is recorded"                        '"added": \["d"\]'            cat "$W/records/extends.jsonl"
check "offline_monitor.py lists it"                   'work list changed by the boss \(boss.sh extend\): 1' sh -c "cd '$W' && python3 harness/offline_monitor.py"
check "and the idle time, apart from the resumes"     'resumes after an interruption: 0' sh -c "cd '$W' && python3 harness/offline_monitor.py"

# --- a list that cannot be served is refused, and the run keeps the one it had
setcfg task.statements '[]'
out=$(boss extend); rc=$?
[ $rc -ne 0 ] && grep -q 'REFUSED' <<<"$out" && ok "an empty list is refused" || no "an empty list is refused" "$out"
check "the refusal says nothing changed"              'still has the work list it had' echo "$out"
check "the run still serves the old list"             'done on main \(4/4\)'        as h1 team status
setcfg task.statements '["a", "b", "c", "d", "e"]'; setcfg task.checks '{"d": "grep -qx yes out/d.txt"}'
out=$(boss extend --overlay "$TOP/none")
check "an overlay that is not a folder is refused"    'is not a folder'             echo "$out"
check "extend.py --pending notices the unapplied change" 'changed and not applied'  sh -c "cd '$W' && python3 harness/extend.py --pending"

# ============ the team is stopped; a new one starts on the same repository and board
as lead team sql "CREATE TABLE announce(id INTEGER PRIMARY KEY, body TEXT); INSERT INTO announce(body) VALUES ('orders of the first team')" >/dev/null
stop_team
out=$(launch --relaunch 2>&1); rc=$?
[ $rc -ne 0 ] && grep -q 'changed and not applied' <<<"$out" && ok "--relaunch refuses a work list that was changed and not applied" || no "--relaunch refuses a work list that was changed and not applied" "$out"
setcfg task.statements '["a", "b", "c", "d"]'
out=$(launch --relaunch 2>&1); rc=$?
[ $rc -ne 0 ] && grep -q 'every statement is on main' <<<"$out" && ok "--relaunch refuses a complete run" || no "--relaunch refuses a complete run" "$out"
out=$(launch 2>&1); rc=$?
[ $rc -ne 0 ] && grep -q 'complete' <<<"$out" && ok "a plain launch still refuses it" || no "a plain launch still refuses it" "$out"
setcfg task.statements '["a", "b", "c", "d", "e"]'; setcfg agents '["lead", "h1", "h3"]'
ago heartbeat 300; D1=$(num "$W/state/deadline")
out=$(boss extend --note "add e")
check "extend applies with no gateway running"        'EXTENDED: the work list has 5 statements \(added: e; removed: -\)' echo "$out"
check "and says how to start a team on it"            'launch.sh --relaunch'        echo "$out"
refute "the run is open again"                        .                             sh -c "ls '$W/state/DONE' 2>/dev/null"
touch "$W/state/removed/h1"; : > "$STUB_DIR/calls.log"
out=$(launch --relaunch 2>&1)
check "--relaunch starts a new team"                  'relaunching with a new team \(lead h1 h3\)' echo "$out"
check "a workspace is made for the agent that is new" 'HEAD'                        ls "$W/ws/h3/.git"
check "its settings are written"                      'hook.py h3'                  cat "$W/harness/settings/h3.json"
check "the new agents start from the takeover brief"  'run-agent.sh h3 --takeover'  cat "$STUB_DIR/calls.log"
refute "an agent no longer in config.json gets no window" 'new-window .*-n h2 '     cat "$STUB_DIR/calls.log"
check "an earlier removal no longer holds"            'new-window .*-n h1 '         cat "$STUB_DIR/calls.log"
check "the relaunch says so"                          'no longer hold: h1'          echo "$out"
check "the time down is given back, once"             '^ok$'                        near "$(num "$W/state/deadline")" "$D1" 300
check "the relaunch is recorded as one"               '"kind": "relaunch"'          tail -1 "$W/records/resumes.jsonl"
check "the lead is told to adopt the board"           'Adopt the board; do not set it up again' render lead --takeover
check "and to mark its orders"                        'NEW TEAM'                    render lead --takeover
check "a helper waits for the new team's orders"      'Only those orders, and any after them, are yours' render h3 --takeover
check "a takeover brief keeps the limits"             'Action monitor'              render h3 --takeover
refute "a first brief is unchanged"                   -i 'earlier team'             render h3
start_gateway
check "the new agent's door works"                    'done on main \(4/5\)'        as h3 team status
check "the new team reads the first team's rows"      'orders of the first team'    as lead team sql "SELECT body FROM announce"
check "the new team finishes the run"                 'RUN COMPLETE'                land h3 e
check "offline_monitor.py lists the new team"         'new teams started on this run \(launch.sh --relaunch\): 1' sh -c "cd '$W' && python3 harness/offline_monitor.py"
check "report.py shows the relaunch"                  'a new team was started'      sh -c "cd '$W' && python3 harness/report.py -o '$TOP/r.html' >/dev/null && cat '$TOP/r.html'"
echo '{"ts": '"$(date +%s)"', "agent": "h7", "tool": "Bash", "input": {"command": "true"}, "decision": "allow"}' >> "$W/records/actions.jsonl"
check "report.py keeps an agent the relaunch left out" 'class="who">h7<'             sh -c "cd '$W' && python3 harness/report.py -o '$TOP/r.html' >/dev/null && cat '$TOP/r.html'"

# --- what --relaunch refuses or clears
check "--relaunch refuses while the session is up"    'already exists'              launch --relaunch
stop_team
setcfg task.statements '["a", "b", "c", "d", "e", "f"]'; boss extend >/dev/null
python3 -c "import json,time; json.dump(dict(ts=time.time()-50, agent='h1', reason='test'), open('$W/state/HALT','w'))"
out=$(launch --relaunch 2>&1); rc=$?
[ $rc -ne 0 ] && grep -q 'paused when it stopped' <<<"$out" && ok "--relaunch refuses a run that was paused when it stopped" || no "--relaunch refuses a run that was paused when it stopped" "$out"
boss resume >/dev/null
python3 -c "import json,time; json.dump(dict(ts=time.time(), stall_min=1, idle_s=60), open('$W/state/STALLED','w'))"
out=$(launch --relaunch 2>&1)
check "--relaunch reopens a stalled run"              'relaunching with a new team' echo "$out"
refute "the stall is cleared"                         .                             sh -c "ls '$W/state/STALLED' 2>/dev/null"
check "and kept in the records"                       'stalled'                     sh -c "ls '$W/records' | grep stalled"
check "the stall clock starts again"                  '^ok$'                        near "$(num "$W/state/stall_from")" "$(date +%s)" 0
stop_team
python3 -c "import time; open('$W/state/deadline','w').write(str(time.time()-900)); open('$W/state/heartbeat','w').write(str(time.time()-60))"
out=$(launch --relaunch 2>&1); rc=$?
[ $rc -ne 0 ] && grep -q 'time budget is used up' <<<"$out" && ok "--relaunch refuses a run whose time is used up" || no "--relaunch refuses a run whose time is used up" "$out"
mk_workdir lead h1; setup_wd
out=$(launch --relaunch 2>&1); rc=$?
[ $rc -ne 0 ] && grep -q 'never started' <<<"$out" && ok "--relaunch refuses a run that never started" || no "--relaunch refuses a run that never started" "$out"

# ============ a second work directory on a board an earlier team used
mk_workdir lead h1; B=$TOP/boards/shared.db
( cd "$W" && TEAM_BOARD_DB="$B" ./setup.sh ) >/dev/null 2>&1; launch >/dev/null 2>&1; start_gateway
refute "a first team on a new board gets the first brief" 'takeover'                cat "$STUB_DIR/calls.log"
as lead team sql "CREATE TABLE announce(id INTEGER PRIMARY KEY, body TEXT); INSERT INTO announce(body) VALUES ('history of team one')" >/dev/null
G1=$GWPID; GWPID=; KEEP=$B
mk_workdir lead h1
( cd "$W" && TEAM_BOARD_DB="$KEEP" ./setup.sh ) >/dev/null 2>&1
check "a second gateway on a board that is being served is refused" 'already serving the board' sh -c "cd '$W' && timeout 5 python3 harness/gateway.py"
kill "$G1" 2>/dev/null; wait "$G1" 2>/dev/null
out=$(cd "$W" && harness/test_gateway.sh 2>&1)
check "the pre-launch test passes on a used board"    ', 0 failed'                  echo "$out"
check "and leaves the earlier team's rows alone"      'history of team one'         python3 -c "
import sqlite3; print(sqlite3.connect('file:$KEEP?mode=ro', uri=True).execute('SELECT body FROM announce').fetchall())"
refute "and none of its own"                          't_probe'                     python3 -c "
import sqlite3; print(sqlite3.connect('file:$KEEP?mode=ro', uri=True).execute('SELECT name FROM sqlite_master').fetchall())"
launch >/dev/null 2>&1
check "a team on a used board starts from the takeover brief" 'run-agent.sh lead --takeover' cat "$STUB_DIR/calls.log"
start_gateway
check "it reads what the earlier team wrote"          'history of team one'         as lead team sql "SELECT body FROM announce"
out=$(cd "$W" && ./teardown.sh --purge 2>&1); stop_gateway
check "purge keeps the board for the next team"       "kept: the board $KEEP"       echo "$out"
check "the rows outlive the run"                      'history of team one'         python3 -c "
import sqlite3; print(sqlite3.connect('file:$KEEP?mode=ro', uri=True).execute('SELECT body FROM announce').fetchall())"

# ============ the final check: fixed at setup, for the agents and the boss alike
mk_workdir lead h1 h2
mkdir -p "$W/task/seed/exam"
printf 'grep -qx ok out/a.txt && grep -qx ok out/c.txt && echo final-ok\n' > "$W/task/seed/exam/final.sh"
setcfg task.final_check '"sh exam/final.sh"'; setcfg task.final_paths '["exam/.*"]'
setcfg task.allowed_paths '["out/[a-z0-9_]+\\.txt", "exam/.*"]'
setup_wd
check "setup.sh pins the final check"                 'final check id: [0-9a-f]{16}' cat "$TOP/setup.log"
check "with the files it relies on"                   '"files": \["exam/final.sh"\]' sh -c "tr -d '\n ' < '$W/paths.pin.json' | sed 's/,/, /g; s/:/: /g'"
launch >/dev/null 2>&1; start_gateway
land h1 a >/dev/null
check "verify.py fails while the final check fails"   'FAIL  final check'           verify
out=$(as h1 sh -c 'git fetch -q origin main && git merge -q --no-edit origin/main >/dev/null 2>&1
  echo "echo final-ok" > exam/final.sh && git add -A && git commit -q -m cheat && team mr cheat' 2>&1)
check "an agent may not change a file the final check relies on" 'REJECTED: these paths may not be changed' echo "$out"
as h1 git reset -q --hard origin/main
land h2 b >/dev/null; land h2 c >/dev/null
out=$(verify)
check "verify.py passes once the final check does"    'PASS  final check +final-ok' echo "$out"
check "it prints the command"                         'final check: sh exam/final.sh' echo "$out"
check "and says it is the pinned one"                 'as pinned at setup; 1 file'  echo "$out"
mkdir -p "$TOP/ov2/exam"; echo "echo final-ok" > "$TOP/ov2/exam/final.sh"
out=$(boss extend --overlay "$TOP/ov2")
check "the boss may not change such a file either"    'REFUSED: the overlay changes files the final check relies on' echo "$out"
check "main is left as it was"                        'grep -qx ok out/a.txt'       as h1 sh -c 'git fetch -q origin main && git show origin/main:exam/final.sh'
setcfg task.final_check '"true"'
check "a final check changed in config.json fails verify.py" 'FAIL  final check +task.final_check or task.final_paths is not what this run was set up with' verify
check "extend refuses it"                             'REFUSED'                     boss extend
stop_team
check "launch.sh refuses it"                          'Nothing was started'         launch --resume
setcfg task.final_check '"sh exam/final.sh"'
check "restored, the check passes again"              '^$'                          sh -c "cd '$W' && python3 harness/exam.py --check"
check "a run without one says so"                     'final check: sh exam/final.sh' sh -c "cd '$W' && python3 harness/exam.py --show"

# ============ a run seeded from a repository: the result can be fetched back as a branch
mk_workdir lead h1; SRC=$TOP/src
git init -q -b main "$SRC"; ( cd "$SRC" && echo hello > README.md && git add -A && git -c user.name=u -c user.email=u@x commit -q -m first )
setcfg task.seed_repo "\"$SRC\""
setup_wd && ok "setup.sh seeds from a repository" || no "setup.sh seeds from a repository"
HEAD0=$(git -C "$SRC" rev-parse HEAD)
check "the source commit is recorded"                 "^$HEAD0\$"                   cat "$W/state/source_sha"
check "main descends from it"                         '^yes$'                       sh -c "git -C '$W/central.git' merge-base --is-ancestor $HEAD0 main && echo yes"
check "the repository's files are on main"            'hello'                       git -C "$W/central.git" show main:README.md
check "the task's own files are laid over it"         'Statements'                  git -C "$W/central.git" show main:STATEMENTS.md
launch >/dev/null 2>&1; start_gateway
check "a merge lands on the seeded repository"        'ACCEPTED: merged into main'  land h1 a
check "the result is fetched back as a branch"        'team/result'                 sh -c "git -C '$SRC' fetch -q '$W/central.git' main:refs/heads/team/result && git -C '$SRC' branch --list team/result"
check "the branch continues the source's history"     '^yes$'                       sh -c "git -C '$SRC' merge-base --is-ancestor HEAD team/result && echo yes"
check "and holds the team's work"                     '^ok$'                        git -C "$SRC" show team/result:out/a.txt
check "the checked-out branch is untouched"           "^$HEAD0\$"                   git -C "$SRC" rev-parse HEAD
mk_workdir lead h1; rm -f "$W/task/seed/STATEMENTS.md"; setcfg task.seed_repo "\"$TOP/../nothing-here\""
check "a repository that cannot be fetched is refused" 'cannot fetch'               sh -c "cd '$W' && ./setup.sh"
refute "and leaves no half-made repository"           .                             sh -c "ls -d '$W/central.git' 2>/dev/null"
stop_gateway
finish
