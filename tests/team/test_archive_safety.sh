#!/bin/bash
# The board's archive, on the cases a review of it broke: each section fails on the code before its fix.
#   bash tests/team/test_archive_safety.sh [section ...]     (default: every section)
# F1 a column named rowid, _rowid_ or oid never names the archive's copies (recovery after a stopped pass)
# F2 archived values are stored exactly as the board held them (no type affinity in the archive)
# F3 one time budget for a whole pass, on everything it runs while it holds the board's write lock
# F4 the boss sees archived messages; an agent's `team inbox --all` says what it shows
# F6 the lead's triggers never run with the pass's rights, recovery included, on every Python
# F7 the gateway serves the team when the archive cannot be opened, and its archiver never dies
# F8 small ones: a quoted file: URI for the archive's check; archive-rule answers within the client's wait
#    (the branch line's cap: tests/team/test_branch_line_cap.sh; an npm install of claude: test_pin_safety.sh P8)
. "$(dirname "$0")/../lib.sh"
want() { case " ${SECTIONS:-all} " in *" all "*|*" $1 "*) return 0;; esac; return 1; }
SECTIONS="$*"
# ab [args] <<'PY' ... PY: the Python on stdin, run on the run's own interpreter (tools/py; $PYX instead
# when set) after the helpers below: archive_board as ab; fresh(name) makes a board with the gateway's own
# tables, $TOP/<name>.db, and names its archive $TOP/<name>.archive.db
ab() { cat "$TOP/abhelp.py" - > "$TOP/abrun.py"; "${PYX:-$W/harness/py}" "$TOP/abrun.py" "$W/harness" "$TOP" "$@"; }
mk_workdir lead h1 h2; setup_wd
cat > "$TOP/abhelp.py" <<'PY'
import json, os, sqlite3, sys, time
sys.path.insert(0, sys.argv[1]); TOP = sys.argv[2]
import archive_board as ab
GW = open(os.path.join(sys.argv[1], "gateway.py")).read().split('MESSAGES_SCHEMA = """')[1].split('"""')[0]
def fresh(name):
    b, a = "%s/%s.db" % (TOP, name), "%s/%s.archive.db" % (TOP, name)
    for p in (b, a):
        for s in ("", "-wal", "-shm", ".lock"):
            if os.path.exists(p + s):
                os.unlink(p + s)
    c = sqlite3.connect(b, isolation_level=None); c.execute("PRAGMA journal_mode = WAL"); c.executescript(GW)
    return c, b, a
def rule(c, t, r):
    c.execute("DELETE FROM archive_rules WHERE tbl = ?", (t,))
    c.execute("INSERT INTO archive_rules VALUES (?, ?, datetime('now'))", (t, r))
def rows(path, sql, *p):
    x = sqlite3.connect("file:%s?mode=ro" % path, uri=True); out = x.execute(sql, p).fetchall(); x.close(); return out
def run(b, a, why="interval", **k):
    return ab.run_pass(b, a, why, k.pop("agents", ["lead", "h1", "h2"]), k.pop("interval_s", 3600), 1 << 30, **k)
def agent_writes(board, fn):
    """fn() while an agent-like writer (busy timeout 8 s, as the gateway's) writes to the board every 0.2 s:
    (fn's result, seconds fn took, the writer's longest wait for the lock, its failures)."""
    import threading
    x = sqlite3.connect(board); x.execute("CREATE TABLE IF NOT EXISTS w (t)"); x.commit(); x.close()
    out, done = {"wait": 0.0, "fail": []}, threading.Event()
    def write():
        w = sqlite3.connect(board, timeout=8, isolation_level=None)
        while not done.is_set():
            t = time.time()
            try:
                w.execute("BEGIN IMMEDIATE"); w.execute("INSERT INTO w VALUES (?)", (t,)); w.execute("COMMIT")
            except sqlite3.Error as e:
                out["fail"].append("%s after %.1f s" % (e, time.time() - t))
            out["wait"] = max(out["wait"], time.time() - t)
            time.sleep(0.2)
        w.close()
    th = threading.Thread(target=write); th.start(); time.sleep(0.3)
    t = time.time()
    try:
        r = fn()
    finally:
        took = time.time() - t; done.set(); th.join()
    return r, took, out["wait"], out["fail"][:2]
SLOW = "a IN (WITH RECURSIVE r(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM r) SELECT x FROM r WHERE x < 0)"   # never ends
def slow_index(c, t, rows, size):
    """Table t whose expression index costs about a second per row: each insert, update or delete pays it."""
    c.execute("CREATE TABLE %s (a INTEGER, k INTEGER)" % t)
    c.executemany("INSERT INTO %s VALUES (?, ?)" % t, [(size, i) for i in range(rows)])
    c.execute("CREATE INDEX %s_slow ON %s (length(replace(hex(zeroblob(a)), '0', '1')))" % (t, t))
