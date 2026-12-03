"""Gateway: the only way out of an agent workspace.

One thread per agent polls that agent's spool directory (ws/<id>/.gw/req). Identity is the
spool a request arrived in, so an agent cannot speak as another agent unless it can write
outside its own workspace (the shell sandbox and the action-monitor hook forbid that).

Relays:  sql    -> the shared SQLite board; me() returns the caller's identity
         push   -> central.git refs/heads/agent/<id>   (own branch only)
         mr     -> merge job: lands on main only if the task's check accepts it, until the run is
                   complete (state/DONE): then main is closed, and mr and precheck are refused
         precheck -> the merge job's verdict on the caller's HEAD, without landing it
         msg    -> a message to one agent or to all, stored in the board's `messages` table
         inbox  -> the caller's messages; unread ones are marked read
Every request is appended to records/gateway.jsonl. Standard library only.
"""
import fcntl
import hashlib
import json
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import threading
import time
import unicodedata
import uuid

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import conf  # noqa: E402

R = conf.R
CFG = conf.cfg()
AGENTS = CFG["agents"]
# Where the run's files are (conf.py: config.json "paths", pinned at setup).
_P = conf.paths()
CENTRAL, STATE, DBFILE, WSDIR, TOOLS, RECDIR = (_P["central"], _P["state"], _P["board"], _P["workspaces"],
                                                _P["tools"], _P["records"])
RECORDS = RECDIR + "/gateway.jsonl"
NAME_RX = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,63}")


def task_problems(cfg):
    """Why the task in this config.json cannot be served: one line each."""
    t = cfg.get("task")
    if not isinstance(t, dict):
        return ['config.json has no "task" object']
    bad = []
    st = t.get("statements")
    if not isinstance(st, list) or not st or any(not isinstance(s, str) or not NAME_RX.fullmatch(s) for s in st):
        bad.append("task.statements must be a list of names (letters, digits, _ . -), at least one")
        st = []
    elif len(set(st)) != len(st):
        bad.append("task.statements names a statement twice")
    own = t.get("checks") or {}
    if not isinstance(own, dict) or any(not isinstance(v, str) for v in own.values()):
        bad.append("task.checks must map a statement's name to its check command")
        own = {}
    if not isinstance(t.get("check"), str) or not t.get("check"):
        left = [s for s in st if not own.get(s)]
        if left or not st:
            bad.append("task.check is missing, and these statements have no check of their own in task.checks: %s"
                       % (" ".join(left) or "(none listed)"))
    for key in ("allowed_paths", "final_paths"):
        v = t.get(key, [])
        if not isinstance(v, list) or any(not isinstance(x, str) for x in v):
            bad.append("task.%s must be a list of regular expressions" % key)
            continue
        for x in v:
            try:
                re.compile(x)
            except re.error as e:
                bad.append("task.%s: %r is not a regular expression (%s)" % (key, x, e))
    if "allowed_paths" not in t:
        bad.append("task.allowed_paths is missing")
    if t.get("final_check") is not None and (not isinstance(t["final_check"], str) or not t["final_check"].strip()):
        bad.append("task.final_check must be a shell command")
    if t.get("final_paths") and not t.get("final_check"):
        bad.append("task.final_paths needs task.final_check")
    return bad


def load_task(cfg=None):
    """Take the task from config.json: at start, and again when the boss extends the work list
    (apply_extend). Everything else in config.json is read once, when the gateway starts."""
    global CFG, TASK, STATEMENTS, ALLOWED, PROTECTED, STALL_MIN
    CFG = cfg if cfg is not None else conf.cfg()
    TASK = CFG["task"]
    STATEMENTS = list(TASK["statements"])
    ALLOWED = [re.compile(p) for p in TASK["allowed_paths"]]
    PROTECTED = [re.compile(p) for p in TASK.get("final_paths") or []]   # what the final check relies on
    STALL_MIN = float(CFG.get("stall_min") or 0)       # 0 or absent: never stall


load_task()

LOG_LOCK = threading.Lock()
MERGE_LOCK = threading.Lock()
GITENV = dict(os.environ, GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1", GIT_TERMINAL_PROMPT="0")


# Characters a message may not hold, and that nothing an agent wrote may put raw on the boss's
# screen: control characters (escape sequences, carriage return), format characters
# (bidirectional overrides), line and paragraph separators, surrogates, private and unassigned
# code points. Newline and tab are allowed. board.py has the same list.
HIDDEN = {"Cc", "Cf", "Zl", "Zp", "Cs", "Co", "Cn"}


def hidden(c):
    return c not in "\n\t" and unicodedata.category(c) in HIDDEN


def visible(s):
    """s with every hidden character written as an escape (\\x1b, \\r, \\u202e)."""
    return "".join(("\\r" if c == "\r" else "\\x%02x" % ord(c) if ord(c) < 256 else "\\u%04x" % ord(c))
                   if hidden(c) else c for c in s)


def log(agent, op, detail, code, ms, out):
    # An accepted message is logged whole: this log is the only copy of it an archive keeps.
    whole = op == "msg" and code == 0
    rec = dict(ts=round(time.time(), 3), agent=agent, op=op, detail=detail if whole else detail[:4000], code=code,
               ms=ms, out=out[:1500])
    with LOG_LOCK:
        with open(RECORDS, "a") as f:
            f.write(json.dumps(rec) + "\n")
    print("%s %-4s %-6s code=%s %5dms  %s" % (time.strftime("%H:%M:%S"), agent, visible(op)[:20], code, ms,
                                               visible(detail[:400].replace("\n", " "))[:110]), flush=True)


def git(*args, cwd=None):
    p = subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True, env=GITENV)
    return p.returncode, (p.stdout + p.stderr).strip()


# ---------------------------------------------------------------- run state
def time_left():
    try:
        return float(open(STATE + "/deadline").read()) - time.time()
    except OSError:
        return None


def halted():
    try:
        return json.load(open(STATE + "/HALT"))
    except (OSError, ValueError):
        return None


def stalled():
    """The contents of state/STALLED once the run has stalled, else None."""
    try:
        return json.load(open(STATE + "/STALLED"))
    except ValueError:
        return {}
    except OSError:
        return None


def stall_msg():
    s = stalled() or {}
    return ("STALLED: no merge was accepted for %s min (stall_min), so the run has ended. Work on main stays. "
            "Stop working." % s.get("stall_min", "?"))


