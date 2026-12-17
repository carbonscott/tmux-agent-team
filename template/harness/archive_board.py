"""The board's archive: passes that move old rows off the board into a second SQLite file beside it
(conf.archive_of), so that a run of one or two weeks does not grow its board without end. Nothing is
ever deleted: a row leaves the board only by moving into the archive.

What a pass moves:
 - for each rule the lead declared (`team archive-rule <table> "<SQL condition>"`, kept in the board's
   table archive_rules, which only the gateway writes): exactly the live rows that condition matches at
   that moment, with nothing added (no age, no cap);
 - messages already read by their recipient (id at most its read pointer in message_reads; for 'all',
   at most the smallest pointer over every agent in config.json "agents", the sender included, a missing
   pointer counting as 0), older than archive_interval_s, and never the newest message: messages.id has
   no AUTOINCREMENT, so a new message takes max(id) + 1, and while the newest stays no id is used twice.

The gateway runs a pass every archive_interval_s on a fixed cadence (state/archive_clock keeps the last
slot, so a restart keeps it), and when the board's live data, (page_count - freelist_count) x page_size,
passes archive_size_bytes. Each pass appends one line to records/archive.jsonl: {"ts", "why", "used_bytes"
(before the pass), "limit", "moved": {table: rows}, "after_bytes", "held_ms" (how long it held the board's
write lock, in all), "ms"}, with "errors" when a table moved nothing for a reason (its rule failed, or ran
out of time), "recovered" when it put right a pass that stopped part way, and "error" when it could not.

Time. A pass may hold the board's write lock for budget_of(sql_timeout_s) seconds in all: sql_timeout_s
(what one `team sql` request may hold it, 5 s by default), never more than 6 s, as agents wait 8 s for
the lock (their busy timeout). It takes the lock once per table (messages first, then the rules' tables
in an order that turns by one each pass), each time for an equal share of the time left, what a table
leaves unused going to the tables after it, and frees it for GAP_S between two. Everything it runs while
it holds the lock, the rule, the copies, the DELETE (which runs the lead's expression indexes) and a
recovery, is stopped at the deadline (a progress handler every TICK SQLite steps, and a look at the
clock between rows): that table's transaction rolls back, its copies are taken back out of the archive,
the pass line says so under "errors", and the next pass tries again. A table whose rule is too slow is
stopped at its share and never starves the others; one that needs more than its share gets the others'
unused time when its turn puts it last.

No loss, also on a crash. Each table's move copies the rows into the archive and commits there first,
with a marker per row in _archive_pending (the move's number, the row's key and a digest of its values);
then deletes them from the board and commits, setting the board's user_version to the move's number in
that same commit; then clears the markers. A move that ends without the board's commit (out of time, an
error) takes its copies back out of the archive at once (settle). Where a crash leaves things, and what
the next pass does first, in a transaction of its own (the gateway runs one at start, before it serves
anyone):
 - before the archive's commit: nothing changed anywhere (both transactions roll back);
 - after the archive's commit, before the board's: the archive holds copies and markers of move n, the
   board's user_version is below n and the rows are still live. For each marker: a row still identical
   on the board is deleted now (the move is finished); a row changed since keeps its live version and its
   copy is dropped from the archive (the live row is judged again); a row gone since keeps its copy. When
   finishing runs out of time (half the budget), the identical rows' copies are taken back instead;
 - after the board's commit, before the markers are cleared: user_version is n or more, so the moves are
   done and only the markers are cleared.
Two passes never run at once: each holds a lock on <archive>.lock.

The archive's tables are named like the board's (messages included) and have the board table's columns,
with no declared type, so no type affinity (a value is stored exactly as the board held it, also after
the lead made its table again with other types), and no constraint (no PRIMARY KEY or UNIQUE: the lead's
tables may reuse rowids), plus archived_at (Unix time of the move) unless the board's table has a column of that
name. A column the board's table gains later is added. Rows are inserted with explicit column lists.
The archive names one of its copies by its rowid, under one of SQLite's names for it (rowid, _rowid_,
oid) that no column of the archive's table takes: a column named rowid takes that name, and would
name another copy. A table whose columns take all three is not archived (team archive-rule refuses
it, and a pass says why).

A rule is checked before it is stored (check_rule): one SQL condition on its table, compiled as
`SELECT count(*) FROM "<table>" WHERE <rule>` and as `... WHERE (<rule>)`, one statement each, within
sql_timeout_s each. A pass reads it once, as `SELECT <key>, * FROM "<table>" WHERE (<rule>)` (its text
does not change: only the gateway writes archive_rules). Both under an authorizer that allows reading the
board and calling ordinary functions and nothing else. The lead's triggers do not fire on a move (Python 3.12+ turns them off
for the pass's connection; where that cannot be done, a table that has triggers is not archived, and a
recovery takes such a table's copies back rather than finish its moves). Behind that, a write wall: the
pass's DELETE runs under an authorizer that allows the statement's own delete on its own table, its reads
and ordinary functions, and nothing that comes from a trigger.

  archive_board.py --once         one pass (harness/archive.py --once runs this): on the files that
                                  TEAM_BOARD_DB and TEAM_ARCHIVE_DB name when they are set, else on the
                                  run's own; logged in records/archive.jsonl ("why": "once") only when it
                                  ran on the run's own files, and always printed on stdout
  archive_board.py show ["<SQL>"] boss.sh archive: a summary (passes, rows per archived table, the rules),
                                  or one read-only query on the archive
"""
import fcntl
import hashlib
import json
import os
import re
import sqlite3
import sys
import time
import unicodedata
import urllib.parse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import conf  # noqa: E402