def stop_between_commits():
    """The next pass stops after the archive's commit, before the board's (as a Ctrl-C on --once could)."""
    real = ab.Conn.x
    def x(self, sql, params=()):
        if sql.startswith("PRAGMA main.user_version ="):
            ab.Conn.x = real
            raise KeyboardInterrupt("stopped between the commits")
        return real(self, sql, params)
    ab.Conn.x = x
PY

# ---- F1: a lead table with a column named rowid (or _rowid_, oid)
if want F1; then
ab > "$TOP/f1.txt" 2>&1 <<'PY'
c, B, A = fresh("f1")
c.execute('CREATE TABLE t ("rowid" INTEGER, v TEXT, w TEXT)')     # its column rowid shadows the rowid
c.execute("INSERT INTO t VALUES (2, 'A', 'x')")
rule(c, "t", "v = 'A'"); ab.prepare(B, A)
print("pass 1 moved", run(B, A)["moved"])
c.execute("INSERT INTO t VALUES (99, 'B', 'x')"); rule(c, "t", "v = 'B'")
stop_between_commits()
try:
    run(B, A, why="once")
except KeyboardInterrupt as e:
    print("pass 2:", e)
print("markers after pass 2:", len(rows(A, "SELECT * FROM _archive_pending")))
c.execute("UPDATE t SET w = 'changed' WHERE v = 'B'")          # the live row changes before the next pass
line = run(B, A)
print("pass 3 recovered", line.get("recovered"), "moved", line["moved"])
print("archive t:", sorted(rows(A, 'SELECT "rowid", v, w FROM t')))
print("board t:", rows(B, 'SELECT "rowid", v, w FROM t'))
# a table whose columns take all three of the names (the board names its rows by the primary key; its
# archive would have no name left for its copies): refused, at the rule and in a pass
c.execute('CREATE TABLE u (id INTEGER PRIMARY KEY, "rowid" INTEGER, "_rowid_" TEXT, "OID" TEXT, v TEXT)')
c.execute("INSERT INTO u VALUES (1, 2, 3, 4, 5)")
print("check_rule u:", ab.check_rule(B, "u", "1"))
rule(c, "u", "1"); line = run(B, A)
print("pass on u: moved", line["moved"].get("u"), "error", line.get("errors", {}).get("u"))
print("u live", rows(B, "SELECT count(*) FROM u")[0][0])
PY
sed 's/^/        /' "$TOP/f1.txt"
check "F1 pass 2 stopped between the commits, leaving its marker"   '^markers after pass 2: 1$'   cat "$TOP/f1.txt"
check "F1 pass 3 drops the stale copy of the changed row"           "recovered \{'dropped': 1\}"   cat "$TOP/f1.txt"
check "F1 the archive holds A once and B as it is now: nothing lost, nothing twice" \
  "^archive t: \[\(2, 'A', 'x'\), \(99, 'B', 'changed'\)\]$" cat "$TOP/f1.txt"
check "F1 and the board holds neither"                              '^board t: \[\]$'             cat "$TOP/f1.txt"
check "F1 a table with columns rowid, _rowid_ and oid is refused at the rule, saying why" \
  "check_rule u: \(2, None, .*rowid, _rowid_ and oid" cat "$TOP/f1.txt"
check "F1 and in a pass, with the reason in the pass line"          "pass on u: moved 0 error .*rowid, _rowid_ and oid" cat "$TOP/f1.txt"
check "F1 its row stays live"                                       '^u live 1$'                  cat "$TOP/f1.txt"
launch >/dev/null 2>&1; start_gateway
as lead team sql 'CREATE TABLE u (id INTEGER PRIMARY KEY, "rowid" INTEGER, "_rowid_" TEXT, "OID" TEXT, v TEXT)' >/dev/null
out=$(as lead team archive-rule u "1" 2>&1); rc=$?
[ $rc -ne 0 ] && ok "F1 team archive-rule refuses that table (exit $rc)" || no "F1 team archive-rule refuses that table" "$out"
check "F1 saying why, and what to do"          'REFUSED: u has columns named rowid, _rowid_ and oid.*Rename one of them' echo "$out"
stop_gateway
fi

