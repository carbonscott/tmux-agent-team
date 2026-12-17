#!/bin/bash
# Acceptance: the board's archive (SKILL.md, "The board's archive"): every archive_interval_s, and when
# the board's live data passes archive_size_bytes, the gateway moves the rows the lead's rules match, and
# messages already read, off the board into a second file that only the lead (and the boss) can read.
. "$(dirname "$0")/../lib.sh"
jl() { python3 -c "import json, sys; ps = [json.loads(x) for x in open(sys.argv[1]) if x.strip()]; print(eval(sys.argv[2]))" "$W/records/archive.jsonl" "$1"; }

mk_workdir lead h1 h2
setcfg archive_interval_s 3; setcfg archive_size_bytes 200000; setup_wd; launch >/dev/null 2>&1; start_gateway
check "boss.sh settings shows where the archive is"   "^  archive +$W/state/board.archive.db " sh -c "cd '$W' && harness/boss.sh settings"
as lead team sql "CREATE TABLE announce(id INTEGER PRIMARY KEY, body TEXT, replaced INTEGER DEFAULT 0);
  CREATE TABLE subtasks(id INTEGER PRIMARY KEY, title TEXT, status TEXT DEFAULT 'open');
  INSERT INTO announce(body, replaced) VALUES ('old orders', 1), ('orders now', 0);
  INSERT INTO subtasks(title, status) VALUES ('a', 'done'), ('b', 'open'), ('c', 'done')" >/dev/null
check "the lead declares a rule for its orders"       'archive rule for announce: replaced = 1' as lead team archive-rule announce "replaced = 1"
check "and for its to-do list"                        'It matches 2 live rows now'  as lead team archive-rule subtasks "status = 'done'"
as h1 team archive-rule subtasks "1" >/dev/null 2>&1 && no "a helper cannot declare a rule" || ok "a helper cannot declare a rule"
as lead team archive-rule subtasks "1; DROP TABLE subtasks" >/dev/null 2>&1 && no "a rule that is not one condition is refused" || ok "a rule that is not one condition is refused"
as h1 team msg h2 "read soon" >/dev/null; as h2 team inbox >/dev/null; as h2 team msg h1 "the newest" >/dev/null
wait_for 15 sh -c "python3 -c \"import sqlite3; c = sqlite3.connect('file:$W/state/board.archive.db?mode=ro', uri=True); exit(0 if c.execute('SELECT count(*) FROM messages').fetchone()[0] else 1)\""
check "an interval pass moved the replaced order"     '^orders now$'                as lead team sql "SELECT body FROM announce"
check "and the finished tasks"                        '^b$'                         sh -c "cd '$W/ws/h1' && PATH='$W/bin:$PATH' team sql 'SELECT title FROM subtasks' | sed -n 2,9p"
check "and the message already read, not the newest"  '^1$'                         sh -c "cd '$W/ws/lead' && PATH='$W/bin:$PATH' team sql 'SELECT id FROM archive.messages' | sed -n 2p"
check "the lead reads the archive"                    'old orders'                  as lead team sql "SELECT body FROM archive.announce"
out=$(as h1 team sql "SELECT * FROM archive.subtasks" 2>&1); rc=$?
[ $rc -ne 0 ] && ok "a helper cannot" || no "a helper cannot" "$out"
check "and is told to ask the lead"                   'team msg lead'               echo "$out"
check "the lead can copy a row back"                  'OK \(1 row changed\)'        as lead team sql "INSERT INTO subtasks(title, status) SELECT title, 'reopened' FROM archive.subtasks WHERE title = 'a'"
check "but nobody writes the archive"                 'not allowed'                 as lead team sql "DELETE FROM archive.subtasks"
check "each pass is one line in records/archive.jsonl" '^True$' jl 'all(set(p) >= {"ts", "why", "used_bytes", "limit", "moved"} and p["why"] in ("interval", "size") for p in ps)'
check "passes for the interval come every 3 s"        '^True$' jl 'len(ps) >= 2 and all(2.25 <= b["ts"] - a["ts"] <= 4.5 for a, b in zip(ps, ps[1:]))'
check "the gateway log shows the helper refused and the lead answered" '^True$' python3 -c "
import json; g = [json.loads(l) for l in open('$W/records/gateway.jsonl')]; a = [x for x in g if x['op'] == 'sql' and 'archive' in x['detail']]
print(any(x['agent'] != 'lead' and x['code'] != 0 for x in a) and any(x['agent'] == 'lead' and x['code'] == 0 for x in a))"
as lead team sql "CREATE TABLE notes(id INTEGER PRIMARY KEY, body TEXT); WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 120) INSERT INTO notes(body) SELECT hex(randomblob(1000)) FROM n" >/dev/null
wait_for 10 sh -c "grep -q '\"why\": \"size\"' '$W/records/archive.jsonl'"
check "a board over its size limit gets a size pass"  '^True$' jl 'any(p["why"] == "size" and p["used_bytes"] > 200000 and p["limit"] == 200000 for p in ps)'
check "boss.sh archive sums it up"                    'rows in the archive: .*announce 1.*subtasks 2' sh -c "cd '$W' && harness/boss.sh archive"
check "and lists the rules"                           'subtasks: status' sh -c "cd '$W' && harness/boss.sh archive"
mkdir -p "$TOP/c"; cp "$W/state/board.db" "$TOP/c/b.db" 2>/dev/null
python3 -c "
import sqlite3
for s, d in (('$W/state/board.db', '$TOP/c/b.db'), ('$W/state/board.archive.db', '$TOP/c/a.db')):
    x = sqlite3.connect('file:%s?mode=ro' % s, uri=True); y = sqlite3.connect(d); x.backup(y)"