A = sqlite3
STAMP = "archived_at"
PENDING = "_archive_pending"
OWN = ("messages", "message_reads", "journey", "archive_rules")     # the gateway's tables: never a rule's
RULES_COLS = ["tbl", "rule", "ts"]            # the board's archive_rules, as gateway.py makes it
RULE_MAX = 2000
# A rule must compile, and count, in both forms: the judge's own (no parentheses) and one where a comment
# or a stray parenthesis in the rule would show; the parenthesized form first.
FORMS = ('SELECT count(*) FROM "%s" WHERE (%s)', 'SELECT count(*) FROM "%s" WHERE %s')
SIZE_WAIT_S = 60        # a board that stays over its size limit: a size pass again only after this long ...
SIZE_GROW = 8           # ... and once its live data grew by limit / SIZE_GROW since the last size pass
RECURSIVE = getattr(A, "SQLITE_RECURSIVE", 33)
HIDDEN = {"Cc", "Cf", "Zl", "Zp", "Cs", "Co", "Cn"}
ROWID_NAMES = ("rowid", "_rowid_", "oid")    # SQLite's names for a row's id; a column of that name takes it


class Busy(Exception):
    """Another pass holds the archive's lock."""


def q(name):
    return name.replace('"', '""')


def uri(path, ro=False):
    return "file:%s%s" % (urllib.parse.quote(os.path.abspath(path)), "?mode=ro" if ro else "")


def live_bytes(c, schema="main"):
    """The board's live data: (page_count - freelist_count) x page_size. A file does not shrink."""
    n, free, size = (c.execute("PRAGMA %s.%s" % (schema, p)).fetchone()[0]
                     for p in ("page_count", "freelist_count", "page_size"))
    return (n - free) * size


def columns(c, tbl, schema="main"):
    """[(name, declared type)] of a table as SELECT * gives them (generated columns included), [] when there
    is none."""
    return [(r[1], r[2] or "") for r in c.execute('PRAGMA %s.table_xinfo("%s")' % (schema, q(tbl))) if r[6] != 1]


def free_alias(names):
    """The first of SQLite's names for the rowid that no column in names takes (any case), or None."""
    low = {n.lower() for n in names}
    return next((x for x in ROWID_NAMES if x not in low), None)


def no_alias(tbl):
    return ("%s has columns named rowid, _rowid_ and oid, all three of SQLite's names for a row's id: its archive "
            "could not name its copies one by one. Rename one of them (ALTER TABLE \"%s\" RENAME COLUMN oid TO ...)"
            % (tbl, tbl))


def archive_rowid(a, tbl):
    """How the archive names one copy in its table tbl: a name for the rowid that none of the table's columns
    takes (a column named rowid takes that name). ensure_table never leaves a table without one."""
    x = free_alias(n for n, _ in columns(a, tbl))
    if x is None:
        raise A.Error(no_alias(tbl))
    return x


def row_key(c, tbl):
    """How one row of tbl is named: a list of expressions. The rowid, under a name no column takes, or
    for a WITHOUT ROWID table its primary key's columns. None when neither works."""
    info = c.execute('PRAGMA main.table_info("%s")' % q(tbl)).fetchall()
    names = {r[1].lower() for r in info}
    for alias in ("rowid", "_rowid_", "oid"):
        if alias in names:
            continue
        try:
            c.execute('SELECT %s FROM main."%s" LIMIT 0' % (alias, q(tbl))).fetchall()
            return [alias]
        except A.Error:
            break       # no rowid at all: a WITHOUT ROWID table
    pk = [r[1] for r in sorted(info, key=lambda r: r[5]) if r[5] > 0]
    return ['"%s"' % q(n) for n in pk] or None


def enc(v):
    return {"x": v.hex()} if isinstance(v, bytes) else v


def dec(v):
    return bytes.fromhex(v["x"]) if isinstance(v, dict) else v


def digest(row):
    return hashlib.sha256(repr([(type(v).__name__, v) for v in row]).encode()).hexdigest()[:32]


def one_statement(s):
    """True when s is one SQL statement (a ; inside a string or a comment does not count)."""
    out, buf = 0, ""
    for part in s.split(";"):
        buf += part + ";"
        if A.complete_statement(buf):
            out += 1 if buf.strip(" ;\n\t") else 0
            buf = ""
    return out + (1 if buf.strip(" ;\n\t") else 0) == 1


class OutOfTime(Exception):
    """A pass's time ran out while it held the board's write lock."""