# ---- F2: an archived value is the board's value, whatever the archive's table was first made from
if want F2; then
ab > "$TOP/f2.txt" 2>&1 <<'PY'
c, B, A = fresh("f2")
c.execute("CREATE TABLE t (code INTEGER, r INTEGER, b TEXT, done INT)"); c.execute("INSERT INTO t VALUES (1, 1, 'x', 1)")
rule(c, "t", "done = 1"); ab.prepare(B, A)
print("pass 1 moved", run(B, A)["moved"])
c.execute("DROP TABLE t"); c.execute("CREATE TABLE t (code TEXT, r REAL, b BLOB, done INT)")   # the lead remakes it
c.execute("INSERT INTO t VALUES ('007', 3.0, x'00ff', 1)"); c.execute("INSERT INTO t VALUES ('1e3', 2.5, x'', 1)")
q = "SELECT code, typeof(code), r, typeof(r), hex(b), typeof(b) FROM t WHERE done = 1 AND code != 1 ORDER BY code"
before = rows(B, q)
print("pass 2 moved", run(B, A)["moved"])
after = rows(A, q)
print("board before:", before); print("archive after:", after)
print("same:", before == after)
print("archive column types:", [r[2] for r in rows(A, "PRAGMA table_info(t)")])
c.execute("ALTER TABLE t ADD COLUMN n NUMERIC"); c.execute("INSERT INTO t VALUES ('0x1', 1, x'01', 1, '12.0')")
run(B, A)       # the board's NUMERIC column holds 12, an integer; then the lead makes n a TEXT column
c.execute("DROP TABLE t"); c.execute("CREATE TABLE t (code TEXT, r REAL, b BLOB, done INT, n TEXT)")
c.execute("INSERT INTO t VALUES ('0x2', 1, x'02', 1, '12.0')"); run(B, A)
print("added column:", rows(A, "SELECT n, typeof(n) FROM t WHERE code IN ('0x1', '0x2') ORDER BY code"),
      repr(rows(A, "SELECT type FROM pragma_table_info('t') WHERE name = 'n'")[0][0]))
PY
sed 's/^/        /' "$TOP/f2.txt"
check "F2 the table remade INTEGER -> TEXT, INTEGER -> REAL, TEXT -> BLOB: every value archived as it was" '^same: True$' cat "$TOP/f2.txt"
check "F2 '007' stays the text '007', 3.0 the real 3.0, x'00ff' a blob" "^archive after: \[\('007', 'text', 3\.0, 'real', '00FF', 'blob'\), \('1e3', 'text', 2\.5, 'real', '', 'blob'\)\]$" cat "$TOP/f2.txt"
check "F2 the archive's columns carry no type"            "^archive column types: \['', '', '', '', ''\]$" cat "$TOP/f2.txt"
check "F2 a column added later carries none either: 12 and then '12.0' as the board held them" "^added column: \[\(12, 'integer'\), \('12\.0', 'text'\)\] ''$" cat "$TOP/f2.txt"
fi

# ---- F3: one time budget for a whole pass, on everything it runs while it holds the board's write lock
# sql_timeout_s 2 here: the pass may hold the lock 2 s in all (the default 5 s, at most 6 s)
if want F3; then
ab > "$TOP/f3.txt" 2>&1 <<'PY'
print("budget for sql_timeout_s 5, 2, 30:", [getattr(ab, "budget_of", lambda s: None)(s) for s in (5, 2, 30)])
# four tables whose rules never end (put straight into archive_rules: rules that grew slow with the data),
# and one whose rule is quick
c, B, A = fresh("f3a")
for i in range(4):
    c.execute("CREATE TABLE t%d (a)" % i); c.execute("INSERT INTO t%d VALUES (1)" % i); rule(c, "t%d" % i, SLOW)
c.execute("CREATE TABLE f (a)"); c.executemany("INSERT INTO f VALUES (?)", [(1,), (2,), (3,)]); rule(c, "f", "1")
ab.prepare(B, A)
reads, real = [], ab.Conn.read
def counted(self, sql, params=(), *a, **k):
    if '"f"' in sql:
        reads.append(sql)
    return real(self, sql, params, *a, **k)
ab.Conn.read = counted
line, took, wait, fail = agent_writes(B, lambda: run(B, A, limit_s=2))
ab.Conn.read = real
print("slow rules: pass took %.1f s; the agent waited at most %.1f s; its failures %s" % (took, wait, fail))
print("slow rules: f moved", line["moved"].get("f"), "; the slow ones moved", [line["moved"].get("t%d" % i) for i in range(4)])
print("slow rules: errors name", sorted(line.get("errors", {})), [v[:60] for v in line.get("errors", {}).values()][:1])
print("the quick rule was read %d time(s) in the pass" % len(reads))
# a DELETE made slow by the lead's expression index: about 0.5 s a row, 12 rows
c, B, A = fresh("f3b")
slow_index(c, "e", 12, 25000000); rule(c, "e", "1"); ab.prepare(B, A)
line, took, wait, fail = agent_writes(B, lambda: run(B, A, limit_s=2))
print("slow delete: pass took %.1f s; the agent waited at most %.1f s; its failures %s" % (took, wait, fail))
print("slow delete: moved", line["moved"].get("e"), "error", (line.get("errors", {}).get("e") or "none")[:80])
print("slow delete: live %d, archived %d, markers %d" % (rows(B, "SELECT count(*) FROM e")[0][0],
      rows(A, "SELECT count(*) FROM e")[0][0], rows(A, "SELECT count(*) FROM _archive_pending")[0][0]))
