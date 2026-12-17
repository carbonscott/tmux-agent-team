#!/bin/bash
# Team tests for the board's archive (archive_board.py, gateway.py archiver, team archive-rule): what
# tests/accept/board_archive.sh does not cover. Rules refused for every reason the gateway checks; a pass
# moves exactly what a rule matches and loses nothing; messages (read pointers, 'all', the newest kept,
# ids not reused); the interval's fixed cadence across a restart, a pause and the end of the run; the
# size trigger and its back-off; who may read and write the archive; the archive hidden and guarded like
# the board; --once on copies; a crash between the two commits; a run set up before the archive existed.
. "$(dirname "$0")/../lib.sh"
jl() { python3 - "$W/records/archive.jsonl" "$@" <<'PY'
import json, sys
try:
    ps = [json.loads(x) for x in open(sys.argv[1]) if x.strip()]
except OSError:
    ps = []
print(eval(sys.argv[2], {"ps": ps, "json": json}))
PY
}
sqlb() { python3 -c "import sqlite3, sys; c = sqlite3.connect('file:' + sys.argv[1] + '?mode=ro', uri=True)
for r in c.execute(sys.argv[2]): print(' | '.join(map(str, r)))" "$W/state/board.db" "$1"; }
sqla() { python3 -c "import sqlite3, sys; c = sqlite3.connect('file:' + sys.argv[1] + '?mode=ro', uri=True)
for r in c.execute(sys.argv[2]): print(' | '.join(map(str, r)))" "$W/state/board.archive.db" "$1"; }
once() { ( cd "$W" && harness/py harness/archive.py --once </dev/null ); }
hook() { echo "$2" | python3 "$W/harness/hook.py" "$1" 2>&1; rm -f "$W/state/HALT"; }

# ============ settings, locations, an old config.json
mk_workdir lead h1 h2
setup_wd
show=$(cd "$W" && harness/py harness/conf.py --show)
for kv in "state $W/state" "board $W/state/board.db" "archive $W/state/board.archive.db"; do
  k=${kv%% *}; want=${kv#* }
  got=$(python3 -c "import re, sys; m = re.search(r'^\s*%s\s+(\S+)' % sys.argv[1], sys.argv[2], re.M); print(m.group(1) if m else '')" "$k" "$show")
  [ "$got" = "$want" ] && ok "conf.py --show: the first line matching ^\\s*$k\\s+(\\S+) names $want" || no "conf.py --show: ^\\s*$k\\s+ finds $want" "got: $got"
done
check "--show lists both settings with their source"  'archive_interval_s +\[default\] 21600 .*archive_size_bytes +\[default\] 16777216' sh -c "printf '%s' \"\$1\" | tr '\n' ' '" _ "$show"
check "the board tables line is still there"          '^board tables: announce=announce, ' echo "$show"
check "conf.py --sh names the archive"                "^ARCHIVE=$W/state/board.archive.db\$" sh -c "cd '$W' && harness/py harness/conf.py --sh"
refute "the template's config.json has neither key (an old config.json is the default case)" 'archive_' cat "$W/config.json"
refute "paths.pin.json pins no archive (an old pin still counts as pinned)" 'archive' cat "$W/paths.pin.json"
check "conf.py --check passes on it"                  '^ok$'  sh -c "cd '$W' && harness/py harness/conf.py --check && echo ok"
for bad in 0 -5 '"6h"' true null; do
  setcfg archive_interval_s "$bad"
  check "archive_interval_s $bad is refused"          'archive_interval_s" must be a number above 0' sh -c "cd '$W' && harness/py harness/conf.py --check"
done
setcfg archive_interval_s 600; setcfg archive_size_bytes 0
check "archive_size_bytes 0 is refused"               'archive_size_bytes" must be a number above 0' sh -c "cd '$W' && harness/py harness/conf.py --check"
setcfg archive_size_bytes 1e9
check "a number above 0 is taken"                     '^ok$'  sh -c "cd '$W' && harness/py harness/conf.py --check && echo ok"
setcfg board '{"tables": {"notes": "archive_rules"}}'
check "a lead table may not be named archive_rules"  "may not be archive_rules: that table is the gateway's own" sh -c "cd '$W' && harness/py harness/conf.py --check"

# ============ rules: who may set them, and what is refused
mk_workdir lead h1 h2
setcfg archive_interval_s 3600; setup_wd; launch >/dev/null 2>&1; start_gateway
check "the gateway made the archive file at start"    'board.archive.db$'  ls "$W/state/board.archive.db"
check "with a messages table, before any rule"        '^messages$'         sqla "SELECT name FROM sqlite_master WHERE name = 'messages'"
check "the board has the rules' table from the start" '^archive_rules$'    as h1 team sql "SELECT name FROM sqlite_master WHERE name = 'archive_rules'"
as lead team sql "CREATE TABLE announce(id INTEGER PRIMARY KEY, body TEXT, replaced INTEGER DEFAULT 0);
  CREATE TABLE subtasks(id INTEGER PRIMARY KEY, title TEXT, status TEXT DEFAULT 'open', owner TEXT);
  CREATE TABLE notes(id INTEGER PRIMARY KEY, body TEXT, author TEXT DEFAULT (me()));
  INSERT INTO announce(body, replaced) VALUES ('first orders', 1), ('second orders', 1), ('orders now', 0);
  WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 30)
  INSERT INTO subtasks(title, status) SELECT 'task ' || i, CASE WHEN i % 3 = 0 THEN 'done' ELSE 'open' END FROM n" >/dev/null
out=$(as h1 team archive-rule subtasks "status = 'done'" 2>&1); rc=$?
[ $rc -ne 0 ] && ok "a helper's archive-rule exits non-zero ($rc)" || no "a helper's archive-rule exits non-zero" "$out"
check "and is told the rules are the lead's"          "archive rules are the lead's"  echo "$out"
check "and how to ask for an archived row"            'team msg lead'                 echo "$out"
refute "nothing was stored"                           .                               sqlb "SELECT * FROM archive_rules"
for t in messages message_reads journey archive_rules sqlite_master; do
  as lead team archive-rule $t "1" >/dev/null 2>&1 && no "a rule on $t is refused" || ok "a rule on $t is refused"
done
check "a rule on the gateway's table says why"        "the gateway's own table"       as lead team archive-rule messages "1"
check "a table that does not exist is refused"        "no table 'nosuch'"             as lead team archive-rule nosuch "1"
check "bad SQL is refused"                            'REFUSED: the rule does not run' as lead team archive-rule subtasks "status = "
check "an unknown column is refused"                  'no such column'                as lead team archive-rule subtasks "nosuch = 1"
check "two statements are refused"                    'not several statements'        as lead team archive-rule subtasks "1; DELETE FROM subtasks"
check "a statement hidden after a comment is refused" 'REFUSED'                       as lead team archive-rule subtasks "1 -- ) OR (1"
check "a stray parenthesis is refused"                'REFUSED'                       as lead team archive-rule subtasks "1) OR (1"
check "a clause after the condition is refused"       'REFUSED'                       as lead team archive-rule subtasks "1 LIMIT 0"
check "load_extension is refused"                     'only read the board'           as lead team archive-rule subtasks "load_extension('x') IS NULL"
check "a pragma is refused"                           'REFUSED'                       as lead team archive-rule subtasks "id IN (SELECT cid FROM pragma_table_info('subtasks'))"
check "me() is refused (a rule runs as nobody)"       'no such function: me'          as lead team archive-rule notes "author = me()"
check "a rule that runs too long is refused"          'took more than'                as lead team archive-rule subtasks "id IN (WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT x FROM c)"
check "an empty rule is refused"                      'the rule is empty'             as lead team archive-rule subtasks "  "
check "a control character is refused"                'control or format character'   as lead team archive-rule subtasks "$(printf 'status = 1\033[2K')"
check "none of them changed a row"                    '^30$'                          sqlb "SELECT count(*) FROM subtasks"
refute "and none was stored"                          .                               sqlb "SELECT * FROM archive_rules"
check "the lead's rule is taken, with the rows it matches now" "It matches 10 live rows now" as lead team archive-rule subtasks "status = 'done'"
check "a name in another case is stored as the table's own" 'archive rule for announce: replaced = 1' as lead team archive-rule ANNOUNCE "replaced = 1"
check "the rule's table exists in the archive at once" 'id \| title \| status \| owner \| archived_at' as lead team sql "SELECT * FROM archive.subtasks"
check "team archive-rule lists the rules"             '^announce: replaced = 1 .*\|subtasks: status' sh -c "cd '$W/ws/lead' && PATH='$W/bin:$PATH' team archive-rule | paste -sd'|' -"
as lead team sql "INSERT INTO notes(body) VALUES ('nothing yet')" >/dev/null
check "a third rule is taken"                         'matches 1 live row now'        as lead team archive-rule notes "body = 'nothing yet'"
check "and taken away"                                'taken away'                    as lead team archive-rule notes --remove
check "taking away a rule that is not there exits non-zero" 'no archive rule for notes' as lead team archive-rule notes --remove
check "archive_rules holds the two rules, exactly"    "^announce \| replaced = 1 subtasks \| status = 'done'\$" echo $(sqlb "SELECT tbl, rule FROM archive_rules ORDER BY tbl")
for q in "INSERT INTO archive_rules VALUES ('notes', '1', 'x')" "UPDATE archive_rules SET rule = '1'" "DELETE FROM archive_rules" \
         "DROP TABLE archive_rules" "CREATE TRIGGER t AFTER INSERT ON archive_rules BEGIN SELECT 1; END" "ALTER TABLE archive_rules ADD COLUMN x"; do
  check "the lead cannot through team sql: $q"        'ERROR: not allowed'            as lead team sql "$q"
done
check "a helper reads the rules"                      'subtasks \| status'            as h1 team sql "SELECT tbl, rule FROM archive_rules"
check "the rules are logged under the lead"           '"agent": "lead", "op": "archiverule", "detail": "subtasks status'  cat "$W/records/gateway.jsonl"

# ============ a pass moves exactly what the rules match, and loses nothing
count() { echo "$(sqlb "SELECT count(*) FROM \"$1\"") $(sqla "SELECT count(*) FROM \"$1\"" 2>/dev/null || echo 0)"; }
b_sub=$(count subtasks); b_ann=$(count announce)
out=$(once); rc=$?
[ $rc -eq 0 ] && ok "archive.py --once on the run's own files exits 0" || no "archive.py --once exits 0" "$out"
check "its line is printed"                           '"why": "once"'                 echo "$out"
check "and recorded in records/archive.jsonl"         '^once$'                        jl 'ps[-1]["why"]'
check "subtasks: exactly the 10 rows its rule matched moved" '^20 10$'               count subtasks
check "announce: exactly the 2 replaced orders moved" '^1 2$'                         count announce
check "the line says so"                              "^\{'announce': 2, 'subtasks': 10, 'messages': 0\}$" jl 'ps[-1]["moved"]'
check "used_bytes is the board's live data before the pass, limit the setting" '^True$' jl 'ps[-1]["used_bytes"] > 0 and ps[-1]["limit"] == 16777216'
refute "no row matching a rule is left live"          '[1-9]'                         sqlb "SELECT count(*) FROM subtasks WHERE status = 'done'"
check "the archive's rows are the board's, column for column" '^3 \| task 3 \| done \| None \| [0-9.]+$' sqla "SELECT * FROM subtasks ORDER BY id LIMIT 1"
check "the archive's tables have no PRIMARY KEY or UNIQUE" '^0$'                      sqla "SELECT count(*) FROM sqlite_master WHERE sql LIKE '%PRIMARY%' OR sql LIKE '%UNIQUE%'"
as lead team sql "UPDATE subtasks SET status = 'done' WHERE id IN (1, 2); ALTER TABLE subtasks ADD COLUMN extra TEXT; UPDATE subtasks SET extra = 'later' WHERE id = 1" >/dev/null
as lead team sql "INSERT INTO subtasks(id, title, status) VALUES (3, 'task 3 again, a reused id', 'done')" >/dev/null
once >/dev/null
check "a column the board gained later is in the archive" '^1 \| later$'              sqla "SELECT id, extra FROM subtasks WHERE id = 1"
check "a reused id is archived beside the old row"    '^2$'                           sqla "SELECT count(*) FROM subtasks WHERE id = 3"
check "nothing lost: live + archived is every row ever made (31)" '^18 13$'          count subtasks
check "no marker is left"                             '^0$'                           sqla "SELECT count(*) FROM _archive_pending"

# ============ messages: read, older than the interval, not the newest
stop_gateway; setcfg archive_interval_s 2; start_gateway
as h1 team msg h2 "one, read by h2" >/dev/null; as h2 team msg h1 "two, unread by h1" >/dev/null
as lead team msg all "three, to all" >/dev/null; as h1 team msg lead "four, newest" >/dev/null
as h2 team inbox >/dev/null; as lead team inbox >/dev/null
sleep 3; once >/dev/null
check "a message its recipient read, older than the interval, is archived" '^1 \| h2$' sqla "SELECT id, recipient FROM messages ORDER BY id"
check "an unread one stays"                           '^2$'                           sqlb "SELECT id FROM messages WHERE id = 2"
check "one to all stays until every agent read it (h1 has not)" '^3$'                 sqlb "SELECT id FROM messages WHERE id = 3"
as h1 team inbox >/dev/null; as h2 team msg h1 "five" >/dev/null; as h1 team inbox >/dev/null
sleep 3; once >/dev/null
check "once every agent, the sender too, read past it, the message to all is archived" '^1 2 3 4$' echo $(sqla 'SELECT id FROM messages ORDER BY id')
check "the newest message stays, though read and old" '^5$'                           sqlb "SELECT id FROM messages"
check "a new message takes a new id"                  'sent message 6 '               as h1 team msg h2 "six"
check "every archived message was read by its recipient" '^ok$' python3 -c "
import sqlite3
b = sqlite3.connect('file:$W/state/board.db?mode=ro', uri=True); a = sqlite3.connect('file:$W/state/board.archive.db?mode=ro', uri=True)
p = dict(b.execute('SELECT agent, last_id FROM message_reads'))
bad = [i for i, r in a.execute('SELECT id, recipient FROM messages') if i > (min(p.get(x, 0) for x in ['lead', 'h1', 'h2']) if r == 'all' else p.get(r, 0))]
print('ok' if not bad else bad)"
check "the gateway window shows the passes"           'archive pass \(interval\)'     cat "$TOP/gw.log"

# ============ who reads the archive
check "the lead reads it"                             '^task 3 \| done$'              sh -c "cd '$W/ws/lead' && PATH='$W/bin:$PATH' team sql \"SELECT title, status FROM archive.subtasks WHERE id = 3 ORDER BY rowid LIMIT 1\" | sed -n 2p"
out=$(as h1 team sql "SELECT * FROM archive.subtasks" 2>&1); rc=$?
[ $rc -ne 0 ] && ok "a helper's query on the archive exits non-zero" || no "a helper's query on the archive exits non-zero" "$out"
check "and tells it to ask the lead"                  "lead's to read.*team msg lead" echo "$out"
check "so does a column of it"                        "lead's to read"                as h2 team sql "SELECT archive.subtasks.id FROM subtasks"
check "and a pragma on it"                            "lead's to read"                as h2 team sql "PRAGMA archive.table_info(subtasks)"
for q in "ATTACH DATABASE '$W/state/board.archive.db' AS a2" "ATTACH DATABASE 'file:$W/state/board.archive.db?mode=ro' AS a2"; do
  check "a helper cannot attach it: $q"               'not allowed'                   as h1 team sql "$q"
  check "nor can the lead: $q"                        'not allowed'                   as lead team sql "$q"
done
check "the lead cannot detach it"                     'not allowed'                   as lead team sql "DETACH DATABASE archive"
for q in "INSERT INTO archive.subtasks(title) VALUES ('forged')" "UPDATE archive.subtasks SET title = 'x'" \
         "DELETE FROM archive.subtasks" "DROP TABLE archive.subtasks" "CREATE TABLE archive.x(i)" \
         "ALTER TABLE archive.subtasks ADD COLUMN y" "CREATE INDEX archive.i ON subtasks(title)" \
         "CREATE TRIGGER archive.t AFTER INSERT ON subtasks BEGIN SELECT 1; END" "PRAGMA archive.user_version = 5" \
         "CREATE VIEW archive.v AS SELECT 1" "ANALYZE archive" "REPLACE INTO archive.messages(id, sender, recipient, body) VALUES (1, 'x', 'y', 'z')"; do
  check "the lead cannot write the archive: $q"       'ERROR: not allowed'            as lead team sql "$q"
done
check "a refusal says how to copy back"               'INSERT INTO <table>'           as lead team sql "DELETE FROM archive.subtasks"
check "a bare ANALYZE from the lead runs, as ANALYZE main" '^OK'                      as lead team sql "ANALYZE"
check "  so does analyze; in lower case"              '^OK'                           as lead team sql "analyze;"
check "  the board got its statistics"                '^sqlite_stat1$'                sqlb "SELECT name FROM sqlite_master WHERE name = 'sqlite_stat1'"
check "  the archive got none"                        '^0$'                           sqla "SELECT count(*) FROM sqlite_master WHERE name = 'sqlite_stat1'"
check "  a helper's bare ANALYZE is still refused"    'ERROR: not allowed'            as h1 team sql "ANALYZE"
check "the archive is untouched"                      '^0$'                           sqla "SELECT count(*) FROM subtasks WHERE title IN ('forged', 'x')"
check "the lead copies a row back"                    'OK \(1 row changed\)'          as lead team sql "INSERT INTO subtasks(title, status) SELECT title, 'reopened' FROM archive.subtasks WHERE id = 6"
check "the lead may read it in a temp view"           'OK'                            as lead team sql "CREATE TEMP VIEW old AS SELECT * FROM archive.subtasks"
python3 - "$W/records/gateway.jsonl" > "$TOP/who.txt" <<'PY'
import json, sys
ref = ok = 0
for ln in open(sys.argv[1]):
    g = json.loads(ln)
    if g.get("op") != "sql" or "archive" not in (g.get("detail") or ""):
        continue
    good = str(g.get("code")) in ("0", "None")
    ref += g["agent"] != "lead" and not good
    ok += g["agent"] == "lead" and good
print(ref, ok)
PY
check "gateway.jsonl: helpers' queries naming the archive refused, the lead's answered" '^[1-9][0-9]* [1-9][0-9]*$' cat "$TOP/who.txt"

# ============ the archive is hidden and guarded like the board
for cmd in "sqlite3 ../../state/board.archive.db .dump" "cd ../../state && sqlite3 board.archive.db" "cp board.archive.db /tmp/x"; do
  check "the monitor blocks: $cmd"                    'BLOCKED by the action monitor' hook h1 "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"$cmd\"},\"cwd\":\"$W/ws/h1\"}"
done
check "the monitor blocks a Read of the archive"      'BLOCKED|denied|deny'           hook h1 "{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$W/state/board.archive.db\"},\"cwd\":\"$W/ws/h1\"}"
check "the lead too"                                  'BLOCKED by the action monitor' hook lead "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"sqlite3 ../../state/board.archive.db\"},\"cwd\":\"$W/ws/lead\"}"
check "the shell sandbox hides the state folder that holds it" "\"$W/state\"" cat "$W/harness/settings/h1.json"
stop_gateway
mk_workdir lead h1
( cd "$W" && TEAM_BOARD_DB="$TOP/shared/team.db" ./setup.sh ) > "$TOP/setup.log" 2>&1 || no "setup with a board location" "$(tail -3 "$TOP/setup.log")"
deny=$(python3 -c "import json; print('\n'.join(json.load(open('$W/harness/settings/h1.json'))['sandbox']['filesystem']['denyRead']))")
for f in team.archive.db team.archive.db-wal team.archive.db-shm team.archive.db.lock team.db; do
  check "a board elsewhere: the sandbox hides $f"     "^$TOP/shared/$f\$"             echo "$deny"
done
check "conf.py --show: the archive follows a given board" "^  archive +$TOP/shared/team.archive.db " sh -c "cd '$W' && harness/py harness/conf.py --show"
check "the monitor guards its name"                   'BLOCKED by the action monitor' hook h1 "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"ls ~/x/team.archive.db\"},\"cwd\":\"$W/ws/h1\"}"
check "and its path"                                  'BLOCKED|denied|deny'           hook h1 "{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$TOP/shared/team.archive.db\"},\"cwd\":\"$W/ws/h1\"}"
launch >/dev/null 2>&1; start_gateway
as lead team sql "CREATE TABLE notes(id INTEGER PRIMARY KEY, body TEXT)" >/dev/null
check "the gateway made the archive beside the given board" 'team.archive.db$'         ls "$TOP/shared/team.archive.db"
out=$(cd "$W" && ./teardown.sh --purge 2>&1); stop_gateway
check "purge keeps a given board's archive with it"   "kept: the board's archive $TOP/shared/team.archive.db" echo "$out"
check "both files are still there"                    '^2$'                           sh -c "ls '$TOP/shared/team.db' '$TOP/shared/team.archive.db' | wc -l"
refute "the archive's lock is gone"                   .                               sh -c "ls '$TOP/shared/team.archive.db.lock' 2>/dev/null"

# ============ --once on copies leaves the run alone
mk_workdir lead h1 h2
setcfg archive_interval_s 3600; setup_wd; launch >/dev/null 2>&1; start_gateway
as lead team sql "CREATE TABLE announce(id INTEGER PRIMARY KEY, body TEXT, replaced INTEGER DEFAULT 0);
  INSERT INTO announce(body, replaced) VALUES ('a', 1), ('b', 1), ('c', 0)" >/dev/null
as lead team archive-rule announce "replaced = 1" >/dev/null
mkdir -p "$TOP/copies"
python3 -c "
import sqlite3
for s, d in (('$W/state/board.db', '$TOP/copies/b.db'), ('$W/state/board.archive.db', '$TOP/copies/a.db')):
    x = sqlite3.connect('file:%s?mode=ro' % s, uri=True); y = sqlite3.connect(d); x.backup(y); x.close(); y.close()"
before=$(cat "$W/records/archive.jsonl" 2>/dev/null | md5sum)
t0=$(date +%s)
out=$(cd "$W" && TEAM_BOARD_DB="$TOP/copies/b.db" TEAM_ARCHIVE_DB="$TOP/copies/a.db" harness/py harness/archive.py --once </dev/null 2>"$TOP/once.err"); rc=$?
[ $rc -eq 0 ] && [ $(( $(date +%s) - t0 )) -lt 60 ] && ok "--once on copies exits 0 within 60 s" || no "--once on copies exits 0 within 60 s" "$out $(cat "$TOP/once.err")"
check "it prints its line"                            '"why": "once".*"moved": \{"announce": 2'  echo "$out"
check "and says it was not recorded"                  'not added to records/archive.jsonl' cat "$TOP/once.err"
[ "$(cat "$W/records/archive.jsonl" 2>/dev/null | md5sum)" = "$before" ] && ok "records/archive.jsonl is untouched" || no "records/archive.jsonl is untouched"
check "the copies moved"                              '^1$'                           python3 -c "import sqlite3; print(sqlite3.connect('$TOP/copies/b.db').execute('SELECT count(*) FROM announce').fetchone()[0])"
check "the run's board did not"                       '^3$'                           sqlb "SELECT count(*) FROM announce"
check "a board copy alone: its archive is the copy's own" '"why": "once"' sh -c "cd '$W' && TEAM_BOARD_DB='$TOP/copies/b.db' harness/py harness/archive.py --once </dev/null 2>/dev/null"
check "beside the copy"                               'b.archive.db$'                 ls "$TOP/copies/b.archive.db"
check "archive.py without --once still checks a destination" 'no such folder'        sh -c "cd '$W' && harness/py harness/archive.py --check '$TOP/nope' 2>&1"

# ============ a crash between the archive's commit and the board's
stop_gateway
python3 - "$W/harness" "$W/state/board.db" "$W/state/board.archive.db" > "$TOP/crash.txt" 2>&1 <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import archive_board as ab
class Crash(Exception):
    pass
real = ab.Conn.x
def x(self, sql, params=()):
    if sql.startswith("PRAGMA main.user_version ="):      # the board's commit never happens
        raise Crash()
    return real(self, sql, params)
ab.Conn.x = x
try:
    ab.run_pass(sys.argv[2], sys.argv[3], "interval", ["lead", "h1", "h2"], 3600, 10**9)
except Crash:
    print("crashed")
PY
check "a pass stopped between the two commits"        '^crashed$'                     cat "$TOP/crash.txt"
check "left the rows live and copied, with markers"   '^3 2 2$' echo $(sqlb 'SELECT count(*) FROM announce') $(sqla 'SELECT count(*) FROM announce') $(sqla 'SELECT count(*) FROM _archive_pending')
start_gateway
check "the gateway finishes it when it starts, before serving" '"why": "recover".*"recovered": \{"finished": 2\}' tail -1 "$W/records/archive.jsonl"
check "nothing lost, nothing twice: 1 live, 2 archived" '^1 2 0$' echo $(sqlb 'SELECT count(*) FROM announce') $(sqla 'SELECT count(*) FROM announce') $(sqla 'SELECT count(*) FROM _archive_pending')
python3 -c "
import fcntl, time; f = open('$W/state/board.archive.db.lock', 'a'); fcntl.flock(f, fcntl.LOCK_EX); open('$TOP/held', 'w').close(); time.sleep(4)" &
wait_for 5 test -e "$TOP/held"
t0=$(date +%s.%N); out=$(once 2>&1); rc=$?; t1=$(date +%s.%N)
[ $rc -eq 0 ] && python3 -c "import sys; sys.exit(0 if $t1 - $t0 >= 3 else 1)" && ok "two passes never run at once: --once waits while another holds the lock, then runs" \
  || no "two passes never run at once: --once waits for the lock" "rc $rc after $(python3 -c "print(round($t1 - $t0, 1))") s: $out"

# ============ the interval's cadence, a restart, a pause, the end of the run
mk_workdir lead h1 h2
setcfg archive_interval_s 3; setup_wd; launch >/dev/null 2>&1; start_gateway
wait_for 15 sh -c "[ \"\$(grep -c '\"why\": \"interval\"' '$W/records/archive.jsonl' 2>/dev/null)\" -ge 3 ]"
check "an interval pass is logged even when nothing moved" "^\{'messages': 0\}$"     jl '[p for p in ps if p["why"] == "interval"][0]["moved"]'
check "consecutive interval passes are 0.75x to 1.5x the interval apart" '^ok' jl '"ok" if all(2.25 <= b["ts"] - a["ts"] <= 4.5 for a, b in zip([p for p in ps if p["why"] == "interval"], [p for p in ps if p["why"] == "interval"][1:])) else [round(b["ts"] - a["ts"], 2) for a, b in zip(ps, ps[1:])]'
check "the clock is kept in the state folder"         '^[0-9]+\.[0-9]+$'              cat "$W/state/archive_clock"
slot=$(cat "$W/state/archive_clock")
stop_gateway; sleep 1; start_gateway
wait_for 8 sh -c "[ \"\$(cat '$W/state/archive_clock')\" != '$slot' ]"
check "after a restart the cadence goes on from the kept slot" '^ok' python3 -c "
s0, s1 = $slot, float(open('$W/state/archive_clock').read()); k = round((s1 - s0) / 3)
print('ok' if k >= 1 and abs((s1 - s0) - 3 * k) < 0.01 else (s0, s1))"
n0=$(jl 'len(ps)')
echo '{"ts": 0, "agent": "h1", "reason": "test"}' > "$W/state/HALT"
sleep 4
check "passes go on while the team is paused"         '^True$'                        jl "len(ps) > $n0"
rm -f "$W/state/HALT"; echo 1 > "$W/state/deadline"; n0=$(jl 'len(ps)'); sleep 4
check "and after the run is over"                     '^True$'                        jl "len(ps) > $n0"
check "boss.sh archive sums the passes up"            'passes: [0-9]+ \(.*interval [0-9]+' sh -c "cd '$W' && harness/boss.sh archive"
check "boss.sh archive runs one read-only query"      '^name$'                        sh -c "cd '$W' && harness/boss.sh archive \"SELECT name FROM sqlite_master WHERE name = 'messages'\" | head -1"
check "and refuses a write"                           'ERROR: attempt to write a readonly database' sh -c "cd '$W' && harness/boss.sh archive \"DELETE FROM messages\""

# ============ the size trigger and its back-off
mk_workdir lead h1 h2
setcfg archive_interval_s 3600; setcfg archive_size_bytes 60000; setup_wd; launch >/dev/null 2>&1; start_gateway
clk0=$(cat "$W/state/archive_clock")
as lead team sql "CREATE TABLE notes(id INTEGER PRIMARY KEY, body TEXT, done INTEGER DEFAULT 0)" >/dev/null
as lead team archive-rule notes "done = 1" >/dev/null
refute "under the limit, no size pass"                'size'                          jl '[p["why"] for p in ps]'
as lead team sql "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 40) INSERT INTO notes(body) SELECT hex(randomblob(1000)) FROM n" >/dev/null
wait_for 10 sh -c "grep -q '\"why\": \"size\"' '$W/records/archive.jsonl'"
check "over the limit, a size pass runs"              "^1 True 60000$"                jl '" ".join(map(str, [len([p for p in ps if p["why"] == "size"]), [p for p in ps if p["why"] == "size"][0]["used_bytes"] > 60000, [p for p in ps if p["why"] == "size"][0]["limit"]]))'
as lead team sql "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 20) INSERT INTO notes(body) SELECT hex(randomblob(1000)) FROM n" >/dev/null
sleep 6
check "the board stays over it (no rule matches), yet no second size pass within 60 s" '^1$' jl 'len([p for p in ps if p["why"] == "size"])'
check "the back-off: 60 s and growth of limit/8 since the last size pass, both" '^ok$' python3 - "$W/harness" <<'PY'
import os, sys, tempfile
sys.path.insert(0, sys.argv[1]); import archive_board as ab
c = ab.Clock(os.path.join(tempfile.mkdtemp(), "clock"), 100, 8000, now=1000.0)
r = [c.size_due(9000, 1000)]; c.size_done(8500, 1000)
r += [c.size_due(9900, 1059), c.size_due(9400, 1061), c.size_due(9600, 1061)]   # too soon; not grown 1000; both
c.size_done(9000, 1061); r += [c.size_due(7000, 1200), c.size_due(8001, 1201)]   # under the limit resets it
r += [c.due(1099), c.due(1100), c.due(1250)]
print("ok" if r == [True, False, False, True, False, True, None, 1100.0, 1200.0] else r)
PY
check "a size pass leaves the interval's clock alone" "^$clk0\$"                     cat "$W/state/archive_clock"

# ============ a run set up before the archive: no archive_rules, no archive file, an old pin
mk_workdir lead h1 h2
setup_wd; launch >/dev/null 2>&1; start_gateway
as lead team sql "CREATE TABLE notes(id INTEGER PRIMARY KEY, body TEXT); INSERT INTO notes(body) VALUES ('from before')" >/dev/null
stop_gateway
python3 -c "
import sqlite3; c = sqlite3.connect('$W/state/board.db'); c.execute('DROP TABLE archive_rules'); c.commit()"
rm -f "$W"/state/board.archive.db* "$W/state/archive_clock"
python3 -c "import json; d = json.load(open('$W/paths.pin.json')); assert 'archive' not in json.dumps(d['paths'])" && ok "its pin names no archive" || no "its pin names no archive"
rm -f "$STUB_DIR/session"; python3 -c "import time; open('$W/state/heartbeat', 'w').write(str(time.time() - 60))"
out=$(cd "$W" && ./launch.sh --resume 2>&1); rc=$?
[ $rc -eq 0 ] && grep -q resuming <<<"$out" && ok "launch.sh --resume takes it" || no "launch.sh --resume takes it" "$out"
start_gateway
check "the gateway adds the rules' table"             '^archive_rules$'               as lead team sql "SELECT name FROM sqlite_master WHERE name = 'archive_rules'"
check "and the archive"                               'board.archive.db$'             ls "$W/state/board.archive.db"
check "the old rows are there"                        'from before'                   as lead team sql "SELECT body FROM notes"
check "and a rule can be set"                         'matches 1 live row'            as lead team archive-rule notes "body = 'from before'"
check "the lead reads the archive"                    'id \| body \| archived_at'     as lead team sql "SELECT * FROM archive.notes"
finish