class Conn:
    """A connection whose authorizer lets the harness's own statements through and holds a rule's to
    reading the board and calling ordinary functions (reader). It looks at the time every `tick` SQLite
    steps: past its deadline (a pass's, or a rule's own limit at check_rule) what runs stops."""

    def __init__(self, path, timeout=30, ro=False, tick=10000):
        self.reading, self.deadline, self.wall = False, 0.0, None
        self.c = A.connect(uri(path, ro), uri=True, timeout=timeout, isolation_level=None)
        self.c.execute("PRAGMA busy_timeout = %d" % (timeout * 1000))
        self.c.set_authorizer(self.authorize)
        self.c.set_progress_handler(self.late, tick)

    def late(self):
        return 1 if self.deadline and time.time() > self.deadline else 0

    def check(self):
        """Between two statements of a pass: OutOfTime once its deadline has passed."""
        if self.late():
            raise OutOfTime()

    def authorize(self, action, a1, a2, db, src):
        if self.wall is not None:
            # A pass's own DELETE on the table self.wall: what the statement itself does, and nothing that a
            # trigger (src names it) would do, whatever Python this is and whatever let the trigger through.
            if src is not None:
                return A.SQLITE_DENY
            if action == A.SQLITE_DELETE:
                return A.SQLITE_OK if str(a1).lower() == self.wall.lower() and db == "main" else A.SQLITE_DENY
            if action == A.SQLITE_SELECT or (action == A.SQLITE_READ and db == "main"):
                return A.SQLITE_OK
            if action == A.SQLITE_FUNCTION and str(a2).lower() != "load_extension":
                return A.SQLITE_OK
            return A.SQLITE_DENY
        if not self.reading:
            return A.SQLITE_OK
        # READ names the database "main", or none at all (a CTE, or count(*) of a whole table): this
        # connection has nothing else attached
        if action in (A.SQLITE_SELECT, RECURSIVE) or (action == A.SQLITE_READ and db in ("main", None)):
            return A.SQLITE_OK
        if action == A.SQLITE_FUNCTION and str(a2).lower() != "load_extension":
            return A.SQLITE_OK
        return A.SQLITE_DENY

    def read(self, sql, params=(), limit_s=None):
        """Rows of one statement a rule is part of, as a reader: within limit_s seconds (check_rule), or
        else within the pass's own deadline (OutOfTime when that one ends it)."""
        if not one_statement(sql):
            raise A.Error("the rule must be one SQL condition, not several statements")
        outer = self.deadline
        if limit_s is not None:
            self.deadline = min(outer, time.time() + limit_s) if outer else time.time() + limit_s
        self.reading = True
        try:
            return self.c.execute(sql, params).fetchall()
        except A.OperationalError as e:
            if "interrupted" in str(e):
                if limit_s is None or (outer and outer <= self.deadline):
                    raise OutOfTime()
                raise A.Error("the rule took more than %g s" % limit_s)
            if "not authorized" in str(e) or "prohibited" in str(e):
                raise A.Error("a rule may only read the board and call ordinary functions (%s)" % e)
            raise
        except A.Warning as e:      # Python before 3.12: "You can only execute one statement at a time."
            raise A.Error(str(e))
        except A.ProgrammingError as e:
            raise A.Error(str(e))
        finally:
            self.reading, self.deadline = False, outer

    def x(self, sql, params=()):
        try:
            return self.c.execute(sql, params)
        except A.OperationalError as e:
            if "interrupted" in str(e) and self.deadline:
                raise OutOfTime() from e
            raise

    def delete(self, tbl, where, key):
        """A pass's DELETE of one row of its table tbl, behind the write wall (authorize)."""
        self.wall = tbl
        try:
            return self.x('DELETE FROM main."%s" WHERE %s' % (q(tbl), where), key)
        except A.DatabaseError as e:
            if "not authorized" in str(e) or "prohibited" in str(e):
                raise A.Error("%s: its DELETE would run a trigger, and a move runs nothing but its own DELETE (%s)"
                              % (tbl, e))
            raise
        finally:
            self.wall = None

    def close(self):
        self.c.close()


def fires(b, tbl):
    """True when the lead's triggers on tbl would fire on a DELETE by b: Python before 3.12 cannot turn
    them off for the pass's connection (sqlite3.Connection.setconfig)."""
    return not hasattr(b.c, "setconfig") and b.x("SELECT 1 FROM main.sqlite_master WHERE type = 'trigger' AND "
                                                  "lower(tbl_name) = lower(?)", (tbl,)).fetchone() is not None


TRIGGERS = ("%s has triggers, and this Python (before 3.12) cannot keep them from firing on a move: drop them "
            "or archive it by hand")


# ------------------------------------------------------------------ rules
def plain_table(c, tbl):
    """(the table's own name, None) for a table of the board a rule may name, or (None, why not)."""
    rows = c.execute("SELECT name, sql FROM main.sqlite_master WHERE type = 'table' AND lower(name) = lower(?)",
                     (tbl,)).fetchall()
    if not rows:
        return None, "there is no table %r on the board" % tbl
    name, sql = rows[0]
    if name.lower() in OWN or name.lower().startswith(("sqlite_", "_archive")):
        return None, ("%s is the gateway's own table: its rows are not archived by a rule (messages are "
                      "archived by themselves once read)" % name if name.lower() in OWN else
                      "%s is not one of your tables" % name)
    if re.match(r"\s*CREATE\s+VIRTUAL\b", sql or "", re.I):
        return None, "%s is a virtual table: only a plain table can be archived" % name
    if '"' in name:
        return None, "the name %s holds a double quote: rename the table first" % name
    return name, None