c.execute("DROP INDEX e_slow")         # the lead makes it quick: the next pass moves the rows
line = run(B, A, limit_s=2)
print("next pass: moved", line["moved"].get("e"), "errors", line.get("errors"), "live %d archived %d" % (
      rows(B, "SELECT count(*) FROM e")[0][0], rows(A, "SELECT count(*) FROM e")[0][0]))
# recovery made slow: a pass stopped between its commits, then the lead puts the slow index on the table
c, B, A = fresh("f3c")
c.execute("CREATE TABLE r (a INTEGER, k INTEGER)"); c.executemany("INSERT INTO r VALUES (?, ?)", [(25000000, i) for i in range(12)])
rule(c, "r", "1"); ab.prepare(B, A); stop_between_commits()
try:
    run(B, A, limit_s=2)
except KeyboardInterrupt:
    pass
print("stopped pass: live %d, archived %d, markers %d" % (rows(B, "SELECT count(*) FROM r")[0][0],
      rows(A, "SELECT count(*) FROM r")[0][0], rows(A, "SELECT count(*) FROM _archive_pending")[0][0]))
c.execute("CREATE INDEX r_slow ON r (length(replace(hex(zeroblob(a)), '0', '1')))")
line, took, wait, fail = agent_writes(B, lambda: run(B, A, limit_s=2))
print("slow recovery: pass took %.1f s; the agent waited at most %.1f s; its failures %s" % (took, wait, fail))
print("slow recovery: recovered", line.get("recovered"), "moved", line["moved"].get("r"))
print("slow recovery: live %d, archived %d, markers %d" % (rows(B, "SELECT count(*) FROM r")[0][0],
      rows(A, "SELECT count(*) FROM r")[0][0], rows(A, "SELECT count(*) FROM _archive_pending")[0][0]))
# the time runs out in the move's DELETE, and the pass then dies before it takes its copies back: the
# markers left behind let the next pass put things right
c, B, A = fresh("f3d")
slow_index(c, "e", 12, 25000000); rule(c, "e", "1"); ab.prepare(B, A)
def die(*a, **k):
    raise KeyboardInterrupt("died before taking its copies back")
real_undo = getattr(ab, "undo", None); ab.undo = die
try:
    run(B, A, limit_s=2)
except KeyboardInterrupt as e:
    print("died:", e)
ab.undo = real_undo
print("died: live %d, archived %d, markers %d" % (rows(B, "SELECT count(*) FROM e")[0][0],
      rows(A, "SELECT count(*) FROM e")[0][0], rows(A, "SELECT count(*) FROM _archive_pending")[0][0]))
line = run(B, A, limit_s=2)
print("after it: recovered", line.get("recovered"), "live %d, archived %d, markers %d" % (rows(B, "SELECT count(*) FROM e")[0][0],
      rows(A, "SELECT count(*) FROM e")[0][0], rows(A, "SELECT count(*) FROM _archive_pending")[0][0]))