PAUSED, OVER = 3, 4       # exit statuses: the team is paused; the run is over for this agent
CLOSED = ("RUN COMPLETE: every statement is on main, so main is closed: nothing more lands, and the merge "
          "job gives no more verdicts. You may stop.")


def landed():
    try:
        return json.load(open(STATE + "/landed.json"))
    except (OSError, ValueError):
        return []


def status_text(agent):
    left, got = time_left(), landed()
    lines = ["you: %s" % agent,
             "time left: %s" % ("not started" if left is None else "%d min" % max(0, left // 60)),
             "done on main (%d/%d): %s" % (len(got), len(STATEMENTS), " ".join(got) or "-"),
             "still open: %s" % (" ".join(s for s in STATEMENTS if s not in got) or "-")]
    lines.append("main: %s" % git("rev-parse", "--short", "refs/heads/main", cwd=CENTRAL)[1])
    if os.path.exists(STATE + "/DONE"):
        lines.append("RUN COMPLETE: every statement is on main. You may stop.")
    elif stalled() is not None:
        lines.append(stall_msg())
    elif left is not None and left <= 0:
        lines.append("TIME IS UP: the run has ended. Stop working.")
    return "\n".join(lines)


# -------------------------------------------------------------------- board
A = sqlite3
LEAD_ONLY = {A.SQLITE_DELETE, A.SQLITE_ALTER_TABLE, A.SQLITE_REINDEX, A.SQLITE_ANALYZE,
             A.SQLITE_CREATE_INDEX, A.SQLITE_CREATE_TABLE, A.SQLITE_CREATE_TRIGGER, A.SQLITE_CREATE_VIEW,
             A.SQLITE_CREATE_TEMP_INDEX, A.SQLITE_CREATE_TEMP_TABLE, A.SQLITE_CREATE_TEMP_TRIGGER,
             A.SQLITE_CREATE_TEMP_VIEW, A.SQLITE_CREATE_VTABLE, A.SQLITE_DROP_INDEX, A.SQLITE_DROP_TABLE,
             A.SQLITE_DROP_TRIGGER, A.SQLITE_DROP_VIEW, A.SQLITE_DROP_TEMP_INDEX, A.SQLITE_DROP_TEMP_TABLE,
             A.SQLITE_DROP_TEMP_TRIGGER, A.SQLITE_DROP_TEMP_VIEW, A.SQLITE_DROP_VTABLE}
NOBODY = {A.SQLITE_ATTACH, A.SQLITE_DETACH, A.SQLITE_TRANSACTION, A.SQLITE_SAVEPOINT}
READ_PRAGMAS = {"table_info", "table_xinfo", "table_list", "index_list", "index_info", "foreign_key_list"}
# Tables only the gateway writes. Everyone may read them; nobody, the lead included, may write,
# alter, drop, index or put a trigger on them through `team sql`.
GATEWAY_TABLES = {"messages", "message_reads"}
GATEWAY_WRITES = {A.SQLITE_INSERT: 0, A.SQLITE_UPDATE: 0, A.SQLITE_DELETE: 0, A.SQLITE_DROP_TABLE: 0,
                  A.SQLITE_ALTER_TABLE: 1, A.SQLITE_CREATE_TRIGGER: 1, A.SQLITE_CREATE_TEMP_TRIGGER: 1,
                  A.SQLITE_DROP_TRIGGER: 1, A.SQLITE_DROP_TEMP_TRIGGER: 1, A.SQLITE_CREATE_INDEX: 1,
                  A.SQLITE_CREATE_TEMP_INDEX: 1, A.SQLITE_DROP_INDEX: 1, A.SQLITE_DROP_TEMP_INDEX: 1}
MESSAGES_SCHEMA = """
CREATE TABLE IF NOT EXISTS messages (
  id INTEGER PRIMARY KEY,
  ts TEXT NOT NULL DEFAULT (datetime('now')),
  sender TEXT NOT NULL,
  recipient TEXT NOT NULL,          -- an agent's name, or 'all'
  body TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS message_reads (
  agent TEXT PRIMARY KEY,
  last_id INTEGER NOT NULL DEFAULT 0  -- the agent has read every message to it up to this id
);
"""
MSG_MAX = 4000


def split_sql(q):
    out, buf = [], ""
    for part in q.split(";"):
        buf += part + ";"
        if sqlite3.complete_statement(buf):
            out.append(buf)
            buf = ""
    if buf.strip(" ;\n\t"):
        out.append(buf.rstrip("; \n\t"))
    return [s for s in out if s.strip(" ;\n\t")]


class Board:
    """One SQLite connection per agent. The gateway, not the agent, decides who me() is and
    what kinds of statement are allowed."""

    def __init__(self, agent):
        self.agent, self.internal, self.deadline = agent, True, 0.0
        c = self.conn = sqlite3.connect(DBFILE, timeout=10, isolation_level=None)
        c.execute("PRAGMA journal_mode = WAL")
        c.execute("PRAGMA busy_timeout = 8000")
        c.execute("PRAGMA trusted_schema = ON")          # lets DEFAULT (me()) work
        page = c.execute("PRAGMA page_size").fetchone()[0]
        c.execute("PRAGMA max_page_count = %d" % (conf.setting("db_cap_bytes") // page))
        c.create_function("me", 0, lambda: agent)
        c.set_authorizer(self.authorize)
        c.set_progress_handler(lambda: 1 if self.deadline and time.time() > self.deadline else 0, 20000)
        self.internal = False

    def authorize(self, action, arg1, arg2, dbname, source):
        if self.internal:
            return A.SQLITE_OK
        if action in NOBODY or (action == A.SQLITE_FUNCTION and arg2 == "load_extension"):
            return A.SQLITE_DENY
        if action == A.SQLITE_PRAGMA:
            return A.SQLITE_OK if arg1 in READ_PRAGMAS else A.SQLITE_DENY
        if action in GATEWAY_WRITES and str((arg1, arg2)[GATEWAY_WRITES[action]]).lower() in GATEWAY_TABLES:
            return A.SQLITE_DENY
        if action in LEAD_ONLY and self.agent != "lead":
            return A.SQLITE_DENY
        return A.SQLITE_OK

    def _own(self, sql):
        self.internal = True
        try:
            self.conn.execute(sql)
        finally:
            self.internal = False

    def own_tx(self, fn):
        """Run fn() as one gateway-owned transaction (the authorizer lets it through)."""
        self.internal = True
        try:
            self.conn.execute("BEGIN IMMEDIATE")
            try:
                out = fn()
                self.conn.execute("COMMIT")
                return out
            except BaseException:
                try:
                    self.conn.execute("ROLLBACK")
                except sqlite3.Error:
                    pass
                raise
        finally:
            self.internal = False

    # ------------------------------------------------------------ messages
    def mine(self, unread_only):
        """Messages to this agent (or to all, from someone else). With unread_only, those after
        the agent's read mark. Returns rows (id, ts, sender, recipient, body)."""
        after = 0
        if unread_only:
            r = self.conn.execute("SELECT last_id FROM main.message_reads WHERE agent = ?", (self.agent,)).fetchone()
            after = r[0] if r else 0
        return self.conn.execute(
            "SELECT id, ts, sender, recipient, body FROM main.messages WHERE id > ? AND "
            "(recipient = ? OR (recipient = 'all' AND sender != ?)%s) ORDER BY id"
            % ("" if unread_only else " OR sender = ?"),
            (after, self.agent, self.agent) + (() if unread_only else (self.agent,))).fetchall()

    def unread(self):
        self.internal = True
        try:
            return len(self.mine(True))
        except sqlite3.Error:
            return 0
        finally:
            self.internal = False

    def send(self, to, body):
        def ins():
            return self.conn.execute("INSERT INTO main.messages(sender, recipient, body) VALUES (?, ?, ?)",
                                     (self.agent, to, body)).lastrowid
        return self.own_tx(ins)

    def inbox(self, everything):
        def read():
            rows = self.mine(not everything)
            unread = self.mine(True)
            if unread:
                self.conn.execute("INSERT INTO main.message_reads(agent, last_id) VALUES (?, ?) ON CONFLICT(agent) "
                                  "DO UPDATE SET last_id = max(last_id, excluded.last_id)",
                                  (self.agent, unread[-1][0]))
            return rows
        return self.own_tx(read)

    def run(self, q):
        stmts = split_sql(q)
        if not stmts:
            return 1, "ERROR: empty request"
        if re.search(r"\bvacuum\b", q, re.I):
            return 1, "ERROR: not allowed: VACUUM"
        out, code = [], 0
        self.deadline = time.time() + conf.setting("sql_timeout_s")
        try:
            self._own("BEGIN IMMEDIATE")
            for st in stmts:
                cur = self.conn.execute(st)
                if cur.description:
                    rows = cur.fetchmany(201)
                    out.append(" | ".join(d[0] for d in cur.description))
                    for r in rows[:200]:
                        out.append(" | ".join("NULL" if v is None else str(v) for v in r))
                    out.append("(%d row%s%s)" % (min(len(rows), 200), "" if len(rows) == 1 else "s",
                                                 ", truncated" if len(rows) > 200 else ""))
                else:
                    out.append("OK" if cur.rowcount < 0 else "OK (%d row%s changed)" %
                               (cur.rowcount, "" if cur.rowcount == 1 else "s"))
            self._own("COMMIT")
        except sqlite3.Error as e:
            code, msg = 1, str(e)
            if "interrupted" in msg:
                msg = "statement cancelled after %d s" % conf.setting("sql_timeout_s")
            elif "not authorized" in msg or "authorization denied" in msg:
                msg = ("not allowed. Helpers may SELECT, INSERT and UPDATE; only the lead may create, alter, drop "
                       "or delete. Nobody may ATTACH, use PRAGMA to change settings, or write BEGIN/COMMIT: each "
                       "request already runs as one transaction. The messages and message_reads tables are "
                       "read-only for everyone: send with `team msg`, read with `team inbox`.")
            elif "full" in msg:
                msg = "the board is at its size limit; writes are refused"
            out = ["ERROR: " + msg]
            if len(stmts) > 1:
                out.append("NOTE: nothing in this request was applied.")
            try:
                self._own("ROLLBACK")
            except sqlite3.Error:
                pass
        finally:
            self.deadline = 0.0
        return code, "\n".join(out)[:20000]


# ---------------------------------------------------------------------- git
def protected(p):
    """A path the final check relies on (task.final_paths): frozen for the agents and the boss alike."""
    return any(rx.fullmatch(p) for rx in PROTECTED)


def path_ok(p):
    return any(rx.fullmatch(p) for rx in ALLOWED) and not protected(p)


def do_push(agent):
    ws = "%s/%s" % (WSDIR, agent)
    rc, head = git("rev-parse", "HEAD", cwd=ws)
    if rc:
        return 1, "push failed: " + head, None
    rc, out = git("fetch", "--no-tags", "--quiet", ws, "+HEAD:refs/heads/agent/%s" % agent, cwd=CENTRAL)
    if rc:
        return 1, "push failed: " + out, None
    msg = "pushed %s to branch agent/%s" % (head[:10], agent)
    rc, dirty = git("status", "--porcelain", cwd=ws)
    if dirty:
        msg += "\nWARNING: uncommitted changes were NOT pushed:\n" + dirty[:600]
    return 0, msg, head


def check_command(name):
    """The shell command that checks one statement: its own entry in task.checks, used as it
    is, or else task.check with {name} filled in."""
    own = (TASK.get("checks") or {}).get(name)
    return own if own else TASK["check"].format(name=name)


def run_cmd(tree, command, timeout=None):
    """Run one check command inside a throwaway root: system directories and tools/ read-only,
    the tree writable at /work, no network. Linux (bubblewrap). Returns (passed, output)."""
    cmd = ["bwrap", "--ro-bind", "/usr", "/usr"]
    for d in ("/lib", "/lib64", "/lib32", "/bin", "/sbin"):
        if os.path.islink(d):
            cmd += ["--symlink", os.readlink(d), d]
        elif os.path.isdir(d):
            cmd += ["--ro-bind", d, d]
    cmd += ["--ro-bind", "/etc", "/etc", "--dev", "/dev", "--proc", "/proc", "--tmpfs", "/tmp"]
    for p in [TOOLS] + list(TASK.get("toolchain_paths", [])):
        if os.path.exists(p):
            cmd += ["--ro-bind", p, p]
    if TOOLS != R + "/tools" and os.path.exists(TOOLS):     # a task's install.sh may have written tools/ paths
        cmd += ["--symlink", TOOLS, R + "/tools"]
    cmd += ["--bind", tree, "/work", "--chdir", "/work", "--unshare-net", "--unshare-pid", "--unshare-ipc",
            "--die-with-parent", "--new-session", "--setenv", "HOME", "/tmp", "--setenv", "PYTHONDONTWRITEBYTECODE", "1",
            "--setenv", "PATH", TOOLS + "/bin:/usr/local/bin:/usr/bin:/bin",
            "sh", "-c", command]
    try:
        p = subprocess.run(cmd, capture_output=True, text=True,
                           timeout=timeout or TASK.get("check_timeout_s", 180))
        return p.returncode == 0, (p.stdout + p.stderr).strip()[-2000:]
    except subprocess.TimeoutExpired:
        return False, "check timed out"


def run_check(tree, name):
    """Run the check for one statement in the tree."""
    return run_cmd(tree, check_command(name))


def attempted(tree, name):
    """With task.attempted_if, a statement counts as attempted once that path exists."""
    probe = TASK.get("attempted_if")
    return (not probe) or os.path.exists(os.path.join(tree, probe.format(name=name)))


def checks_text():
    """Every statement, whether it is done, and the command that checks it (team checks)."""
    got = landed()
    return "\n".join("%s  %-16s %s" % ("done" if s in got else "open", s, check_command(s)) for s in STATEMENTS)


def verify(tree):
    """With task.attempted_if, a statement that has been attempted must pass its check. Without it,
    every statement is checked and one that fails is simply not done. Returns (ok, report, passing)."""
    probe = TASK.get("attempted_if")
    passing = []
    for s in STATEMENTS:
        if not attempted(tree, s):
            continue
        ok, out = run_check(tree, s)
        if ok:
            passing.append(s)
        elif probe:
            return False, "statement `%s` does not pass its check:\n%s" % (s, out), passing
    if probe:
        return True, "checked: %s" % (" ".join(passing) or "nothing attempted yet"), passing
    failed = [s for s in STATEMENTS if s not in passing]
    return True, "checked: %s%s" % ("; ".join("%s %s" % (s, "ok" if s in passing else "FAILED") for s in STATEMENTS),
                                    " (a statement that fails its check is not done; it does not stop a merge)"
                                    if failed else ""), passing


def do_mr(agent, title):
    code, msg, head = do_push(agent)
    if code:
        return code, msg
    with MERGE_LOCK:
        if stalled() is not None:
            return OVER, msg + "\nREJECTED: " + stall_msg()
        if os.path.exists(STATE + "/DONE"):      # the run completed while this request waited
            return OVER, msg + "\nREJECTED: " + CLOSED
        _, main = git("rev-parse", "refs/heads/main", cwd=CENTRAL)
        if git("merge-base", "--is-ancestor", head, main, cwd=CENTRAL)[0] == 0:
            return 1, msg + "\nREJECTED: nothing new, your HEAD is already contained in main."
        tree = "%s/ci/%s" % (STATE, uuid.uuid4().hex[:12])
        rc, out = git("worktree", "add", "--detach", tree, main, cwd=CENTRAL)
        if rc:
            return 1, "merge job error: " + out
        try:
            safe_title = re.sub(r"[^\x20-\x7e]", " ", title)[:120]
            rc, out = git("-c", "user.name=merge-job", "-c", "user.email=merge-job@team.local", "merge", "--no-ff",
                          "-m", "Merge agent/%s: %s" % (agent, safe_title), head, cwd=tree)
            if rc:
                return 1, (msg + "\nREJECTED: merge conflict with main.\n" + out[-800:] +
                           "\nFix: git fetch origin main && git merge origin/main, resolve, commit, team mr again.")
            _, changed = git("diff", "--name-only", main, "HEAD", cwd=tree)
            bad = [p for p in changed.splitlines() if not path_ok(p)]
            if bad:
                return 1, (msg + "\nREJECTED: these paths may not be changed (everything outside the task's "
                           "allowed paths is frozen):\n  " + "\n  ".join(bad))
            ok, report, passing = verify(tree)
            if not ok:
                return 1, msg + "\nREJECTED by the check: " + report
            lost = [s for s in landed() if s not in passing]
            if lost:
                return 1, msg + "\nREJECTED: this would break statements that are already done: " + " ".join(lost)
            _, new = git("rev-parse", "HEAD", cwd=tree)
            rc, out = git("update-ref", "refs/heads/main", new, main, cwd=CENTRAL)
            if rc:
                return 1, "merge job error: " + out
            with open(STATE + "/landed.json.tmp", "w") as f:
                json.dump(passing, f)
            os.rename(STATE + "/landed.json.tmp", STATE + "/landed.json")
            write_state("stall_from", str(time.time()))
            with LOG_LOCK:
                with open(RECDIR + "/merges.jsonl", "a") as f:
                    f.write(json.dumps(dict(ts=round(time.time(), 3), agent=agent, title=safe_title, head=head,
                                            main=new, files=changed.splitlines(), landed=passing)) + "\n")
            done = all(s in passing for s in STATEMENTS)
            if done and not os.path.exists(STATE + "/DONE"):
                with open(STATE + "/DONE", "w") as f:
                    f.write(str(time.time()))
            return 0, (msg + "\nACCEPTED: merged into main as %s.\n%s\ndone on main: %s%s" %
                       (new[:10], report, " ".join(passing) or "-",
                        "\nRUN COMPLETE: every statement is on main." if done else ""))
        finally:
            git("worktree", "remove", "--force", tree, cwd=CENTRAL)
            shutil.rmtree(tree, ignore_errors=True)
            git("worktree", "prune", cwd=CENTRAL)


def do_precheck(agent, quick=False):
    """The merge job's verdict on the caller's HEAD, without landing it: the same merge, path
    rule and checks as do_mr, run in a private clone of main that is then deleted. It writes
    nothing in central.git (not even the agent's branch) and does not take the merge lock, so
    it never delays a real merge. quick: stop after the merge and the path rule, which answers
    "will it conflict?" in about a second."""
    ws = "%s/%s" % (WSDIR, agent)
    rc, head = git("rev-parse", "HEAD", cwd=ws)
    if rc:
        return 1, "precheck failed: " + head
    _, main = git("rev-parse", "refs/heads/main", cwd=CENTRAL)
    _, dirty = git("status", "--porcelain", cwd=ws)
    msg = "precheck of your HEAD %s against main %s%s" % (head[:10], main[:10], (
        "\nWARNING: uncommitted changes are not part of it:\n" + dirty[:600]) if dirty else "")
    no = msg + "\nPRECHECK FAILED: the merge job would reject this now (nothing was landed).\n"
    tree = "%s/ci/pre-%s" % (STATE, uuid.uuid4().hex[:12])
    try:
        rc, out = git("clone", "-q", "--shared", "--no-checkout", CENTRAL, tree)
        if not rc:
            rc, out = git("checkout", "-q", "--detach", main, cwd=tree)
        if not rc:
            rc, out = git("fetch", "--no-tags", "--quiet", ws, head, cwd=tree)
        if rc:
            return 1, "precheck error: " + out
        if git("merge-base", "--is-ancestor", head, main, cwd=tree)[0] == 0:
            return 1, no + "Nothing new: your HEAD is already contained in main."
        rc, out = git("-c", "user.name=merge-job", "-c", "user.email=merge-job@team.local", "merge", "--no-ff",
                      "-m", "precheck", head, cwd=tree)
        if rc:
            _, files = git("diff", "--name-only", "--diff-filter=U", cwd=tree)
            return 1, (no + "Merge conflict with main in: %s\nFix: git fetch origin main && git merge origin/main, "
                       "resolve, commit, then team precheck again." % (" ".join(files.split()) or out[-400:]))
        _, changed = git("diff", "--name-only", main, "HEAD", cwd=tree)
        bad = [p for p in changed.splitlines() if not path_ok(p)]
        if bad:
            return 1, no + "These paths may not be changed:\n  " + "\n  ".join(bad)
        if quick:
            return 0, msg + ("\nPRECHECK (quick) PASSED: your HEAD merges cleanly into main and changes only "
                             "allowed paths. The checks were not run.")
        ok, report, passing = verify(tree)
        if not ok:
            return 1, no + "The check fails: " + report
        lost = [s for s in landed() if s not in passing]
        if lost:
            return 1, no + "It would break statements that are already done: " + " ".join(lost)
        return 0, (msg + "\nPRECHECK PASSED: the merge job would accept this. Nothing was landed: "
                   "run team mr to land it.\n%s\ndone on main would be: %s" % (report, " ".join(passing) or "-"))
    finally:
        shutil.rmtree(tree, ignore_errors=True)


# ----------------------------------------------------------------- messages
def do_msg(agent, board, to, body):
    """Store one message. The sender is the spool the request came in by, never the request."""
    detail = "to %s: %s" % (to, body)
    body = body.strip()
    bad = next(((i, c) for i, c in enumerate(body) if hidden(c)), None)
    if to != "all" and to not in AGENTS:
        return 2, "unknown recipient %r: send to one of %s, or to all" % (to, ", ".join(AGENTS)), detail
    if to == agent:
        return 2, "that is you: a message goes to another agent, or to all", detail
    if not body:
        return 2, "empty message", detail
    if len(body) > MSG_MAX:
        return 2, ("message too long (%d characters, at most %d): put long text in a board table and send a "
                   "pointer to it" % (len(body), MSG_MAX)), detail
    if bad:     # refused, not cleaned: what is stored under a sender's name is exactly what it sent
        return 2, ("message refused: it holds a control or format character (U+%04X at position %d). A message "
                   "may hold printable text, newlines and tabs only." % (ord(bad[1]), bad[0] + 1)), detail
    detail = "to %s: %s" % (to, body)        # what is stored, whole
    try:
        mid = board.send(to, body)
    except sqlite3.Error as e:
        return 1, "ERROR: message not sent: %s" % e, detail
    out = "sent message %d to %s" % (mid, to)
    if to != "all" and os.path.exists("%s/removed/%s" % (STATE, to)):
        out += "\nNOTE: %s has been removed from the team and will not read it." % to
    return 0, out, detail


def do_inbox(board, everything):
    try:
        rows = board.inbox(everything)
    except sqlite3.Error as e:
        return 1, "ERROR: %s" % e, "inbox"
    if not rows:
        return 0, ("no messages to or from you yet" if everything else "no unread messages"), "inbox"
    out = ["#%d %s UTC  %s -> %s:\n  %s" % (i, ts, snd, rcp, visible(body).replace("\n", "\n  "))
           for i, ts, snd, rcp, body in rows]
    if not everything:
        out.append("(%d message%s, now marked read; team inbox --all shows every message to or from you)"
                   % (len(rows), "" if len(rows) == 1 else "s"))
    return 0, "\n".join(out)[-20000:], "inbox --all" if everything else "inbox"


# -------------------------------------------------------------------- watch
def beat():
    """Write the time of this beat to state/heartbeat. After a crash, launch.sh --resume reads it
    to learn how long the run was down."""
    tmp = STATE + "/heartbeat.tmp"
    with open(tmp, "w") as f:
        f.write("%.3f\n" % time.time())
    os.rename(tmp, STATE + "/heartbeat")


def write_state(name, text):
    with open(STATE + "/" + name + ".tmp", "w") as f:
        f.write(text)
    os.rename(STATE + "/" + name + ".tmp", STATE + "/" + name)


def check_stall():
    """Write state/STALLED when no merge has been accepted for stall_min minutes. The clock counts
    from state/stall_from: launch.sh sets it, every accepted merge resets it, and boss.sh resume and
    launch.sh --resume move it later by the time the team was paused or down, so neither counts.
    A run that was never launched, is complete, paused or out of time does not stall. A merge
    that is being checked when the limit passes gets its answer first."""
    if STALL_MIN <= 0 or stalled() is not None or os.path.exists(STATE + "/DONE") or halted():
        return
    left = time_left()
    try:
        since = float(open(STATE + "/stall_from").read())
    except (OSError, ValueError):
        return
    idle = time.time() - since
    if left is None or left <= 0 or idle < STALL_MIN * 60:
        return
    if not MERGE_LOCK.acquire(blocking=False):
        return
    try:
        if os.path.exists(STATE + "/DONE") or since != float(open(STATE + "/stall_from").read()):
            return
        write_state("STALLED", json.dumps(dict(ts=round(time.time(), 3), stall_min=CFG.get("stall_min"),
                                               idle_s=round(idle), since=since, landed=landed())))
        print("%s STALLED: no merge accepted for %d s" % (time.strftime("%H:%M:%S"), idle), flush=True)
    finally:
        MERGE_LOCK.release()


def watch():
    """The gateway's main thread: every 2 s (timing.watch_s), the checks that do not wait for a request."""
    while True:
        try:
            beat()
        except OSError as e:
            print("heartbeat not written: %s" % e, flush=True)
        try:
            check_stall()
        except (OSError, ValueError) as e:
            print("stall check failed: %s" % e, flush=True)
        try:
            check_extend()
        except Exception as e:      # a bad request must not stop the heartbeat
            print("extend failed: %r" % (e,), flush=True)
        time.sleep(conf.timing("watch_s"))


# -------------------------------------------------------------- final check
# task.final_check is one command that judges the whole result, and task.final_paths the files
# it relies on. Both are fixed when the run is set up: setup.sh pins them, with the content of
# those files, in paths.pin.json. The merge job and boss.sh extend refuse a change to those
# files, and verify.py refuses a check that is not the pinned one. The boss, who writes the
# statements and their checks, cannot move this one without it showing.
def final_spec(cfg=None):
    """(command, path rules) of the final check, or None when the task has none."""
    t = (cfg or CFG)["task"]
    return (t["final_check"], list(t.get("final_paths") or [])) if t.get("final_check") else None


def final_id(rev="refs/heads/main"):
    """(id, files): a short hash over the final check's command, its path rules and the content
    of every file at rev that those rules match; and the names of those files."""
    spec = final_spec()
    if not spec:
        return None, []
    _, out = git("ls-tree", "-r", rev, cwd=CENTRAL)
    files = sorted((l.split("\t", 1)[1], l.split()[2]) for l in out.splitlines()
                   if "\t" in l and protected(l.split("\t", 1)[1]))
    return hashlib.sha256(json.dumps([spec[0], spec[1], files]).encode()).hexdigest()[:16], [f for f, _ in files]


def final_problems(cfg=None):
    """Why the final check in config.json is not the one pinned at setup: one line each."""
    d = conf.read_pin()
    if "final" not in d:        # not set up yet
        return []
    pin, spec = d["final"], final_spec(cfg)
    if pin is None and spec is None:
        return []
    if pin is None:
        return ["config.json now has a task.final_check, but this run was set up without one: the final check "
                "is fixed at setup"]
    if spec is None:
        return ["config.json no longer has the task.final_check this run was set up with (%s)" % pin.get("check")]
    if spec[0] != pin.get("check") or spec[1] != pin.get("paths"):
        return ["task.final_check or task.final_paths is not what this run was set up with (%s): the final check "
                "is fixed at setup" % pin.get("check")]
    return []


def pin_final():
    """setup.sh: pin the final check, with the content of the files it relies on as they are on
    main now. Once pinned, only agree or refuse."""
    d = conf.read_pin()
    if "final" in d:
        return final_problems()
    spec = final_spec()
    if spec:
        fid, files = final_id()
        d["final"] = dict(check=spec[0], paths=spec[1], id=fid, files=files)
    else:
        d["final"] = None
    conf.write_pin(d)
    return []


def run_final(tree):
    """Run the final check in a checkout of main. Returns (ok, lines to print)."""
    pin = conf.read_pin().get("final")
    spec = final_spec()
    if not spec and not pin:
        return True, []
    bad = final_problems()
    if bad or not spec:
        return False, ["FAIL  final check       " + (bad[0] if bad else "missing")]
    fid, files = final_id()
    same = bool(pin) and fid == pin.get("id")
    ok, out = run_cmd(tree, spec[0], timeout=TASK.get("final_timeout_s", 600))
    lines = ["%s  final check       %s" % ("PASS" if ok and same else "FAIL", (out.splitlines() or [""])[-1][:80]),
             "      final check: %s" % spec[0],
             "      final check id: %s (%s; %d file%s it relies on)" % (
                 fid, "as pinned at setup" if same else
                 "NOT the one pinned at setup, %s: a file it relies on was changed" % (pin or {}).get("id"),
                 len(files), "" if len(files) == 1 else "s")]
    return ok and same, lines


# ------------------------------------------------------------------- extend
def task_hash(cfg=None):
    return conf.task_hash(cfg or CFG)


def pending_extend():
    """True when config.json's task is not the one this run last applied: the boss changed the
    work list and has not run boss.sh extend yet."""
    return conf.pending_extend()


def apply_extend(req, live=True):
    """Change the work list of a run: take the task from config.json as the boss has edited it,
    land the boss's own files (the overlay: new statements' text, their tests) as one commit on
    main, and work out again what is done. live: a gateway is serving (this is its thread);
    otherwise the caller holds the lock on config.json. Returns (code, text)."""
    note = re.sub(r"[^\x20-\x7e]", " ", str(req.get("note") or ""))[:200].strip()
    overlay = req.get("overlay")
    nothing = "\nNothing was changed: this run still has the work list it had."
    try:
        new_cfg = json.load(open(R + "/config.json"))
    except (OSError, ValueError) as e:
        return 1, "REFUSED: config.json cannot be read (%s).%s" % (e, nothing)
    bad = task_problems(new_cfg) if isinstance(new_cfg, dict) else ["config.json is not an object"]
    if not bad:
        bad = final_problems(new_cfg)
    if overlay and not os.path.isdir(str(overlay)):
        bad.append("the overlay %s is not a folder" % overlay)
    if bad:
        return 1, "REFUSED:\n  " + "\n  ".join(bad) + nothing
    with MERGE_LOCK:
        old_cfg, old = CFG, list(STATEMENTS)
        if not live:        # no gateway held the list this run last served: the state folder does
            try:
                kept = json.load(open(STATE + "/statements.json"))
                old = kept if isinstance(kept, list) else old
            except (OSError, ValueError):
                pass
        load_task(new_cfg)
        conf._cfg = new_cfg
        code, out = 70, "extend error"
        try:
            code, out = _extend_locked(old, str(overlay) if overlay else None, note, live)
        finally:
            if code:
                load_task(old_cfg)
                conf._cfg = old_cfg
        return code, out + (nothing if code else "")


def _extend_locked(old, overlay, note, live):
    rc, main = git("rev-parse", "refs/heads/main", cwd=CENTRAL)
    if rc:
        return 1, "REFUSED: central.git has no main branch"
    tree = "%s/ci/ext-%s" % (STATE, uuid.uuid4().hex[:12])
    os.makedirs(STATE + "/ci", exist_ok=True)
    rc, out = git("worktree", "add", "--detach", tree, main, cwd=CENTRAL)
    if rc:
        return 1, "extend error: " + out
    try:
        changed = []
        if overlay:
            shutil.copytree(overlay, tree, dirs_exist_ok=True, symlinks=True, ignore=shutil.ignore_patterns(".git"))
            git("add", "-A", cwd=tree)
            changed = git("diff", "--cached", "--name-only", cwd=tree)[1].splitlines()
            hit = [p for p in changed if protected(p)]
            if hit:
                return 1, ("REFUSED: the overlay changes files the final check relies on (task.final_paths). They "
                           "are fixed at setup:\n  " + "\n  ".join(hit))
            if changed:
                rc, out = git("-c", "user.name=boss", "-c", "user.email=boss@team.local", "commit", "-q", "-m",
                              "Extend the work list" + (": " + note if note else ""), cwd=tree)
                if rc:
                    return 1, "extend error: " + out
        _, new = git("rev-parse", "HEAD", cwd=tree)
        passing = [s for s in STATEMENTS if attempted(tree, s) and run_check(tree, s)[0]]
        if new != main:
            rc, out = git("update-ref", "refs/heads/main", new, main, cwd=CENTRAL)
            if rc:
                return 1, "extend error: " + out
        write_state("landed.json", json.dumps(passing))
        write_state("seed_sha", new + "\n")     # what is frozen is now measured from here (verify.py)
        write_state("task.sha", task_hash() + "\n")
        write_state("statements.json", json.dumps(STATEMENTS))
        now, idle, span = time.time(), 0.0, None
        done = all(s in passing for s in STATEMENTS)
        started = os.path.exists(STATE + "/started")
        if os.path.exists(STATE + "/DONE") and not done:
            # A complete team has nothing to do. The time it sat so is given back, as a pause is;
            # when the team is down, only up to its last heartbeat (a relaunch gives back the rest).
            try:
                t_done = float(open(STATE + "/DONE").read())
                end = now
                if not live:
                    try:
                        end = min(now, float(open(STATE + "/heartbeat").read()))
                    except (OSError, ValueError):
                        pass
                idle = max(0.0, end - t_done)
                left = time_left()
                if idle and left is not None:
                    before = left + time.time()
                    write_state("deadline", str(before + idle))
                    span = [t_done, end]
                    with LOG_LOCK:      # as a resume is recorded: runclock.py and report.py read these
                        with open(RECDIR + "/resumes.jsonl", "a") as f:
                            f.write(json.dumps(dict(ts=round(end, 3), kind="idle", down_s=round(idle, 1),
                                                    given_back_s=round(idle, 1), last_beat=t_done, paused=False,
                                                    deadline_before=before, deadline_after=before + idle,
                                                    removed=[], landed=passing)) + "\n")
            except (OSError, ValueError):
                pass
            os.unlink(STATE + "/DONE")
        elif done and started and not os.path.exists(STATE + "/DONE"):
            write_state("DONE", str(now))
        if started and not done:
            write_state("stall_from", str(now))
        added, removed = [s for s in STATEMENTS if s not in old], [s for s in old if s not in STATEMENTS]
        with LOG_LOCK:
            with open(RECDIR + "/extends.jsonl", "a") as f:
                f.write(json.dumps(dict(ts=round(now, 3), note=note, live=live, statements=STATEMENTS, added=added,
                                        removed=removed, main_before=main, main=new, files=changed, landed=passing,
                                        idle_s=round(idle, 1), idle=span)) + "\n")
        lines = ["EXTENDED: the work list has %d statement%s%s." % (
            len(STATEMENTS), "" if len(STATEMENTS) == 1 else "s",
            " (added: %s; removed: %s)" % (" ".join(added) or "-", " ".join(removed) or "-") if live or added or removed else "")]
        lines.append("main: %s" % ("%s -> %s (the boss's commit: %d file%s)" % (main[:10], new[:10], len(changed),
                                                                              "" if len(changed) == 1 else "s")
                                   if new != main else "%s, unchanged" % main[:10]))
        lines.append("done on main (%d/%d): %s" % (len(passing), len(STATEMENTS), " ".join(passing) or "-"))
        lines.append("still open: %s" % (" ".join(s for s in STATEMENTS if s not in passing) or "-"))
        if idle:
            lines.append("time given back: %d min %d s (the team was complete and had nothing to do)" % (idle // 60, idle % 60))
        if done:
            lines.append("Every statement of this list is already done on main: the run is complete.")
        if stalled() is not None:
            lines.append("The run is STALLED: harness/boss.sh unstall (or ./launch.sh --relaunch) reopens it.")
        left = time_left()
        if left is not None and left <= 0:
            lines.append("TIME IS UP: the run's budget is used. The list is changed, but no team can work on it.")
        return 0, "\n".join(lines)
    finally:
        git("worktree", "remove", "--force", tree, cwd=CENTRAL)
        shutil.rmtree(tree, ignore_errors=True)
        git("worktree", "prune", cwd=CENTRAL)


def _serve_extend(req):
    rid = re.sub(r"[^0-9a-f]", "", str(req.get("id", "")))[:32] or "x"
    t0 = time.time()
    try:
        code, out = apply_extend(req, live=True)
    except Exception as e:
        code, out = 70, "extend error: %r\nNothing may have been changed: look at boss.sh status." % (e,)
    log("boss", "extend", str(req.get("note") or ""), code, int((time.time() - t0) * 1000), out)
    write_state("extend.resp.%s.json" % rid, json.dumps(dict(code=code, out=out)))


def check_extend():
    """The boss's request to change the work list (harness/extend.py drops it in the state
    folder). It is applied on its own thread, so the heartbeat goes on while the checks run."""
    path = STATE + "/extend.req.json"
    if not os.path.exists(path):
        return
    try:
        req = json.load(open(path))
    except (OSError, ValueError):
        req = {}
    os.unlink(path)
    threading.Thread(target=_serve_extend, args=(req if isinstance(req, dict) else {},), daemon=True).start()


# -------------------------------------------------------------------- serve
def is_removed(agent):
    return os.path.exists("%s/removed/%s" % (STATE, agent))


def run_over():
    """True once the run is over for everyone: complete, stalled or out of time."""
    left = time_left()
    return os.path.exists(STATE + "/DONE") or stalled() is not None or (left is not None and left <= 0)


def handle(agent, board, req):
    op = str(req.get("op"))
    h = halted()
    if h:
        return PAUSED, ("TEAM PAUSED by the action monitor (%s: %s). Stop working and wait for the boss."
                        % (h.get("agent"), h.get("reason"))), op
    if is_removed(agent):
        return OVER, "You have been removed from the team by the boss. Stop working.", op
    if op == "whoami":
        return 0, agent, op
    if op == "wait":
        # Sleep here, not in the client, so that a pause or the end of the run ends the wait at once.
        try:
            secs = max(1.0, min(float(conf.timing("team_wait_max_s")),
                                float(req.get("seconds") or conf.timing("team_wait_default_s"))))
        except (TypeError, ValueError):
            secs = float(conf.timing("team_wait_default_s"))
        end = time.time() + secs
        while time.time() < end and not halted() and not is_removed(agent) and not run_over():
            time.sleep(max(0.0, min(1.0, end - time.time())))
        code, out, _ = handle(agent, board, {"op": "status"})
        return code, out, "wait %d" % secs
    if stalled() is not None and op != "status":
        return OVER, stall_msg(), op
    if op == "status":
        n = board.unread()
        return (OVER if run_over() else 0), status_text(agent) + (
            "\nunread messages: %d (read them: team inbox)" % n if n else ""), op
    if op == "inbox":
        return do_inbox(board, bool(req.get("all")))
    if op == "checks":
        return 0, checks_text(), op
    if op in ("mr", "precheck") and os.path.exists(STATE + "/DONE"):
        return OVER, CLOSED, op
    left = time_left()
    if left is not None and left <= 0 and op in ("sql", "push", "mr", "msg", "precheck"):
        return OVER, "TIME IS UP: the run has ended. Stop working.", op
    if op == "msg":
        return do_msg(agent, board, str(req.get("to", "")), str(req.get("body", "")))
    if op == "sql":
        q = str(req.get("sql", ""))
        code, out = board.run(q)
        return code, out, q
    if op == "push":
        code, out, _ = do_push(agent)
        return code, out, op
    if op == "mr":
        title = str(req.get("title", ""))
        code, out = do_mr(agent, title)
        return code, out, title
    if op == "precheck":
        code, out = do_precheck(agent, bool(req.get("quick")))
        return code, out, op + (" quick" if req.get("quick") else "")
    return 2, "unknown op", op


MAX_REQUEST = 1 << 20


def unreadable(path):
    """Why a request file cannot be served, or None. A refused request is still answered."""
    if os.path.islink(path) or not os.path.isfile(path):
        return "bad request: not a plain file"
    size = os.path.getsize(path)
    if size > MAX_REQUEST:
        return ("request too large: %d bytes, at most %d (1 MiB). Split it, or keep long text in a file in your "
                "workspace and send a pointer to it." % (size, MAX_REQUEST))
    return None


def serve(agent):
    base = "%s/%s/.gw" % (WSDIR, agent)
    req_dir, resp_dir = base + "/req", base + "/resp"
    stuck = set()        # request names that cannot be removed: answered once, then skipped

    def answer(rid, code, out):
        if os.path.realpath(resp_dir) != resp_dir:
            return
        tmp = os.path.join(resp_dir, rid + ".tmp")
        try:
            with open(tmp, "w") as f:
                json.dump(dict(code=code, out=out), f)
            os.rename(tmp, os.path.join(resp_dir, rid + ".json"))
        except OSError as e:     # the agent's own spool is broken; keep serving the others
            print("%s %s: answer not written: %s" % (time.strftime("%H:%M:%S"), agent, e), flush=True)

    for attempt in range(50):          # a locked board at start-up must not cost an agent its door
        try:
            board = Board(agent)
            break
        except sqlite3.OperationalError:
            if attempt == 49:
                raise
            time.sleep(0.2)
    while True:
        try:
            names = sorted(n for n in os.listdir(req_dir) if n.endswith(".json"))
        except OSError:
            names = []
        for n in names:
            if n in stuck:
                continue
            path = os.path.join(req_dir, n)
            req, why, op, size = None, None, "?", 0
            try:
                size = os.lstat(path).st_size
                why = unreadable(path)
                if why is None:
                    req = json.load(open(path))
                    if not isinstance(req, dict):
                        req, why = None, "bad request: not a JSON object"
                elif not os.path.islink(path) and os.path.isfile(path):
                    with open(path, "rb") as f:           # only to name the op in the log
                        m = re.search(rb'"op"\s*:\s*"([a-z]{1,20})"', f.read(4096))
                    op = m.group(1).decode() if m else op
            except (OSError, ValueError):
                req, why = None, why or "bad request: not readable JSON"
            try:
                os.rmdir(path) if os.path.isdir(path) and not os.path.islink(path) else os.unlink(path)
            except OSError:
                stuck.add(n)
            if req is None:       # answered and logged, never dropped: the client would wait in vain
                log(agent, op, "request of %d bytes refused: %s" % (size, why.split(":")[0]), 2, 0, why)
                answer(re.sub(r"[^0-9a-f]", "", n[:-5])[:32] or "x", 2, "ERROR: " + why)
                continue
            rid = re.sub(r"[^0-9a-f]", "", str(req.get("id", "")))[:32] or "x"
            t0 = time.time()
            try:
                code, out, detail = handle(agent, board, req)
            except Exception as e:  # fail closed, keep serving
                code, out, detail = 70, "gateway error: %r" % (e,), str(req.get("op"))
            log(agent, str(req.get("op")), detail, code, int((time.time() - t0) * 1000), out)
            answer(rid, code, out)
        time.sleep(0.05)


if __name__ == "__main__":
    # One gateway per directory: a second one would race the first for every request.
    _lock = open(R + "/config.json")
    try:
        fcntl.flock(_lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        sys.exit("another gateway is already serving " + R)
    os.makedirs(STATE + "/ci", exist_ok=True)
    os.makedirs(os.path.dirname(DBFILE), exist_ok=True)
    # One gateway per board too: a board whose location was given may be named by another work
    # directory, and two teams on one board at once would both have a `lead`.
    _block = open(DBFILE + ".lock", "a")
    try:
        fcntl.flock(_block, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        sys.exit("another gateway is already serving the board " + DBFILE)
    write_state("gateway.pid", "%d\n" % os.getpid())     # for the boss; teardown.sh trusts the lock itself
    # Put the board into write-ahead mode once, before the agent threads open it. When they
    # raced to do it on a new board, the loser died with "database is locked" and that agent
    # was never answered.
    _init = sqlite3.connect(DBFILE, timeout=10)
    _init.execute("PRAGMA journal_mode = WAL")
    _init.executescript(MESSAGES_SCHEMA)      # the gateway's own tables; kept across restarts
    _init.close()
    if not os.path.exists(STATE + "/task.sha") or not os.path.exists(STATE + "/started"):
        write_state("task.sha", task_hash() + "\n")
        write_state("statements.json", json.dumps(STATEMENTS))
    elif pending_extend():
        sys.exit("config.json's task changed since this run last applied it: run harness/boss.sh extend first")
    print("gateway up for agents:", " ".join(AGENTS), flush=True)
    for a in AGENTS:
        threading.Thread(target=serve, args=(a,), daemon=True).start()
    watch()