def check_rule(board, tbl, rule, limit_s=5.0):
    """Check a rule before it is stored: (0, its table's own name, the rows it matches now) or (code, None,
    why it is refused). Read-only, on a connection of its own."""
    if not isinstance(rule, str) or not rule.strip():
        return 2, None, "the rule is empty: give an SQL condition on the table's columns, e.g. \"status = 'done'\""
    rule = rule.strip()
    if len(rule) > RULE_MAX:
        return 2, None, "the rule is %d characters long; at most %d" % (len(rule), RULE_MAX)
    bad = next((ch for ch in rule if ch not in "\n\t" and unicodedata.category(ch) in HIDDEN), None)
    if bad:
        return 2, None, "the rule holds a control or format character (U+%04X)" % ord(bad)
    c = Conn(board, timeout=10)
    try:
        c.x("PRAGMA query_only = ON")
        name, why = plain_table(c.c, tbl)
        if why:
            return 2, None, why
        if free_alias(n for n, _ in columns(c.c, name)) is None:
            return 2, None, no_alias(name)
        if row_key(c.c, name) is None:
            return 2, None, "%s has no rowid and no primary key: its rows cannot be named one by one" % name
        n = []
        for form in FORMS:
            try:
                n += [r[0] for r in c.read(form % (q(name), rule), limit_s=limit_s)]     # at declaration only
            except A.Error as e:
                return 2, None, "the rule does not run as `%s`: %s" % (form % (name, rule), e)
        if len(n) != 2:     # a clause after the condition (LIMIT 0) leaves no count
            return 2, None, "the rule must be one SQL condition, with nothing after it"
        return 0, name, n[0]
    finally:
        c.close()


def rules_of(c):
    """{table: rule} from the board's archive_rules ({} when the table is not there yet)."""
    try:
        return dict(c.execute("SELECT tbl, rule FROM main.archive_rules ORDER BY tbl").fetchall())
    except A.Error:
        return {}


# ------------------------------------------------------------------ the archive file
def ensure_table(a, tbl, cols):
    """The archive's table for a board table: made with the board's columns when missing, and given any
    column the board's table gained since. No constraint of any kind, and no declared type: a column without
    one has no type affinity, so a value is stored exactly as it is given (the board's table may be made
    again with other types; a type the archive took from its first version would change the values)."""
    have = {n.lower() for n, _ in columns(a, tbl)}
    if free_alias(have | {n for n, _ in cols}) is None:
        raise A.Error(no_alias(tbl))
    if not have:
        defs = ['"%s"' % q(n) for n, _ in cols]
        if STAMP not in {n.lower() for n, _ in cols}:
            defs.append('"%s"' % STAMP)
        a.execute('CREATE TABLE "%s" (%s)' % (q(tbl), ", ".join(defs)))
        return
    for n, _ in cols:
        if n.lower() not in have:
            a.execute('ALTER TABLE "%s" ADD COLUMN "%s"' % (q(tbl), q(n)))


def open_archive(path):
    """The archive's connection: the file made if missing, in WAL mode (a reader never stops a pass), with
    its table of markers."""
    a = Conn(path)
    a.x("PRAGMA journal_mode = WAL")
    a.x("CREATE TABLE IF NOT EXISTS %s (pass INTEGER NOT NULL, tbl TEXT NOT NULL, key TEXT NOT NULL, "
        "digest TEXT NOT NULL, arowid INTEGER NOT NULL)" % PENDING)
    return a


def prepare(board, archive, lock_wait=50):
    """At the gateway's start: the archive file and its tables (messages, and one per rule), so that the
    lead's connection can attach it at once. Raises Busy when another pass holds the archive's lock past
    lock_wait seconds, sqlite3.Error when the file cannot be opened as a database."""
    f = lock(archive + ".lock", lock_wait)
    b = a = None
    try:
        b, a = Conn(board), open_archive(archive)
        a.x("BEGIN IMMEDIATE")
        for t in ["messages"] + [t for t in rules_of(b.c) if columns(b.c, t)]:
            try:
                ensure_table(a.c, t, columns(b.c, t))
            except A.Error:     # its rule is refused in each pass, with the reason
                pass
        a.x("COMMIT")
    finally:
        for x in (a, b):
            if x is not None:
                x.close()
        f.close()


def lock(path, wait_s):
    """Hold <archive>.lock (an open file): two passes never run at once. Raises Busy after wait_s."""
    f = open(path, "a")
    end = time.time() + wait_s
    while True:
        try:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return f
        except OSError:
            if time.time() >= end:
                f.close()
                raise Busy("another archive pass has held %s for %d s" % (path, wait_s))
            time.sleep(0.1)


# ------------------------------------------------------------------ a pass
PASS_MAX_S = 6.0    # a pass holds the board's write lock this long at most, all its transactions together,
AGENT_WAIT_S = 8.0  # as agents wait this long for it (gateway.py: their connections' busy_timeout of 8000 ms)
GAP_S = 0.2         # between two of a pass's transactions the lock is free this long: a waiting agent gets it
TICK = 1000         # a pass's connections look at the time every this many SQLite steps


def budget_of(sql_timeout_s):
    """The time a whole pass may hold the board's write lock, all its transactions together:
    sql_timeout_s (what one `team sql` request may hold it), never more than PASS_MAX_S. An agent's request
    that starts to wait when a pass takes the lock then has it within its AGENT_WAIT_S with 2 s to spare
    (for the commits, and for the busy handler, which naps up to 0.1 s between two tries); mostly sooner,
    as the pass frees the lock between its transactions."""
    return max(0.5, min(float(sql_timeout_s), PASS_MAX_S))