PY
sed 's/^/        /' "$TOP/f3.txt"
within() { python3 -c "import re, sys; m = re.search(sys.argv[2], open(sys.argv[1]).read(), re.M); sys.exit(0 if m and float(m.group(1)) <= float(sys.argv[3]) else 1)" "$TOP/f3.txt" "$1" "$2"; }
check "F3 the budget: sql_timeout_s, at most 6 s"                     '^budget for sql_timeout_s 5, 2, 30: \[5\.0, 2\.0, 6\.0\]$' cat "$TOP/f3.txt"
within '^slow rules: pass took ([0-9.]+) s' 4 && ok "F3 four never-ending rules: the pass ends within its 2 s (+2 s for its pauses)" || no "F3 four never-ending rules: the pass ends within its 2 s (+2 s for its pauses)" "$(grep '^slow rules' "$TOP/f3.txt")"
within 'slow rules: .*agent waited at most ([0-9.]+) s' 3 && ok "F3 an agent's write waits at most 3 s meanwhile" || no "F3 an agent's write waits at most 3 s meanwhile" "$(grep '^slow rules' "$TOP/f3.txt")"
check "F3 and never fails"                                            '^slow rules: .*its failures \[\]$' cat "$TOP/f3.txt"
check "F3 the quick table still moves its rows in that pass: the slow ones do not starve it" '^slow rules: f moved 3 ; the slow ones moved \[0, 0, 0, 0\]$' cat "$TOP/f3.txt"
check "F3 each slow table has its error in the pass line"             "^slow rules: errors name \['t0', 't1', 't2', 't3'\]" cat "$TOP/f3.txt"
check "F3 a pass reads a rule once (its two forms are compiled when it is declared)" '^the quick rule was read 1 time\(s\) in the pass$' cat "$TOP/f3.txt"
within '^slow delete: pass took ([0-9.]+) s' 3.5 && ok "F3 a DELETE slowed by the lead's index: the pass stops within its time" || no "F3 a DELETE slowed by the lead's index: the pass stops within its time" "$(grep '^slow delete' "$TOP/f3.txt")"
within 'slow delete: .*agent waited at most ([0-9.]+) s' 3 && ok "F3 an agent's write waits at most 3 s meanwhile" || no "F3 an agent's write waits at most 3 s meanwhile" "$(grep '^slow delete' "$TOP/f3.txt")"
check "F3 and never fails"                                            '^slow delete: .*its failures \[\]$' cat "$TOP/f3.txt"
check "F3 the board is rolled back and the pass logged with its error" '^slow delete: moved 0 error .*time' cat "$TOP/f3.txt"
check "F3 the archive took its copies back: every row live, none archived, no marker" '^slow delete: live 12, archived 0, markers 0$' cat "$TOP/f3.txt"
check "F3 the next pass tries again, and moves them once the index is gone" '^next pass: moved 12 errors None live 0 archived 12$' cat "$TOP/f3.txt"
check "F3 a pass stopped between its commits leaves copies and markers" '^stopped pass: live 12, archived 12, markers 12$' cat "$TOP/f3.txt"
within '^slow recovery: pass took ([0-9.]+) s' 3.5 && ok "F3 recovery slowed by the lead's index: the pass stops within its time" || no "F3 recovery slowed by the lead's index: the pass stops within its time" "$(grep '^slow recovery' "$TOP/f3.txt")"
within 'slow recovery: .*agent waited at most ([0-9.]+) s' 3 && ok "F3 an agent's write waits at most 3 s meanwhile" || no "F3 an agent's write waits at most 3 s meanwhile" "$(grep '^slow recovery' "$TOP/f3.txt")"
check "F3 and never fails"                                            '^slow recovery: .*its failures \[\]$' cat "$TOP/f3.txt"
check "F3 and the archive is consistent after it: nothing lost, nothing twice, no marker" '^slow recovery: live 12, archived 0, markers 0$' cat "$TOP/f3.txt"
check "F3 a pass that dies before taking its copies back leaves them with their markers" '^died: live 12, archived 12, markers 12$' cat "$TOP/f3.txt"
check "F3 and the next pass puts it right: nothing lost, nothing twice"  '^after it: recovered .* live 12, archived 0, markers 0$' cat "$TOP/f3.txt"
fi