n0=$(wc -l < "$W/records/archive.jsonl")
check "archive.py --once runs one pass on the files the variables name" '"why": "once"' sh -c "cd '$W' && TEAM_BOARD_DB='$TOP/c/b.db' TEAM_ARCHIVE_DB='$TOP/c/a.db' harness/py harness/archive.py --once </dev/null 2>/dev/null"
n1=$(wc -l < "$W/records/archive.jsonl")
[ "$n1" -le $((n0 + 1)) ] && ! tail -n $((n1 - n0)) "$W/records/archive.jsonl" | grep -q '"why": "once"' \
  && ok "and leaves the run's records alone" || no "and leaves the run's records alone" "$(tail -2 "$W/records/archive.jsonl")"
check "the monitor guards the archive as it guards the board" 'BLOCKED by the action monitor' sh -c "
  echo '{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"sqlite3 ../../state/board.archive.db\"},\"cwd\":\"$W/ws/h1\"}' | python3 '$W/harness/hook.py' h1"
rm -f "$W/state/HALT"
DEST=$TOP/dest; mkdir -p "$DEST"
out=$(cd "$W" && ./teardown.sh --archive "$DEST" 2>&1)
f=$(ls "$DEST"/team-archive-*.tar.gz 2>/dev/null | head -1)
check "the sealed file keeps the archive passes' records" 'records/archive.jsonl$' tar -tzf "${f:-/nonexistent}"
refute "and leaves the board's archive out, as the board" 'board' tar -tzf "${f:-/nonexistent}"
refute "the run's archive is deleted with the run"    .                             sh -c "ls '$W/state/board.archive.db' 2>/dev/null"

check "SKILL.md documents the board's archive"        "The board's archive"         cat "$REPO/SKILL.md"
check "references/settings.md lists both settings"   'archive_interval_s.*21600'   cat "$REPO/references/settings.md"
check "the lead's brief asks for a rule per table"    'team archive-rule'           cat "$REPO/template/docs/lead.md"
check "a helper's brief says how to ask for an archived row" 'archive only the lead reads' cat "$REPO/template/docs/helper.md"
check "team help lists archive-rule"                  'team archive-rule'           sh -c "cd '$REPO/template' && python3 bin/team help"
finish