def undo(a, mids, also=()):
    """One archive transaction: the copies the markers mids name are taken back out of the archive, and
    those markers and the markers also go. The archive's own deletes by rowid: no work of the lead's."""
    if not mids and not also:
        return
    keep, a.deadline = a.deadline, 0.0
    a.x("BEGIN IMMEDIATE")
    try:
        names = {}
        for mid in mids:
            r = a.x("SELECT tbl, arowid FROM %s WHERE rowid = ?" % PENDING, (mid,)).fetchone()
            if r is None:
                continue
            if r[0] not in names:
                names[r[0]] = archive_rowid(a.c, r[0]) if columns(a.c, r[0]) else None
            if names[r[0]]:
                a.x('DELETE FROM "%s" WHERE %s = ?' % (q(r[0]), names[r[0]]), (r[1],))
        a.c.executemany("DELETE FROM %s WHERE rowid = ?" % PENDING, [(m,) for m in list(mids) + list(also)])
        a.x("COMMIT")
    except BaseException:
        try:
            a.x("ROLLBACK")
        except A.Error:
            pass
        raise
    finally:
        a.deadline = keep


def recover(b, a, finish=True, notes=None):
    """What a pass that stopped part way left (see the top of this file), inside a board transaction of
    its own, before anything else moves. finish: a row still identical on the board is deleted from it (the
    move is finished; its marker stays until the board commits); not finish (finishing ran out of time):
    its copy is taken back instead, as a changed row's is. A table whose triggers would fire (Python before
    3.12: fires) is never finished either: its copies are taken back, and notes[table] says why, as a move
    refuses it. Returns (the counts, {} when there was nothing to do; the pass number the board's
    user_version must reach in this transaction, or None)."""
    uv = b.x("PRAGMA main.user_version").fetchone()[0]
    marks = a.x("SELECT rowid, pass, tbl, key, digest, arowid FROM %s" % PENDING).fetchall()
    if not marks:
        return {}, None
    counts, gone, back, top = {"finished": 0, "dropped": 0, "kept": 0, "taken_back": 0}, [], [], None
    for mid, p, tbl, key, dg, arowid in marks:
        b.check()
        if p <= uv:             # the board committed that pass: the move is done
            gone.append(mid)
            continue
        keyx = row_key(b.c, tbl) if columns(b.c, tbl) else None
        vals = [dec(v) for v in json.loads(key)]
        where = " AND ".join("%s = ?" % k for k in keyx or [])
        row = None
        if keyx and len(keyx) == len(vals):
            row = b.x('SELECT %s FROM main."%s" WHERE %s' % ("*" if finish else "1", q(tbl), where), vals).fetchone()
        if row is not None and finish and fires(b, tbl):
            if notes is not None:
                notes[tbl] = TRIGGERS % tbl
            row = "taken back"
        if row is not None and row != "taken back" and finish and digest(row) == dg:
            b.delete(tbl, where, vals)       # behind the write wall; its marker stays until the board commits
            counts["finished"] += 1
            top = max(top or 0, p)
        elif row is not None:       # the live row stays, judged again; its copy goes
            back.append(mid)
            counts["dropped" if finish and row != "taken back" else "taken_back"] += 1
        else:                       # a row gone since keeps its copy
            gone.append(mid)
            counts["kept"] += 1
    undo(a, back, also=gone)        # before the board commits: a dropped copy's marker never outlives it
    return {k: v for k, v in counts.items() if v}, top


def select_rule(b, tbl, rule):
    """(the table's own name, columns, key expressions, [(key, row)]) of the live rows the rule matches
    now. The rule is read once, under the pass's deadline: its two forms were compiled when it was
    declared (check_rule), and its text has not changed since (only the gateway writes archive_rules)."""
    name, why = plain_table(b.c, tbl)
    if why:
        raise A.Error(why)
    if free_alias(n for n, _ in columns(b.c, name)) is None:
        raise A.Error(no_alias(name))
    keyx = row_key(b.c, name)
    if keyx is None:
        raise A.Error("%s has no rowid and no primary key" % name)
    if fires(b, name):
        raise A.Error(TRIGGERS % name)
    got = b.read('SELECT %s, * FROM main."%s" WHERE (%s)' % (", ".join(keyx), q(name), rule))
    k = len(keyx)
    return name, columns(b.c, name), keyx, [(list(r[:k]), r[k:]) for r in got]


def select_messages(b, agents, interval_s, now):
    """("messages", columns, key expressions, [(key, row)]) of the messages a pass moves: read by their
    recipient (for 'all', by every agent), older than the interval, and not the newest."""
    if not columns(b.c, "messages"):
        return "messages", [], ["id"], []
    ptr = {r[0]: r[1] or 0 for r in b.x("SELECT agent, last_id FROM main.message_reads")}
    top = b.x("SELECT max(id) FROM main.messages").fetchone()[0]
    if top is None:
        return "messages", columns(b.c, "messages"), ["id"], []
    lowest = min([ptr.get(x, 0) for x in agents] or [0])
    cutoff = time.strftime("%Y-%m-%d %H:%M:%S", time.gmtime(now - interval_s))
    cols = columns(b.c, "messages")
    ri = [n for n, _ in cols].index("recipient")
    rows = b.x("SELECT id, * FROM main.messages WHERE id < ? AND ts < ? ORDER BY id", (top, cutoff)).fetchall()
    out = [([r[0]], r[1:]) for r in rows if r[0] <= (lowest if r[1 + ri] == "all" else ptr.get(r[1 + ri], 0))]
    return "messages", cols, ["id"], out