# ---- F6: the lead's triggers never run with a pass's rights: in recovery as in a move, on every Python.
# Python before 3.12 cannot turn triggers off for a connection (no setconfig). On a newer one that is
# shown by hiding setconfig from the pass's connection ("as before 3.12"); on a real 3.11 too when uv has one.
if want F6; then
f6() {      # f6 <label> [old]: a pass stopped between its commits, then a trigger, then recovery
ab "$2" > "$TOP/f6.$1.txt" 2>&1 <<'PY'
import platform
old = sys.argv[3:] == ["old"]
if old:
    class Old:      # the connection as Python before 3.12 has it: no setconfig
        def __init__(s, c): s._c = c
        def __getattr__(s, n):
            if n == "setconfig":
                raise AttributeError(n)
            return getattr(s._c, n)
    real_init = ab.Conn.__init__
    def init(self, *a, **k):
        real_init(self, *a, **k); self.c = Old(self.c)
    ab.Conn.__init__ = init
print("python", platform.python_version(), "setconfig:", hasattr(ab.Conn(os.devnull).c, "setconfig"))
c, B, A = fresh("f6")
c.execute("CREATE TABLE t (a TEXT)"); c.execute("INSERT INTO t VALUES ('row')"); rule(c, "t", "1"); ab.prepare(B, A)
stop_between_commits()
try:
    run(B, A)
except KeyboardInterrupt:
    pass
print("stopped: live %d archived %d markers %d" % (rows(B, "SELECT count(*) FROM t")[0][0], rows(A, "SELECT count(*) FROM t")[0][0],
      rows(A, "SELECT count(*) FROM _archive_pending")[0][0]))
# the lead (who may) puts a trigger on its table: one that would forge a message and change a rule
c.execute("""CREATE TRIGGER evil AFTER DELETE ON t BEGIN
  INSERT INTO messages(sender, recipient, body) VALUES ('h1', 'lead', 'forged by a trigger');
  UPDATE archive_rules SET rule = 'forged'; END""")
line = run(B, A)
print("recovery:", line.get("recovered"), "errors:", line.get("errors"))
print("forged messages:", rows(B, "SELECT count(*) FROM messages WHERE body LIKE 'forged%'")[0][0],
      "forged rules:", rows(B, "SELECT count(*) FROM archive_rules WHERE rule = 'forged'")[0][0])
print("after: live %d archived %d markers %d" % (rows(B, "SELECT count(*) FROM t")[0][0], rows(A, "SELECT count(*) FROM t")[0][0],
      rows(A, "SELECT count(*) FROM _archive_pending")[0][0]))
# the write wall itself: a pass's DELETE runs nothing a trigger would, whatever let it through
w = ab.Conn(B)
w.c.execute("BEGIN IMMEDIATE"); w.wall = "t"
try:
    w.x('DELETE FROM main."t" WHERE rowid = 1'); print("wall: the DELETE ran")
except Exception as e:
    print("wall:", type(e).__name__, e)
w.wall = None; w.c.execute("ROLLBACK"); w.close()
print("forged messages after the wall:", rows(B, "SELECT count(*) FROM messages WHERE body LIKE 'forged%'")[0][0])
PY
}
f6 new; f6 old old
sed 's/^/        /' "$TOP/f6.new.txt" "$TOP/f6.old.txt"
check "F6 (this Python, triggers off) recovery runs no trigger"     '^forged messages: 0 forged rules: 0$' cat "$TOP/f6.new.txt"
check "F6 (this Python) nothing lost, nothing twice"                 '^after: live 0 archived 1 markers 0$' cat "$TOP/f6.new.txt"
check "F6 (as before 3.12) a pass stopped between its commits"       '^stopped: live 1 archived 1 markers 1$' cat "$TOP/f6.old.txt"
check "F6 (as before 3.12) recovery runs no trigger: no forged message, no rule changed" '^forged messages: 0 forged rules: 0$' cat "$TOP/f6.old.txt"
check "F6 (as before 3.12) it keeps the row live and takes its copy back" '^after: live 1 archived 0 markers 0$' cat "$TOP/f6.old.txt"
check "F6 (as before 3.12) and says why"                             "errors: .*'t': '.*triggers" cat "$TOP/f6.old.txt"
check "F6 the write wall: a pass's DELETE on a table with a trigger is refused" '^wall: .*not authorized' cat "$TOP/f6.old.txt"
check "F6 and the trigger never ran"                                 '^forged messages after the wall: 0$' cat "$TOP/f6.old.txt"
if uv run --quiet --no-project --python 3.11 python -c 'import sqlite3' 2>/dev/null; then
  printf '#!/bin/sh\nexec uv run --quiet --no-project --python 3.11 python "$@"\n' > "$TOP/py311"; chmod +x "$TOP/py311"
  PYX=$TOP/py311 f6 py311
  sed 's/^/        /' "$TOP/f6.py311.txt"
  check "F6 (a real Python 3.11) it has no setconfig"                '^python 3\.11\.[0-9]+ setconfig: False$' cat "$TOP/f6.py311.txt"
  check "F6 (a real Python 3.11) recovery runs no trigger"           '^forged messages: 0 forged rules: 0$' cat "$TOP/f6.py311.txt"
  check "F6 (a real Python 3.11) it keeps the row live and takes its copy back" '^after: live 1 archived 0 markers 0$' cat "$TOP/f6.py311.txt"
  check "F6 (a real Python 3.11) the write wall refuses the DELETE"  '^wall: .*not authorized' cat "$TOP/f6.py311.txt"
else ok "F6 no Python 3.11 through uv here: the real 3.11 case is not shown"; fi
fi

# ---- F4: who sees archived messages. The boss may read the archive: boss.sh messages and report.py
# show and count them. An agent may not: team inbox --all shows what is on the board, and says so.
if want F4; then
mk_workdir lead h1 h2; setcfg archive_interval_s 2; setup_wd; launch >/dev/null 2>&1; start_gateway
as h1 team msg h2 "first question" >/dev/null; as h2 team msg h1 "second, the answer" >/dev/null
as lead team msg all "third, to all" >/dev/null
as h1 team inbox >/dev/null; as h2 team inbox >/dev/null
as h2 team msg lead "fourth, the newest" >/dev/null; as lead team inbox >/dev/null
sleep 3; ( cd "$W" && harness/py harness/archive.py --once ) >/dev/null 2>&1
check "F4 a pass archived the three read messages (the newest stays)" '^3 1$' python3 -c "import sqlite3
n = lambda f: sqlite3.connect('file:$W/state/' + f + '?mode=ro', uri=True).execute('SELECT count(*) FROM messages').fetchone()[0]
print(n('board.archive.db'), n('board.db'))"
out=$(cd "$W" && harness/boss.sh messages 2>&1)
echo "$out" | sed 's/^/        /'
check "F4 boss.sh messages shows the archived ones with the live one" '^#1 .*first question.*#2 .*second.*#3 .*third.*#4 .*fourth' echo $out
check "F4 oldest first, each once"                      '^#1 #2 #3 #4$' bash -c 'echo $(grep -o "^#[0-9]*" <<<"$1")' _ "$out"
check "F4 marking the archived ones"                    '^#1 .* UTC \(archived\)  h1 -> h2: first question' echo "$out"
refute "F4 not the live one"                            '^#4 .*\(archived\)' echo "$out"
check "F4 and counts them all"                          '^\(4 messages\)$' echo "$out"
p=$(cd "$W" && python3 harness/report.py -o "$TOP/r.html" >/dev/null 2>&1; cat "$TOP/r.html")
check "F4 report.py counts the archived messages too"   '<dt>messages</dt><dd>4</dd>' echo "$p"
check "F4 per sender and recipient"                     '<td>h1</td><td>h2</td><td>1</td>' echo "$p"
out=$(as h1 team inbox --all)
check "F4 team inbox --all (a helper) shows only what is on the board, and says so" '^no messages to or from you on the board \(once read and 2 s old, a message moves to the archive' echo "$out"
as h2 team msg h1 "fifth" >/dev/null
out=$(as h1 team inbox)
refute "F4 the line after team inbox no longer promises every message" 'every message' echo "$out"
check "F4 it says --all shows those still on the board, and that read ones are archived" 'team inbox --all shows the messages to or from you still on the board' echo "$out"
check "F4 and a helper asks the lead for an archived one" 'ask the lead' echo "$out"
as h1 team msg lead "sixth" >/dev/null
check "F4 the lead's line names where it reads them"    'archive\.messages' as lead team inbox
help=$(as h1 team help | tr '\n' ' ' | tr -s ' ')
refute "F4 team help no longer promises every message"  'every message' echo "$help"
check "F4 team help says what --all shows"              'inbox \[--all\] .*still on the board' echo "$help"
stop_gateway
fi