def copy(a, b, tbl, cols, rows, n, t0):
    """The rows' copies, each with its marker (pass n), committed in the archive in one transaction. The
    pass's deadline (b's) is looked at row by row."""
    a.x("BEGIN IMMEDIATE")
    try:
        ensure_table(a.c, tbl, cols)
        have = {x.lower() for x, _ in columns(a.c, tbl)}
        stamp = STAMP in have and STAMP not in {x.lower() for x, _ in cols}
        names = ['"%s"' % q(x) for x, _ in cols] + (['"%s"' % STAMP] if stamp else [])
        ins = 'INSERT INTO "%s" (%s) VALUES (%s)' % (q(tbl), ", ".join(names), ", ".join("?" * len(names)))
        for key, row in rows:
            b.check()
            arowid = a.x(ins, list(row) + ([round(t0, 3)] if stamp else [])).lastrowid
            a.x("INSERT INTO %s (pass, tbl, key, digest, arowid) VALUES (?, ?, ?, ?, ?)" % PENDING,
                (n, tbl, json.dumps([enc(v) for v in key]), digest(row), arowid))
        a.x("COMMIT")
    except BaseException:
        try:
            a.x("ROLLBACK")
        except A.Error:
            pass
        raise


def settle(b, a, n):
    """After a move's board transaction ended without its commit: when the board's user_version is n or
    more, it did commit (the moves are done) and the markers go; else the move's copies are taken back out
    of the archive with their markers. Either way nothing is left for a later recovery."""
    uv = b.x("PRAGMA main.user_version").fetchone()[0]
    if uv >= n:
        a.x("DELETE FROM %s WHERE pass <= ?" % PENDING, (uv,))
    else:
        undo(a, [m for (m,) in a.x("SELECT rowid FROM %s WHERE pass = ?" % PENDING, (n,))])


def run_pass(board, archive, why, agents, interval_s, limit, limit_s=5.0, records=None, lock_wait=50,
             recover_only=False, now=None):
    """One pass. Returns its line (a dict); appends it to records (a path) when given. limit_s is
    sql_timeout_s: the pass's budget (budget_of) is the time it may hold the board's write lock in all."""
    start = time.time()
    t0 = start if now is None else now
    line = {"ts": round(t0, 3), "why": why, "used_bytes": None, "limit": limit, "moved": {}}
    budget, held, errors = budget_of(limit_s), [0.0], {}
    f = lock(archive + ".lock", lock_wait)
    b = a = None
    try:
        b, a = Conn(board, tick=TICK), open_archive(archive)
        if hasattr(b.c, "setconfig"):      # the lead's triggers do not fire on a move (Python 3.12+)
            b.c.setconfig(A.SQLITE_DBCONFIG_ENABLE_TRIGGER, False)
        line["used_bytes"] = live_bytes(b.c)

        def locked(fn, share):
            """fn() in a board transaction of its own (BEGIN IMMEDIATE ... COMMIT) that may hold the lock
            share seconds: past them what runs stops (OutOfTime), and the board rolls back."""
            if held[0]:
                time.sleep(GAP_S)       # the lock was just freed: an agent waiting for it gets it now
            b.x("BEGIN IMMEDIATE")
            t = time.time()
            b.deadline = t + share
            try:
                out = fn()
                b.deadline = 0.0
                b.x("COMMIT")
                return out
            except BaseException:
                b.deadline = 0.0
                try:
                    b.x("ROLLBACK")
                except A.Error:
                    pass
                raise
            finally:
                b.deadline = 0.0
                held[0] += time.time() - t

        def clear():
            a.x("DELETE FROM %s WHERE pass <= ?" % PENDING, (b.x("PRAGMA main.user_version").fetchone()[0],))

        # 0. a pass that stopped part way is put right first, in a transaction of its own: nothing moves
        #    while a marker is left. Finishing its moves may take half the budget; past that, its copies
        #    are taken back instead (lookups by key and the archive's own deletes: quick).
        if a.x("SELECT 1 FROM %s LIMIT 1" % PENDING).fetchone():
            def finish():
                rec, top = recover(b, a, notes=errors)
                if top is not None:
                    uv = b.x("PRAGMA main.user_version").fetchone()[0]
                    b.x("PRAGMA main.user_version = %d" % max(uv + 1, top))
                return rec
            try:
                try:
                    rec = locked(finish, budget / 2)
                except OutOfTime:
                    rec = locked(lambda: recover(b, a, finish=False)[0], max(budget - held[0], 0.5))
                clear()
            except (OutOfTime, A.Error) as e:
                line["error"] = ("putting right a pass that stopped part way failed (%s): nothing moved; the next "
                                 "pass tries again" % ("out of time" if isinstance(e, OutOfTime) else e))[:300]
                rec = {}
            if rec:
                line["recovered"] = rec
        rules = {} if recover_only or line.get("error") else rules_of(b.c)
        if not recover_only and not line.get("error"):
            # 1. one transaction per table, messages first, then the rules' tables in an order that turns
            #    by one each pass. Each may hold the lock for an equal share of the time left, and what one
            #    leaves unused goes to those after it: a table whose rule (or delete) is too slow is stopped
            #    at its share, and the others still move; turning the order, a table that needs more than
            #    its share comes last now and then, with the time the others leave.
            line["moved"] = dict.fromkeys(list(rules) + ["messages"], 0)
            turn = a.x("PRAGMA user_version").fetchone()[0]
            a.x("PRAGMA user_version = %d" % ((turn + 1) % (1 << 30)))
            names = list(rules)
            k = turn % len(names) if names else 0
            items = ["messages"] + names[k:] + names[:k]
            for i, tbl in enumerate(items):
                left = budget - held[0]
                if left < 0.05:
                    errors[tbl] = ("not reached: the pass had used the %g s it may hold the board's lock; it is "
                                   "tried again at the next pass" % budget)
                    continue
                share, copied = left / (len(items) - i), []
                stage = ["choosing the messages to move" if tbl == "messages" else "reading its rule"]

                def one():
                    n = b.x("PRAGMA main.user_version").fetchone()[0] + 1
                    name, cols, keyx, rows = (select_messages(b, agents, interval_s, t0) if tbl == "messages"
                                              else select_rule(b, tbl, rules[tbl]))
                    if not rows:
                        return 0
                    stage[0] = "copying its rows"
                    copy(a, b, name, cols, rows, n, t0)      # 1a. the copies, committed in the archive first
                    copied.append(n)
                    stage[0] = "deleting its rows from the board"
                    where = " AND ".join("%s = ?" % x for x in keyx)
                    for key, _ in rows:     # 1b. then deleted from the board, in the commit that says so
                        b.check()
                        b.delete(name, where, key)
                    b.x("PRAGMA main.user_version = %d" % n)
                    return len(rows)
                try:
                    line["moved"][tbl] = locked(one, share)
                    if copied:
                        clear()             # 1c. the markers go
                except (OutOfTime, A.Error) as e:
                    errors[tbl] = (("ran out of its share of the pass's time (%.1f s of the %g s a pass may hold the "
                                    "board's lock) while %s: nothing of it moved, and it is tried again at the next "
                                    "pass" % (share, budget, stage[0])) if isinstance(e, OutOfTime) else str(e))[:300]
                    if copied:
                        try:
                            settle(b, a, copied[0])
                        except A.Error as e2:
                            line["error"] = ("the copies of a move that did not finish could not be taken back "
                                             "(%s): the next pass does it" % e2)[:300]
                            break
        if errors:
            line["errors"] = errors
        line["after_bytes"] = live_bytes(b.c)
    finally:
        for x in (a, b):
            if x is not None:
                x.close()
        f.close()
    line["held_ms"] = int(held[0] * 1000)
    line["ms"] = int((time.time() - start) * 1000)
    if records:
        append(records, line)
    return line


def append(records, line):
    os.makedirs(os.path.dirname(records), exist_ok=True)
    with open(records, "a") as f:
        f.write(json.dumps(line) + "\n")


# ------------------------------------------------------------------ the gateway's clock
class Clock:
    """When the gateway runs a pass: every interval on a fixed cadence (the next slot is the last slot plus
    the interval, kept in state/archive_clock, so a restart keeps the cadence; a gateway that was down
    runs one pass for the slots it missed), and a size pass when the live data passes the limit, backing
    off while it stays over it."""

    def __init__(self, path, interval_s, limit, now=None):
        self.path, self.interval, self.limit = path, float(interval_s), limit
        self.error = None           # why the clock file cannot be written, while it cannot
        now = time.time() if now is None else now
        try:
            self.slot = float(open(path).read())
        except (OSError, ValueError):
            self.slot = now
            self.save()
        self.size_last = None       # (when, live bytes after) of the last size pass while over the limit

    def save(self):
        """The slot, kept in the file. When the file cannot be written the cadence goes on from memory
        (self.error says why; a restart then starts it afresh): a clock never stops the passes."""
        tmp = self.path + ".tmp"
        try:
            with open(tmp, "w") as f:
                f.write("%.3f\n" % self.slot)
            os.rename(tmp, self.path)
            self.error = None
        except OSError as e:
            self.error = ("%s cannot be written (%s): the cadence goes on from memory, and a restart of the "
                          "gateway starts it afresh" % (self.path, e))

    def next_slot(self):
        return self.slot + self.interval

    def due(self, now):
        """The slot an interval pass due now stands for (the latest one that has come), or None."""
        if now < self.next_slot():
            return None
        return self.next_slot() + ((now - self.next_slot()) // self.interval) * self.interval

    def done(self, slot):
        self.slot = slot
        self.save()

    def size_due(self, used, now):
        if used <= self.limit:
            self.size_last = None
            return False
        return self.size_last is None or (now - self.size_last[0] >= SIZE_WAIT_S and
                                          used - self.size_last[1] >= self.limit / SIZE_GROW)

    def size_done(self, after, now):
        self.size_last = (now, after)


# ------------------------------------------------------------------ the command line
def own_board():
    """The run's own board, as setup.sh pinned it (or would resolve it), never from the environment."""
    pin = conf.pinned()
    return pin["board"]["path"] if pin else conf.resolve_live(env={})["board"][0]


def same(x, y):
    return os.path.realpath(x) == os.path.realpath(y)


def once():
    """archive.py --once: one pass; exit 0 when it ran and every table it was to move moved, 1 otherwise."""
    env_b, env_a = os.environ.get("TEAM_BOARD_DB"), os.environ.get("TEAM_ARCHIVE_DB")
    mine = own_board()
    board = os.path.abspath(env_b) if env_b else mine
    archive = os.path.abspath(env_a) if env_a else conf.archive_of(board)
    own = same(board, mine) and same(archive, conf.archive_of(mine))
    if not os.path.isfile(board):
        print("archive --once: no board at %s" % board, file=sys.stderr)
        return 1
    records = conf.paths()["records"] + "/archive.jsonl" if own else None
    try:
        line = run_pass(board, archive, "once", list(conf.cfg().get("agents", [])),
                        float(conf.setting("archive_interval_s")), int(conf.setting("archive_size_bytes")),
                        float(conf.setting("sql_timeout_s")), records=records, lock_wait=45)
    except (Busy, A.Error, OSError) as e:
        print("archive --once: %s" % e, file=sys.stderr)
        return 1
    print(json.dumps(line))
    if not own:
        print("(on %s and %s, not this run's own files: not added to records/archive.jsonl)" % (board, archive),
              file=sys.stderr)
    for t, e in line.get("errors", {}).items():
        print("archive --once: %s moved nothing: %s" % (t, e), file=sys.stderr)
    if line.get("error"):
        print("archive --once: %s" % line["error"], file=sys.stderr)
    return 1 if line.get("errors") or line.get("error") else 0


def visible(s):
    return "".join(("\\x%02x" % ord(c) if ord(c) < 256 else "\\u%04x" % ord(c))
                   if c not in "\n\t" and unicodedata.category(c) in HIDDEN else c for c in s)


def show(sql=None):
    """boss.sh archive: read-only, on the run's own archive."""
    P = conf.paths()
    board, archive = P["board"], conf.archive_of(P["board"])
    if not os.path.exists(archive):
        print("no archive yet: %s (the gateway makes it when it starts)" % archive)
        return 0 if sql is None else 1
    c = A.connect(uri(archive, ro=True), uri=True, timeout=10)
    c.execute("PRAGMA query_only = ON")
    if sql is not None:
        try:
            cur = c.execute(sql)
            rows = cur.fetchmany(1001) if cur.description else []
        except (A.Error, A.Warning) as e:
            print("ERROR: %s" % e)
            return 1
        if cur.description:
            print(" | ".join(d[0] for d in cur.description))
            for r in rows[:1000]:
                print(" | ".join("NULL" if v is None else visible(str(v)).replace("\n", " ") for v in r))
            print("(%d row%s%s)" % (min(len(rows), 1000), "" if len(rows) == 1 else "s",
                                    ", truncated" if len(rows) > 1000 else ""))
        return 0
    try:
        passes = [json.loads(x) for x in open(P["records"] + "/archive.jsonl") if x.strip()]
    except (OSError, ValueError):
        passes = []
    whys = {}
    for p in passes:
        whys[p.get("why")] = whys.get(p.get("why"), 0) + 1
    print("archive: %s (%d bytes of live data)" % (archive, live_bytes(c)))
    print("passes: %d (%s)" % (len(passes), ", ".join("%s %d" % kv for kv in sorted(whys.items(), key=str)) or "none yet"))
    if passes:
        last = passes[-1]
        print("last pass: %s, %s, moved %s%s" % (time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(last["ts"])),
                                                 last.get("why"), json.dumps(last.get("moved", {})),
                                                 "; errors: %s" % json.dumps(last["errors"]) if last.get("errors") else ""))
    print("every %g s, and when the board's live data passes %d bytes" % (float(conf.setting("archive_interval_s")),
                                                                         int(conf.setting("archive_size_bytes"))))
    tables = [r[0] for r in c.execute("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE "
                                      "'sqlite_%' AND name != ? ORDER BY name", (PENDING,))]
    print("rows in the archive: %s" % (", ".join('%s %d' % (t, c.execute('SELECT count(*) FROM "%s"' % q(t)).fetchone()[0])
                                                 for t in tables) or "none"))
    pend = c.execute("SELECT count(*) FROM %s" % PENDING).fetchone()[0] if PENDING in [
        r[0] for r in c.execute("SELECT name FROM sqlite_master")] else 0
    if pend:
        print("markers of an unfinished pass: %d (the next pass finishes it)" % pend)
    try:
        bc = A.connect(uri(board, ro=True), uri=True, timeout=10)
        rules = bc.execute("SELECT tbl, rule, ts FROM archive_rules ORDER BY tbl").fetchall()
        used = live_bytes(bc)
        bc.close()
    except A.Error:
        rules, used = [], None
    if used is not None:
        print("the board's live data now: %d bytes" % used)
    print("rules (the lead's, team archive-rule):%s" % ("" if rules else " none"))
    for t, r, ts in rules:
        print("  %s: %s   (since %s UTC)" % (t, visible(r).replace("\n", " "), ts))
    return 0


if __name__ == "__main__":
    args = sys.argv[1:]
    if args == ["--once"]:
        sys.exit(once())
    if args[:1] == ["show"] and len(args) <= 2:
        sys.exit(show(args[1] if len(args) == 2 else None))
    sys.exit("usage: archive_board.py --once | show [\"<SQL>\"]")