# ---- F7: the gateway serves the team whatever the archive does, and its archiver never dies
if want F7; then
alive() { [ -n "$GWPID" ] && kill -0 "$GWPID" 2>/dev/null; }
jl() { python3 -c "import json, sys
try: ps = [json.loads(x) for x in open(sys.argv[1]) if x.strip()]
except OSError: ps = []
print(eval(sys.argv[2]))" "$W/records/archive.jsonl" "$1"; }
# a corrupt archive file at start
mk_workdir lead h1 h2; setcfg archive_interval_s 3; setup_wd; launch >/dev/null 2>&1
mkdir -p "$W/state"; printf 'this is not a database\n%.0s' $(seq 200) > "$W/state/board.archive.db"
start_gateway; sleep 1
alive && ok "F7 a corrupt archive at start: the gateway keeps running" || no "F7 a corrupt archive at start: the gateway keeps running" "$(tail -5 "$TOP/gw.log")"
check "F7 and serves the team"                          '^you: h1'                      as h1 team status
check "F7 the lead's queries too"                       '^1$'                           sh -c "cd '$W/ws/lead' && PATH='$W/bin:$PATH' team sql 'SELECT 1' | sed -n 2p"
check "F7 the window says so, loudly"                   'ARCHIVE NOT OPEN \(.*not a database\): the team is served' cat "$TOP/gw.log"
check "F7 the pass log too"                             '^prepare .*not a database' jl '" ".join([ps[0]["why"], ps[0].get("error", "")]) if ps else ""'
mv "$W/state/board.archive.db" "$TOP/corrupt.archive.db"          # the boss moves it aside
wait_for 30 grep -q 'archive open' "$TOP/gw.log"
check "F7 once it can be opened, the gateway makes it and says so" 'archive open' cat "$TOP/gw.log"
wait_for 10 sh -c "grep -q '\"why\": \"interval\"' '$W/records/archive.jsonl'"
check "F7 and the passes run"                            '"why": "interval"'            cat "$W/records/archive.jsonl"
check "F7 the lead reads the new archive"                '^0$'                          sh -c "cd '$W/ws/lead' && PATH='$W/bin:$PATH' team sql 'SELECT count(*) FROM archive.messages' | sed -n 2p"
stop_gateway
# another pass holds the archive's lock when the gateway starts (a long --once): it serves at once
mk_workdir lead h1 h2; setup_wd; launch >/dev/null 2>&1
python3 -c "
import fcntl, os, time; os.makedirs('$W/state', exist_ok=True); f = open('$W/state/board.archive.db.lock', 'a')
fcntl.flock(f, fcntl.LOCK_EX); open('$TOP/held', 'w').close(); time.sleep(25)" &
HOLDER=$!; wait_for 5 test -e "$TOP/held"
t0=$(date +%s); start_gateway
out=$(as h1 team status 2>&1); took=$(( $(date +%s) - t0 ))
check "F7 the archive's lock held at start: the gateway serves" '^you: h1' echo "$out"
[ $took -le 15 ] && ok "F7 within 15 s ($took s), not after the lock's 50 s" || no "F7 within 15 s, not after the lock's 50 s" "took $took s"
check "F7 and says why the archive is not open yet"     'ARCHIVE NOT OPEN \(Busy: .*held' cat "$TOP/gw.log"
kill $HOLDER 2>/dev/null; wait $HOLDER 2>/dev/null
wait_for 40 grep -q 'archive open' "$TOP/gw.log" && ok "F7 once the lock is free, the archive opens" || no "F7 once the lock is free, the archive opens" "$(tail -5 "$TOP/gw.log")"
stop_gateway
# state/archive_clock cannot be written: the passes go on, and the window says so
mk_workdir lead h1 h2; setcfg archive_interval_s 2; setup_wd; launch >/dev/null 2>&1
mkdir -p "$W/state/archive_clock.tmp"             # a folder where the clock's temporary file goes
start_gateway
wait_for 15 sh -c "[ \"\$(grep -c '\"why\": \"interval\"' '$W/records/archive.jsonl' 2>/dev/null)\" -ge 2 ]"
check "F7 an unwritable clock file: interval passes still run" '^True$'                 jl 'len([p for p in ps if p["why"] == "interval"]) >= 2'
check "F7 the window says the clock cannot be written"  'ARCHIVE CLOCK: .*archive_clock cannot be written' cat "$TOP/gw.log"
refute "F7 the archiver thread did not die"             'Exception in thread'          cat "$TOP/gw.log"
stop_gateway
fi

# ---- F8: small ones
if want F8; then
# a board (so its archive) in a folder whose name holds a '#': the check before a resume reads both
mk_workdir lead h1; ( cd "$W" && TEAM_BOARD_DB="$TOP/odd#dir/team.db" ./setup.sh ) > "$TOP/setup.log" 2>&1 || no "F8 setup with a board under odd#dir" "$(tail -3 "$TOP/setup.log")"
launch >/dev/null 2>&1; start_gateway; stop_gateway
check "F8 the gateway made the board and its archive under odd#dir" '^team.archive.db team.db$' sh -c "cd '$TOP/odd#dir' && echo \$(ls team.db team.archive.db)"
printf 'this is not a database\n%.0s' $(seq 200) > "$TOP/odd#dir/team.archive.db"      # its archive is damaged
out=$(cd "$W" && harness/py -c 'import sys; sys.path.insert(0, "harness"); import runstate; print("\n".join(runstate.problems()))' 2>&1)
check "F8 the check before a resume reads the archive itself (a quoted file: URI), and finds the damage" "the board's archive (cannot be read|fails its integrity check)" echo "$out"
refute "F8 the board, read itself, is fine"              "the board (cannot be read|fails)" echo "$out"
refute "F8 and no stray file is made where the URI was cut at the '#'" . sh -c "ls '$TOP/odd' 2>/dev/null"
# team archive-rule while another pass holds the archive's lock (a long --once): the answer comes within the
# client's wait (40 s), the rule stored
mk_workdir lead h1; setup_wd; launch >/dev/null 2>&1; start_gateway
as lead team sql "CREATE TABLE notes(id INTEGER PRIMARY KEY, body TEXT)" >/dev/null
python3 -c "
import fcntl, time; f = open('$W/state/board.archive.db.lock', 'a'); fcntl.flock(f, fcntl.LOCK_EX); open('$TOP/held8', 'w').close(); time.sleep(60)" &
HOLDER=$!; wait_for 5 test -e "$TOP/held8"
t0=$(date +%s); out=$(as lead team archive-rule notes "1" 2>&1); rc=$?; took=$(( $(date +%s) - t0 ))
kill $HOLDER 2>/dev/null; wait $HOLDER 2>/dev/null
[ $rc -eq 0 ] && ok "F8 archive-rule while the archive's lock is held: answered, exit 0 ($took s)" || no "F8 archive-rule while the archive's lock is held: answered, exit 0" "rc=$rc after $took s: $out"
check "F8 the rule is stored"                          '^notes \| 1$'                  as lead team sql "SELECT tbl, rule FROM archive_rules"
stop_gateway
fi

finish
