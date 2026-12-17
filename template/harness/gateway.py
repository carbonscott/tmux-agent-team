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
         archiverule -> (the lead only) set or take away the rule by which archive passes move a table's rows
                   off the board into its archive (archive_board.py; the board's table archive_rules)
         (the archive: a second SQLite file beside the board, attached read-only to the lead's connection
          as `archive`; a pass runs on its own thread every archive_interval_s and when the board's live
          data passes archive_size_bytes: see archiver)
         (journey: the board's table `journey`, the goal, the boss's plan, the work list and what has landed,
          kept by the gateway for every agent to read; see journey_refresh)
         relay  -> one JSON line to an endpoint of config.json "relays" (a process listening on a Unix
                   socket that takes one JSON line and returns one) and one line back, for an agent
                   whose profile has the relay knob
Every request is appended to records/gateway.jsonl. Standard library only.

  gateway.py                      serve the team (launch.sh starts it)
  gateway.py --relays check       the machine check of each relay endpoint, before launch (launch.sh);
                                  boss.sh shows what the gateway found with harness/relays.py
  gateway.py --ws-git AGENT ARGS  git ARGS in that agent's workspace, walled and read-only (selftest.sh;
                                  see ws_git)
"""
import fcntl
import hashlib
import json
import math
import os
import re
import selectors
import shlex
import shutil
import socket
import sqlite3
import stat
import subprocess
import sys
import threading
import time
import unicodedata
import uuid

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import archive_board  # noqa: E402
import conf  # noqa: E402
import profiles  # noqa: E402
try:        # glibc: every block of 1 MiB or more is mapped on its own and given back when it is freed.
    # Left to itself glibc raises that threshold after the first large free (up to 32 MiB) and keeps
    # what each thread freed for that thread: every agent that once sent a large message would keep
    # tens of MiB. M_MMAP_THRESHOLD (-3) set once fixes the threshold.
    import ctypes
    ctypes.CDLL("libc.so.6").mallopt(-3, 1 << 20)
except (ImportError, OSError, AttributeError):
    pass

R = conf.R
CFG = conf.cfg()
AGENTS = CFG["agents"]
# Where the run's files are (conf.py: config.json "paths", pinned at setup).
_P = conf.paths()
CENTRAL, STATE, DBFILE, WSDIR, TOOLS, RECDIR = (_P["central"], _P["state"], _P["board"], _P["workspaces"],
                                                _P["tools"], _P["records"])
RECORDS = RECDIR + "/gateway.jsonl"
ARCHIVE = conf.archive_of(DBFILE)        # the board's archive, beside it (archive_board.py)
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


def log(agent, op, detail, code, ms, out, err="", extra=None):
    # An accepted message is logged whole: this log is the only copy of it an archive keeps.
    whole = op == "msg" and code == 0
    rec = dict(ts=round(time.time(), 3), agent=agent, op=op, detail=detail if whole else detail[:4000], code=code,
               ms=ms, out=out[:1500])
    if err:
        rec["err"] = err[:1500]
    rec.update(extra or {})      # a relay call: the endpoint and the command, for the counts per endpoint
    with LOG_LOCK:
        with open(RECORDS, "a") as f:
            f.write(json.dumps(rec) + "\n")
    # the window shows a write's hash short, as records/gateway.jsonl keeps it whole
    shown = re.sub(r"(sha256:[0-9a-f]{12})[0-9a-f]{52}", "\\1\u2026", detail[:400]) if op == "relay" else detail[:400]
    print("%s %-4s %-6s code=%-3s %5dms  %s" % (time.strftime("%H:%M:%S"), agent, visible(op)[:20], code, ms,
                                                 visible(shown.replace("\n", " "))[:110]), flush=True)


# Nothing the gateway starts holds its terminal (in a run, the boss's tmux pane): every child gets
# /dev/null as its stdin, its stdout and stderr are captured, and the walls' --new-session leaves a
# walled command no controlling terminal. What a child writes reaches no one but the gateway.
def git(*args, cwd=None, timeout=None):
    try:
        p = subprocess.run(["git", *args], cwd=cwd, stdin=subprocess.DEVNULL, capture_output=True, text=True,
                           env=GITENV, timeout=timeout)
    except subprocess.TimeoutExpired:
        return 1, "git timed out"
    return p.returncode, (p.stdout + p.stderr).strip()


# An agent's workspace is the agent's to write, its .git included, and git honours what a repository
# says: commands it names (core.fsmonitor, a filter through .gitattributes, a hook through
# core.hooksPath) and another folder to read (core.worktree, a commondir file, a .git file). So the
# gateway, as the owner, never runs git on a workspace itself (not relay code: push, mr, precheck and
# selftest.sh have done so since before the relay). git runs there walled, in the checks' sandbox with
# the workspace alone at /work and read-only (every git command run there only reads): what such a
# command does changes nothing in the workspace (not .claude, not .git/config, which the agent's own
# sandbox keeps from it), and no other folder of this machine can be read. central.git, a private
# clone of it and the merge job's trees are the gateway's own: git runs on them as before, with no
# global or system configuration (GITENV).
def walls():
    """bwrap up to its binds: a throwaway root with the system's folders read-only, nothing else."""
    cmd = ["bwrap", "--ro-bind", "/usr", "/usr"]
    for d in ("/lib", "/lib64", "/lib32", "/bin", "/sbin"):
        if os.path.islink(d):
            cmd += ["--symlink", os.readlink(d), d]
        elif os.path.isdir(d):
            cmd += ["--ro-bind", d, d]
    return cmd + ["--ro-bind", "/etc", "/etc", "--dev", "/dev", "--proc", "/proc", "--tmpfs", "/tmp"]


def in_ws(agent):
    """bwrap's arguments to run a command in an agent's workspace, walled: no network, the workspace
    at /work and read-only, git with no configuration but the repository's own (which is all it can
    then misuse), and no environment of the gateway's: PATH, a HOME that does not exist, git's own
    settings. (--bind then --remount-ro is bwrap's --ro-bind, in the form tests' stand-in reads.)"""
    return walls() + ["--bind", "%s/%s" % (WSDIR, agent), "/work", "--remount-ro", "/work", "--chdir", "/work",
                      "--unshare-net", "--unshare-pid", "--unshare-ipc", "--die-with-parent", "--new-session",
                      "--clearenv", "--setenv", "HOME", "/nonexistent",
                      "--setenv", "PATH", "/usr/local/bin:/usr/bin:/bin",
                      "--setenv", "GIT_CONFIG_GLOBAL", "/dev/null", "--setenv", "GIT_CONFIG_NOSYSTEM", "1",
                      "--setenv", "GIT_TERMINAL_PROMPT", "0"]


HEX = re.compile(r"[0-9a-f]{40}|[0-9a-f]{64}")      # a commit id (sha1 or sha256), always used with fullmatch


def ws_git(agent, *args, timeout=120, cap=1 << 20, script='exec git "$@"'):
    """git in an agent's workspace, walled: (exit status, stdout and stderr), as git() gives them.
    What the repository names may still make it talk without end (a hook writing to stderr): each
    stream is read up to cap bytes, and then, or after timeout, the command is stopped. script is the
    shell text run there, args its "$@" (branch_line runs two git commands in one call)."""
    p = subprocess.Popen(in_ws(agent) + ["sh", "-c", script, "git", *args],
                         stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    got, end, sel = {p.stdout: bytearray(), p.stderr: bytearray()}, time.monotonic() + timeout, selectors.DefaultSelector()
    for f in got:
        sel.register(f, selectors.EVENT_READ)
    over = False
    try:
        while sel.get_map() and not over:
            left = end - time.monotonic()
            ready = sel.select(left) if left > 0 else []
            if not ready:
                p.kill()
                return 1, "git timed out"
            for key, _ in ready:
                b = os.read(key.fd, 1 << 16)
                if not b:
                    sel.unregister(key.fileobj)
                got[key.fileobj] += b
                over = over or len(got[key.fileobj]) > cap
        if over:
            p.kill()
        rc = p.wait()
    finally:
        sel.close()
        p.stdout.close()
        p.stderr.close()
    text = lambda b: bytes(b[:cap]).decode(errors="replace")
    return (1 if over else rc), (text(got[p.stdout]) + text(got[p.stderr])).strip()


def ws_fetch(agent, ref, cwd):
    """Fetch ref from an agent's workspace into the repository at cwd (central.git, or a private
    clone of it). git documents upload-pack, the side that reads the workspace, as one that "tries to
    be safe to run even in untrusted .git directories" (git-upload-pack(1), GIT_NO_LAZY_FETCH); still it
    runs walled,
    on the workspace's own .git folder only (--strict: no .git file, no other folder is looked for),
    and the path the fetch names is never read here (the wrapper ignores it). What comes back is a
    pack, checked object by object (transfer.fsckObjects) before it is kept."""
    up = shlex.join(in_ws(agent) + ["sh", "-c", "exec git upload-pack --strict .git"])
    return git("-c", "transfer.fsckObjects=true", "fetch", "--no-tags", "--quiet", "--upload-pack=" + up,
               "%s/%s" % (WSDIR, agent), ref, cwd=cwd, timeout=600)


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


# ------------------------------------------------------------ your branch
# `team status`, `team wait` and the brief after a compaction tell an agent about the work it holds that
# nobody else has: the commits reachable from its workspace's HEAD that are not on central.git's main.
# The workspace is read only walled (ws_git); "on main" is decided in central.git, the gateway's own.
# The workspace's origin/main is never used (it may be stale, or whatever the agent made it): the walk
# there stops at main's own commits that it holds (hints, --ignore-missing), and what it returns is
# checked against main's whole commit set. The age is the oldest such commit's committer time (the
# agent sets it: the line informs, nothing depends on it). On any failure there is no line.
BRANCH_CAP = 200      # commits walked in the workspace, at most; past it the line says "at least"
BRANCH_HINTS = 300    # main's first-parent commits handed to the walk as stops
BRANCH_S = 2          # seconds the walled walk may take
_MAIN = {}            # main's commit id -> (the set of main's commits, the hints), the last one only
_MAIN_LOCK = threading.Lock()


def age_text(secs):
    """An age in the units s, min, h and d: "45 s", "40 min", "3 h 12 min", "2 d 4 h"."""
    s = max(0, int(secs))
    if s < 60:
        return "%d s" % s
    m = s // 60
    if m < 60:
        return "%d min" % m
    h, m = divmod(m, 60)
    if h < 24:
        return "%d h" % h + (" %d min" % m if m else "")
    d, h = divmod(h, 24)
    return "%d d" % d + (" %d h" % h if h else "")


def main_commits():
    """(main's id, the set of its commits, the hints), read in central.git and kept per main id; None
    when main cannot be read."""
    rc, mid = git("rev-parse", "--verify", "--quiet", "refs/heads/main^{commit}", cwd=CENTRAL, timeout=5)
    if rc or not HEX.fullmatch(mid):
        return None
    with _MAIN_LOCK:
        got = _MAIN.get(mid)
    if got:
        return (mid,) + got
    rc, out = git("rev-list", mid, cwd=CENTRAL, timeout=10)
    rc2, out2 = git("rev-list", "--first-parent", "--max-count=%d" % BRANCH_HINTS, mid, cwd=CENTRAL, timeout=5)
    ids, hints = set(out.split()), out2.split()
    if rc or rc2 or not all(HEX.fullmatch(x) for x in hints) or mid not in ids:
        return None
    with _MAIN_LOCK:
        _MAIN.clear()
        _MAIN[mid] = (ids, hints)
    return mid, ids, hints


def branch_line(agent, only_work=False):
    """The line "your branch: N commits not on main, ..." for an agent, or None: when there is no
    unsubmitted work and only_work is set, and on any failure (a broken or hostile workspace, a slow
    walk, an unreadable main): the reply then goes without it."""
    try:
        m = main_commits()
        if m is None:
            return None
        _, ids, hints = m
        # HEAD is checked first: --ignore-missing (for the hints the clone lacks) would skip a broken HEAD too
        rc, out = ws_git(agent, "rev-list", "--ignore-missing", "--max-count=%d" % (BRANCH_CAP + 1), "--format=%ct",
                         "HEAD", "--not", *hints, "--", timeout=BRANCH_S, cap=64 << 10,
                         script='git rev-parse --verify --quiet "HEAD^{commit}" && exec git "$@"')
        if rc or not HEX.fullmatch(out.split("\n", 1)[0]):
            return None
        walk = re.findall(r"(?m)^commit ([0-9a-f]{40}|[0-9a-f]{64})\n(\d{1,12})$", out)
        more = len(walk) > BRANCH_CAP
        mine = [int(t) for c, t in walk[:BRANCH_CAP] if c not in ids]
        n = len(mine)
        if n == 0 and more:     # the walk stopped at its cap among main's commits: what is older, it did not see
            return None if only_work else ("your branch: no commit of yours alone among the newest %d; older ones "
                                           "were not counted" % BRANCH_CAP)
        if n == 0:
            return None if only_work else "your branch: 0 commits not on main"
        age = age_text(time.time() - min(mine))
        return "your branch: %s%d commit%s not on main, %s old: %s yours alone until `team mr` lands %s" % (
            "at least " if more else "", n, "" if n == 1 else "s",
            age if n == 1 else "the oldest " + age, "it is" if n == 1 else "they are", "it" if n == 1 else "them")
    except Exception:
        return None


def status_text(agent, branch=None):
    left, got = time_left(), landed()
    lines = ["you: %s" % agent] + ([branch] if branch else []) + [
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
BARE_ANALYZE = re.compile(r"\s*analyze\s*;?\s*", re.I)    # the lead's: run as ANALYZE main (Board.run)
READ_PRAGMAS = {"table_info", "table_xinfo", "table_list", "index_list", "index_info", "foreign_key_list"}
# Tables only the gateway writes. Everyone may read them; nobody, the lead included, may write,
# alter, drop, index or put a trigger on them through `team sql`.
JOURNEY = conf.journey_on()      # config.json "journey" (default on), read when the gateway starts
GATEWAY_TABLES = {"messages", "message_reads", "archive_rules"} | ({conf.JOURNEY_TABLE} if JOURNEY else set())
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
CREATE TABLE IF NOT EXISTS archive_rules (
  tbl TEXT PRIMARY KEY,             -- a table of the lead's
  rule TEXT NOT NULL,               -- an SQL condition on it: the rows an archive pass moves (team archive-rule)
  ts TEXT                           -- when it was set (UTC)
);
"""
JOURNEY_SCHEMA = """
CREATE TABLE IF NOT EXISTS journey (
  item TEXT PRIMARY KEY,            -- goal, plan, worklist or landed
  body TEXT NOT NULL,
  ts REAL NOT NULL                  -- when the item last changed (Unix time)
);
"""
JOURNEY_COLS = ["item", "body", "ts"]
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
        # The lead's connection is opened by URI, so that the archive can be attached read-only (a read-only
        # file in it takes no write lock when a request begins, so it never holds up a pass)
        c = self.conn = (sqlite3.connect(archive_board.uri(DBFILE), uri=True, timeout=10, isolation_level=None)
                         if agent == "lead" else sqlite3.connect(DBFILE, timeout=10, isolation_level=None))
        c.execute("PRAGMA journal_mode = WAL")
        c.execute("PRAGMA busy_timeout = 8000")
        c.execute("PRAGMA trusted_schema = ON")          # lets DEFAULT (me()) work
        page = c.execute("PRAGMA page_size").fetchone()[0]
        c.execute("PRAGMA max_page_count = %d" % (conf.setting("db_cap_bytes") // page))
        c.create_function("me", 0, lambda: agent)
        c.set_authorizer(self.authorize)
        c.set_progress_handler(lambda: 1 if self.deadline and time.time() > self.deadline else 0, 20000)
        self.archived, self.archive_error = False, None
        self.attach_archive()
        self.internal = False

    def attach_archive(self):
        """The lead's connection: the archive attached read-only as `archive`, once it can be: the gateway
        makes it at start, or once it can open it (archive_open). Tried again before each of the lead's
        requests until it is attached. Nobody may ATTACH or DETACH through team sql."""
        if self.agent != "lead" or self.archived or not ARCHIVE_READY.is_set() or not os.path.exists(ARCHIVE):
            return self.archived
        inside, self.internal = self.internal, True
        try:
            self.conn.execute("ATTACH DATABASE ? AS archive", (archive_board.uri(ARCHIVE, ro=True),))
            try:        # a file that is not a database would fail every query of the lead's
                self.conn.execute("SELECT count(*) FROM archive.sqlite_master").fetchone()
            except sqlite3.Error:
                self.conn.execute("DETACH DATABASE archive")
                raise
            self.archived, self.archive_error = True, None
        except sqlite3.Error as e:
            if str(e) != self.archive_error:
                print("the archive %s was not attached for the lead: %s" % (ARCHIVE, e), flush=True)
            self.archive_error = str(e)
        finally:
            self.internal = inside
        return self.archived

    def authorize(self, action, arg1, arg2, dbname, source):
        if self.internal:
            return A.SQLITE_OK
        if action in NOBODY or (action == A.SQLITE_FUNCTION and arg2 == "load_extension"):
            return A.SQLITE_DENY
        if action == A.SQLITE_PRAGMA:
            return A.SQLITE_OK if arg1 in READ_PRAGMAS else A.SQLITE_DENY
        # the archive (the lead's only) is read and nothing else: no write, no schema change, by anyone
        if (dbname == "archive" or (action == A.SQLITE_ALTER_TABLE and arg1 == "archive")) and \
                action not in (A.SQLITE_READ, A.SQLITE_SELECT):
            return A.SQLITE_DENY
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
                if self.agent == "lead" and BARE_ANALYZE.fullmatch(st):
                    st = "ANALYZE main"     # a bare ANALYZE would write into the archive too, which is read-only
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
                       "request already runs as one transaction. The messages, message_reads and archive_rules "
                       "tables are read-only for everyone: send with `team msg`, read with `team inbox`; the lead "
                       "sets an archive rule with `team archive-rule`." +
                       (" The journey table (the run's goal, the boss's plan, the work list and what has "
                        "landed) is read-only for everyone too: only the gateway writes it. To raise a gap "
                        "or a doubt about the whole, post it in the lead's notes table or `team msg lead`."
                        if JOURNEY else ""))
            elif "full" in msg:
                msg = "the board is at its size limit; writes are refused"
            if self.agent == "lead" and re.search(r"archive", q, re.I) and "not allowed" in msg:
                msg += (" The archive (archive.<table>) is read-only: copy rows back with INSERT INTO <table> "
                        "(<columns>) SELECT <columns> FROM archive.<table> WHERE ...")
            elif self.agent != "lead" and re.search(r"(?i)\b(?:no such (?:table|column)|unknown database):?\s*\"?archive\b",
                                                    msg):
                msg += ("\nThe archive (the rows moved off the board) is the lead's to read, not a helper's. Ask the "
                        "lead for what you need: team msg lead \"<which rows, and why>\"")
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
    rc, head = ws_git(agent, "rev-parse", "HEAD")      # walled: see ws_git
    if rc or not HEX.fullmatch(head):     # a commit id, as it goes on the gateway's own git command lines
        return 1, "push failed: " + head, None
    rc, out = ws_fetch(agent, "+HEAD:refs/heads/agent/%s" % agent, CENTRAL)
    if rc:
        return 1, "push failed: " + out, None
    msg = "pushed %s to branch agent/%s" % (head[:10], agent)
    rc, dirty = ws_git(agent, "status", "--porcelain")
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
    cmd = walls()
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
        p = subprocess.run(cmd, stdin=subprocess.DEVNULL, capture_output=True, text=True,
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


# ------------------------------------------------------------------ journey
# With config.json "journey" on (the default) the board holds a gateway-owned table `journey`: the
# run's goal, the boss's plan, the work list and what has landed. Every agent reads it with
# `team sql`; no agent writes it (GATEWAY_TABLES). The gateway writes it through a gateway-owned
# transaction, as it writes `messages`, at start, after every accepted merge and every extend, and
# when config.json or BOSS.md change (watch).
PLAN_MAX = 256 << 10
_journey_seen = {}


def journey_setup():
    """At start: make the table (journey on), or take it away again (journey off, and the table is the
    gateway's: a board that outlives its run may hold one from a run that had it on)."""
    c = sqlite3.connect(DBFILE, timeout=10)
    try:
        cols = [r[1] for r in c.execute("PRAGMA table_info(journey)")]
        if JOURNEY:
            if cols and cols != JOURNEY_COLS:
                sys.exit("the board already has a table `journey` that is not the gateway's (columns %s). Rename it, "
                         "or set \"journey\": false in config.json." % ", ".join(cols))
            c.executescript(JOURNEY_SCHEMA)
        elif cols == JOURNEY_COLS:
            c.execute("DROP TABLE journey")
            c.commit()
    finally:
        c.close()


def journey_goal():
    try:
        g = json.load(open(R + "/config.json")).get("goal", "")
    except (OSError, ValueError, AttributeError):
        g = CFG.get("goal", "")
    return g if isinstance(g, str) else ""


def journey_plan():
    """The boss's plan: BOSS.md of the work directory, whole (up to PLAN_MAX bytes); empty when absent."""
    try:
        with open(R + "/BOSS.md", "rb") as f:
            raw = f.read(PLAN_MAX + 1)
    except OSError:
        return ""
    text = raw[:PLAN_MAX].decode("utf-8", "replace").replace("\0", "")
    return text + ("\n[BOSS.md goes on; the board holds only its first %d KiB]\n" % (PLAN_MAX >> 10)
                   if len(raw) > PLAN_MAX else "")


def journey_landed():
    got = landed()
    lines = ["done on main (%d/%d): %s" % (len(got), len(STATEMENTS), " ".join(got) or "-"),
             "still open: %s" % (" ".join(s for s in STATEMENTS if s not in got) or "-"),
             "main: %s" % git("rev-parse", "--short", "refs/heads/main", cwd=CENTRAL)[1],
             "what landed, newest first:"]
    rc, log = git("log", "--first-parent", "-n", "30", "--format=%h %s", "refs/heads/main", cwd=CENTRAL)
    if not rc:
        lines += ["  " + re.sub(r"[^\x20-\x7e]", " ", l)[:160] for l in log.splitlines()]
    return "\n".join(lines)


JOURNEY_ITEMS = {"goal": journey_goal, "plan": journey_plan, "worklist": checks_text, "landed": journey_landed}


def journey_refresh(*items):
    """Write these items of the journey (all of them when none is named), each only if it changed.
    Never raises: the journey must not stop a merge or the watch loop."""
    if not JOURNEY:
        return
    b = None
    try:
        rows = {k: JOURNEY_ITEMS[k]() for k in (items or JOURNEY_ITEMS)}
        b = Board("gateway")

        def put():
            for k, body in rows.items():
                b.conn.execute("INSERT INTO main.journey(item, body, ts) VALUES (?, ?, ?) ON CONFLICT(item) DO UPDATE "
                               "SET body = excluded.body, ts = excluded.ts WHERE body != excluded.body",
                               (k, body, round(time.time(), 3)))
        b.own_tx(put)
    except Exception as e:
        print("journey not refreshed: %r" % (e,), flush=True)
    finally:
        if b is not None:
            b.conn.close()


def journey_watch():
    """Cheap, every round of watch(): two stat calls. The goal (config.json) and the plan (BOSS.md)
    are written again only when their file changed."""
    if not JOURNEY:
        return
    changed = []
    for item, path in (("goal", R + "/config.json"), ("plan", R + "/BOSS.md")):
        try:
            st = os.stat(path)
            sig = (st.st_mtime_ns, st.st_size)
        except OSError:
            sig = None
        if _journey_seen.get(item, False) != sig:
            if item in _journey_seen:
                changed.append(item)
            _journey_seen[item] = sig
    if changed:
        journey_refresh(*changed)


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
            journey_refresh("worklist", "landed")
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
    rc, head = ws_git(agent, "rev-parse", "HEAD")      # walled: see ws_git
    if rc or not HEX.fullmatch(head):
        return 1, "precheck failed: " + head
    _, main = git("rev-parse", "refs/heads/main", cwd=CENTRAL)
    _, dirty = ws_git(agent, "status", "--porcelain")
    msg = "precheck of your HEAD %s against main %s%s" % (head[:10], main[:10], (
        "\nWARNING: uncommitted changes are not part of it:\n" + dirty[:600]) if dirty else "")
    no = msg + "\nPRECHECK FAILED: the merge job would reject this now (nothing was landed).\n"
    tree = "%s/ci/pre-%s" % (STATE, uuid.uuid4().hex[:12])
    try:
        rc, out = git("clone", "-q", "--shared", "--no-checkout", CENTRAL, tree)
        if not rc:
            rc, out = git("checkout", "-q", "--detach", main, cwd=tree)
        if not rc:
            rc, out = ws_fetch(agent, head, tree)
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
    # --all shows the messages still on the board: an archive pass moves one that was read, and is older
    # than archive_interval_s, into the archive (archive_board.py), which only the lead reads
    gone = "once read and %s old, a message moves to the archive%s" % (
        age_text(float(conf.setting("archive_interval_s"))),
        ": team sql \"SELECT * FROM archive.messages\"" if board.agent == "lead" else
        ", which only the lead reads: ask the lead for one")
    if not rows:
        return 0, ("no messages to or from you on the board (%s)" % gone if everything else "no unread messages"), "inbox"
    out = ["#%d %s UTC  %s -> %s:\n  %s" % (i, ts, snd, rcp, visible(body).replace("\n", "\n  "))
           for i, ts, snd, rcp, body in rows]
    if not everything:
        out.append("(%d message%s, now marked read; team inbox --all shows the messages to or from you still on the "
                   "board: %s)" % (len(rows), "" if len(rows) == 1 else "s", gone))
    return 0, "\n".join(out)[-20000:], "inbox --all" if everything else "inbox"


# ------------------------------------------------------------------ archive
# The board's archive (archive_board.py says what a pass moves, and how it loses nothing on a crash). The
# lead declares, per table, which rows may leave the board (`team archive-rule`); messages leave once read.
ARCHIVE_CLOCK = STATE + "/archive_clock"     # the slot of the last interval pass: a restart keeps the cadence
ARCHIVE_READY = threading.Event()            # the archive file and its tables exist (archive_open)
RULE_FORM_S = 10.0                           # team archive-rule: each form of a rule is checked within this
ARCHIVE_RETRY_S = (5, 300)                   # an archive that cannot be opened: tried again after 5 s, then
                                             # twice as long each time, at most 300 s


def archive_setup():
    """At start, before any agent is served: the rules' table is the gateway's (a board whose own table of
    that name is not is refused, as with journey), the archive file and its tables exist (the lead's
    connection attaches it), and a pass that a crash left half done is finished."""
    c = sqlite3.connect(DBFILE, timeout=10)
    try:
        cols = [r[1] for r in c.execute("PRAGMA table_info(archive_rules)")]
    finally:
        c.close()
    if cols != archive_board.RULES_COLS:
        sys.exit("the board already has a table `archive_rules` that is not the gateway's (columns %s). Rename it."
                 % ", ".join(cols))
    archive_open(ARCHIVE_RETRY_S[0])


def archive_open(retry_s):
    """The archive file and its tables (archive_board.prepare: waiting 5 s at most for another pass's lock),
    then a pass that stopped part way put right. True when the archive is open. Never raises: when it cannot
    be opened (a long --once holds its lock, the file is not a database) the team is served anyway, the
    window and records/archive.jsonl ("why": "prepare", with "error") say so, and the archiver tries again
    after retry_s; no pass runs meanwhile, and the lead's connection has no `archive` until it opens."""
    try:
        archive_board.prepare(DBFILE, ARCHIVE, lock_wait=5)
    except Exception as e:
        line = dict(ts=round(time.time(), 3), why="prepare", used_bytes=None, limit=int(conf.setting("archive_size_bytes")),
                    moved={}, error=("%s: %s" % (type(e).__name__, e))[:300])
        print("%s ARCHIVE NOT OPEN (%s: %s): the team is served, but no archive pass runs until it opens, and the "
              "lead's connection has no `archive` meanwhile; tried again in %d s. A file that is not a database: move "
              "%s aside (keep it: it holds the archived rows), and the gateway makes a new one."
              % (time.strftime("%H:%M:%S"), type(e).__name__, e, retry_s, ARCHIVE), flush=True)
        try:
            archive_board.append(RECDIR + "/archive.jsonl", line)
        except OSError as e2:
            print("archive trouble not recorded: %s" % e2, flush=True)
        return False
    if not ARCHIVE_READY.is_set():
        print("%s archive open: %s" % (time.strftime("%H:%M:%S"), ARCHIVE), flush=True)
    ARCHIVE_READY.set()
    archive_pass("recover", recover_only=True, lock_wait=5)
    return True


def archive_pass(why, recover_only=False, lock_wait=300):
    """One pass, appended to records/archive.jsonl (a recovery only when it had something to do) and shown in
    the window. Never raises: a failed pass is logged with its error, and the clock goes on."""
    limit = int(conf.setting("archive_size_bytes"))
    try:
        line = archive_board.run_pass(DBFILE, ARCHIVE, why, AGENTS, float(conf.setting("archive_interval_s")),
                                      limit, float(conf.setting("sql_timeout_s")), lock_wait=lock_wait,
                                      recover_only=recover_only)
    except Exception as e:
        line = dict(ts=round(time.time(), 3), why=why, used_bytes=None, limit=limit, moved={}, error=repr(e)[:300])
    if recover_only and not (line.get("recovered") or line.get("error")):
        return line
    try:
        archive_board.append(RECDIR + "/archive.jsonl", line)
    except OSError as e:
        print("archive pass not recorded: %s" % e, flush=True)
    print("%s archive pass (%s): moved %s; live data %s -> %s bytes%s%s" % (
        time.strftime("%H:%M:%S"), why, json.dumps({k: v for k, v in line["moved"].items() if v}) or "{}",
        line.get("used_bytes"), line.get("after_bytes"), "; errors: %s" % json.dumps(line["errors"])[:200]
        if line.get("errors") else "", "; FAILED: " + line["error"] if line.get("error") else ""), flush=True)
    return line


def archiver():
    """The archive passes, on a thread of their own, so that nothing else the gateway does holds them up:
    every archive_interval_s on a fixed cadence (archive_board.Clock), whatever the run's state (paused or
    over, too), and a size pass when the board's live data passes archive_size_bytes (backing off while it
    stays over: archive_board.Clock.size_due). A size pass does not move the interval's cadence. It never
    ends: an archive that cannot be opened is tried again (archive_open), and anything that fails here is
    shown in the window, waited out (1 s, then twice as long each time up to 60 s) and gone on from."""
    clock = probe = said = None
    retry, back = ARCHIVE_RETRY_S[0], 1.0
    while True:
        try:
            if not ARCHIVE_READY.is_set():      # archive_setup (or the last try) said when it is tried again
                time.sleep(retry)
                retry = min(retry * 2, ARCHIVE_RETRY_S[1])
                if not archive_open(retry):
                    continue
                retry = ARCHIVE_RETRY_S[0]
            if clock is None:
                clock = archive_board.Clock(ARCHIVE_CLOCK, conf.setting("archive_interval_s"),
                                            int(conf.setting("archive_size_bytes")))
            if clock.error != said:
                said = clock.error
                print("%s ARCHIVE CLOCK: %s" % (time.strftime("%H:%M:%S"), said) if said else
                      "%s archive clock: %s is written again" % (time.strftime("%H:%M:%S"), ARCHIVE_CLOCK), flush=True)
            slot = clock.due(time.time())
            if slot is not None:
                archive_pass("interval")
                clock.done(slot)
                continue
            if probe is None:
                probe = sqlite3.connect(archive_board.uri(DBFILE, ro=True), uri=True, timeout=10, isolation_level=None)
            used = archive_board.live_bytes(probe)
            if clock.size_due(used, time.time()):
                line = archive_pass("size")
                clock.size_done(line.get("after_bytes") or used, time.time())
            back = 1.0
        except Exception as e:      # the passes must go on: nothing ends this thread
            print("%s archive: %s: %s (the archiver goes on in %g s)" % (time.strftime("%H:%M:%S"), type(e).__name__,
                                                                         e, back), flush=True)
            if probe is not None:
                try:
                    probe.close()
                except Exception:
                    pass
            probe = None
            time.sleep(back)
            back = min(back * 2, 60.0)
            continue
        time.sleep(max(0.05, min(float(conf.timing("watch_s")), clock.next_slot() - time.time())))


def do_archive_rule(agent, board, req):
    """team archive-rule: the lead sets, takes away or lists the rule by which archive passes move a table's
    rows off the board. A rule is checked before it is stored (archive_board.check_rule)."""
    tbl = req.get("table") if isinstance(req.get("table"), str) else ""
    rule = req.get("rule") if isinstance(req.get("rule"), str) else ""
    drop = bool(req.get("remove"))
    detail = ("%s %s" % (tbl, "--remove" if drop else rule)) if tbl else "(list)"
    if agent != "lead":
        return 2, ("archive rules are the lead's: only the lead sets them. Rows the lead's rules match move to the "
                   "archive, which only the lead reads; to get one back, ask: team msg lead \"<which rows>\""), detail
    every = "every %g s" % float(conf.setting("archive_interval_s"))
    if not tbl:
        rows = board.conn.execute("SELECT tbl, rule, ts FROM main.archive_rules ORDER BY tbl").fetchall()
        return 0, ("\n".join("%s: %s   (since %s UTC)" % (t, visible(r), ts) for t, r, ts in rows) or
                   "no archive rules yet") + "\n(archive passes run %s, and when the board passes %d bytes)" % (
                       every, int(conf.setting("archive_size_bytes"))), detail
    if drop:
        n = board.own_tx(lambda: board.conn.execute("DELETE FROM main.archive_rules WHERE lower(tbl) = lower(?)",
                                                    (tbl,)).rowcount)
        if not n:
            return 1, "there is no archive rule for %s" % tbl, detail
        return 0, ("archive rule for %s taken away: no more of its rows move. What was archived stays in the archive."
                   % tbl), detail
    # the gateway answers within the client's wait (bin/team: 40 s): the rule's two forms within
    # min(sql_timeout_s, RULE_FORM_S) each, the board's lock for storing it (busy_timeout 8 s), the archive's
    # lock for its table (5 s: else the next pass makes it); 2 x 10 + 8 + 5 = 33 s at most, and a little work
    code, name, n = archive_board.check_rule(DBFILE, tbl, rule, limit_s=min(float(conf.setting("sql_timeout_s")),
                                                                            RULE_FORM_S))
    if code:
        return code, "REFUSED: %s. Nothing was changed." % n, detail

    def put():
        board.conn.execute("DELETE FROM main.archive_rules WHERE lower(tbl) = lower(?)", (name,))
        board.conn.execute("INSERT INTO main.archive_rules(tbl, rule, ts) VALUES (?, ?, datetime('now'))",
                           (name, rule.strip()))
    board.own_tx(put)
    try:        # its table in the archive now, so that archive.<table> can be read at once
        archive_board.prepare(DBFILE, ARCHIVE, lock_wait=5)
    except Exception as e:
        print("archive table for %s not made yet: %r" % (name, e), flush=True)
    return 0, ("archive rule for %s: %s\nIt matches %d live row%s now. Archive passes run %s (and when the board "
               "passes its size limit) and move every row it matches then. Read moved rows with team sql \"SELECT * "
               "FROM archive.%s\"." % (name, rule.strip(), n, "" if n == 1 else "s", every, name)), detail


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
        journey_watch()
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
        if live:        # no gateway serves otherwise; the next one writes the journey when it starts
            journey_refresh()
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


# -------------------------------------------------------------------- relay
# `team relay`: an agent with the relay knob sends one request to an endpoint the boss started,
# a process listening on a Unix socket that takes one JSON line and returns one. Only the gateway
# opens the socket; the sandbox keeps the agents' shells away from it. Endpoints are read once,
# here: adding one needs a relaunch. Everything in a request, and everything an endpoint answers,
# is checked here before it is used.
RELAYS = conf.relays()
RELAY_DEFAULT_S = 100     # a call's length unless the agent asks for more, up to the endpoint's timeout_s
RELAY_GRACE_S = 15        # the gateway waits this much longer than the call, then cuts it off
PROBE_S, PROBE_WAIT_S = 5, 20     # the machine check (and status): its command's timeout; the gateway's wait
DOWN, CUT = 69, 124       # exit statuses: the endpoint is not answering (2 already means refused); timed out
ROOM = 64 << 10           # what a request file may hold beyond the line sent on (its id, op, endpoint)
NOT_ANSWERING = "relay %s is not answering: the boss must start its session.\n"
OUT_OF_STEP = "its answers are out of step with its requests: the boss must restart its session"
# The machine check: the ids of the machine the endpoint's commands run on. A session that lands
# on this machine would be a way out of every sandbox, so it is refused; the boot id also catches
# a container on this machine's kernel.
PROBE = ('echo "machine-id: $(cat /etc/machine-id 2>/dev/null || cat /var/lib/dbus/machine-id 2>/dev/null)"; '
         'echo "boot-id: $(cat /proc/sys/kernel/random/boot_id 2>/dev/null)"')
RELAY_LOCK = threading.Lock()      # state/relays.json
# One message over 1 MiB parsed at a time, across every agent (BIG): a large request is read, parsed
# and made into the line for its endpoint under BIG, and a large answer is parsed and written for the
# agent under it. Parsing costs several times a message's size (one wide character makes Python store
# each character of a string in 4 bytes), so with caps up to 256 MiB the worst case is one such
# message, not one per agent. Nothing is waited for under BIG (not the endpoint, not its answer): a
# call that waits keeps only its line, or the bytes of its answer, once their size. A request over
# 1 MiB that is refused whatever the rest of it holds (not a relay request from an agent with the knob,
# or over its endpoint's cap) is refused at once, without BIG.
BIG = threading.Lock()
_big = threading.local()
# What one call may wait for its turn, in all: for its endpoint (another call's machine check holds
# it) and for BIG (another agent's large message being parsed), before the call and again for a
# large answer. serve() gives each request its own. bin/team counts on it (relay_wait): a call of t s
# takes at most TURN_S + a machine check (PROBE_WAIT_S) + the call (t + RELAY_GRACE_S) + 5 s to write
# the answer, t + 20 + 20 + 15 + 5 = t + 60 s: 600 s at the largest t, 540, large messages included.
TURN_S = 20
BUSY = "busy: another agent's message over 1 MiB is being handled; send yours again in a minute"


def turn(lock, spare=0.0):
    """Take lock, waiting at most spare seconds (time this call may wait anyway) and then what is left
    of its TURN_S, which that part of the wait uses up. False when it did not come in time."""
    t0, left, spare = time.monotonic(), getattr(_big, "turn", TURN_S), max(0.0, spare)
    got = lock.acquire(timeout=spare + left)
    _big.turn = max(0.0, left - max(0.0, time.monotonic() - t0 - spare))
    return got


def big_take(spare=0.0):
    """This thread's message is a large one: wait for BIG (once), as turn() does. False if it is
    not free in time."""
    if not getattr(_big, "held", False):
        if not turn(BIG, spare):
            return False
        _big.held = True
    return True


def big_give():
    if getattr(_big, "held", False):
        _big.held = False
        BIG.release()

for _n, _e in RELAYS.items():
    # state, one of four names everywhere (window, launch.sh, boss.sh): unchecked (not served until a
    # check succeeds; the reason says why), up, down (no answer: checked again on the next call) or
    # refused (this machine: for the life of the gateway)
    _e.update(name=_n, cap=int(_e["max_transfer_mib"] * (1 << 20)), state="unchecked", why="not checked yet",
              ident=None, lock=threading.Lock())


def ids_of(text):
    """{"machine-id": {...}, "boot-id": {...}}: every id named in text's lines, in lower case without
    dashes. All of them count: one that matches this machine's is enough to refuse."""
    out = {}
    for line in text.splitlines():
        m = re.fullmatch(r"\s*(machine-id|boot-id):\s*([0-9A-Fa-f-]{8,64})\s*", line)
        if m:
            out.setdefault(m.group(1), set()).add(m.group(2).replace("-", "").lower())
    return out


def this_machine():
    """This machine's ids, found as PROBE finds an endpoint's."""
    text = ""
    for k, files in (("machine-id", ("/etc/machine-id", "/var/lib/dbus/machine-id")),
                     ("boot-id", ("/proc/sys/kernel/random/boot_id",))):
        for f in files:
            try:
                text += "%s: %s\n" % (k, open(f).read().strip())
                break
            except OSError:
                continue
    return ids_of(text)


HERE = this_machine()


def sock_id(path):
    """Which socket the path is now (a restarted session makes a new one), or None when it is not
    itself a socket: a link is never followed, though connect() would follow it."""
    try:
        st = os.lstat(path)
    except (OSError, ValueError):
        return None
    return (st.st_dev, st.st_ino, st.st_ctime_ns) if stat.S_ISSOCK(st.st_mode) else None


def relay_knob(agent):
    """The sender's profile has the relay knob. config.json is read now, so taking the knob away
    works at once; a profile that does not resolve grants nothing."""
    try:
        return bool(profiles.resolve(profiles.load_cfg(), agent)["relay"])
    except Exception:
        return False


def text(s):
    """s as text the agent's terminal can print: an endpoint's lone surrogates become ?."""
    return s.encode("utf-8", "replace").decode("utf-8")


def wire(cmd, args):
    """(id, line): one request for an endpoint, with a new id that its answer must carry."""
    rid = uuid.uuid4().hex
    return rid, (json.dumps(dict(id=rid, cmd=cmd, args=args)) + "\n").encode()


def forward(ep, rid, box, wait, ident=None):
    """Send one line to the endpoint and read one line back, all within wait seconds, reading no
    more than the endpoint's cap. box: a list that holds the line, taken out and let go of once it
    is sent (a call that waits for its answer keeps nothing of its request). ident: the socket the
    machine check saw; nothing is sent when the path names another one by then. rid: the id the
    answer must carry. Returns (answer, None) or (None, (kind, why)), kind one of down, lost (down
    once the line was sent), slow, big, bad, moved, astray, busy (an answer over 1 MiB that BIG was
    not free for in time: the rest of wait, then the rest of the call's TURN_S)."""
    if ident is None:           # no socket was checked: nothing is sent
        return None, ("moved", "no socket was checked at its path")
    end, line = time.monotonic() + wait, box.pop()
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    buf, sent = bytearray(), False
    try:
        s.settimeout(max(0.01, end - time.monotonic()))
        s.connect(ep["socket"])
        if sock_id(ep["socket"]) != ident:
            return None, ("moved", "its socket was replaced after the machine check")
        s.settimeout(max(0.01, end - time.monotonic()))
        s.sendall(line)
        sent, line = True, None
        try:
            s.shutdown(socket.SHUT_WR)
        except OSError:
            pass
        while True:
            left = end - time.monotonic()      # one deadline for the whole answer, however it trickles in
            if left <= 0:
                raise socket.timeout()
            s.settimeout(left)
            chunk = s.recv(1 << 16)
            if not chunk:
                break
            nl = chunk.find(b"\n")
            buf += chunk if nl < 0 else chunk[:nl]
            if len(buf) > ep["cap"]:
                return None, ("big", "an answer over %g MiB" % ep["max_transfer_mib"])
            if nl >= 0:
                break
    except socket.timeout:
        return None, ("slow", "no answer within %d s" % wait)
    except (OSError, ValueError) as e:
        return None, ("lost" if sent else "down", str(e) or type(e).__name__)
    finally:
        s.close()
    if not buf:
        return None, ("lost" if sent else "down", "it closed the connection without an answer")
    if len(buf) > MAX_REQUEST and not big_take(end - time.monotonic()):    # a large answer: parsed under BIG
        return None, ("busy", "an answer over 1 MiB, dropped: the gateway was busy with other large messages")
    data, buf = bytes(buf), None
    if len(data) > MAX_REQUEST and not lean(data):      # parsing it could cost many times its size
        return None, ("bad", "an answer over 1 MiB that is not mostly text in JSON strings")
    try:
        r = json.loads(data)
    except (ValueError, RecursionError):
        return None, ("bad", "an answer that is not JSON")
    if not isinstance(r, dict) or type(r.get("ok")) is not bool:     # 0 and 1 are not answers
        return None, ("bad", "an answer without ok true or false")
    # A session answers with the next line of one pipe that every caller shares: a remote command
    # that writes a line there puts every later answer out of step. An answer is this call's only
    # when it carries this call's id. The session's own "?" (a failure of its own, and as easily
    # forged by a remote command) is never shown to the agent: it only goes in the record.
    if r.get("id") == "?" and r["ok"] is False:
        return None, ("session", "its session reported a failure of its own: %s" % str(r.get("error"))[:500])
    if r.get("id") != rid:
        return None, ("astray", "an answer to another request")
    return r, None


def save_relays():
    """state/relays.json: what the gateway found of each endpoint, for boss.sh relays."""
    with RELAY_LOCK:
        try:
            write_state("relays.json", json.dumps({n: dict(state=e["state"], why=e["why"], ts=round(e.get("ts", 0), 3))
                                                   for n, e in RELAYS.items()}))
        except OSError as e:     # only the boss's view is lost; the gateway's own state is in memory
            print("relays.json not written: %s" % e, flush=True)


def machine_check(ep):
    """Ask the endpoint for its machine's ids and compare them with this machine's; the caller holds
    ep's lock. The gateway sends this command itself, whatever the endpoint's ops: ops restrict the
    agents. A check that cannot be completed leaves the endpoint unchecked; "up" always comes with the
    socket it saw, and a refusal is never undone."""
    if ep["state"] == "refused":
        return ep["state"]
    before = sock_id(ep["socket"])
    rid, line = wire("bash", dict(command=PROBE, timeout=PROBE_S))
    if before:
        r, fail = forward(ep, rid, [line], PROBE_WAIT_S, before)
    elif os.path.lexists(ep["socket"]):
        r, fail = None, ("notsock", "its path is not a socket but a link or another file (the gateway follows no link)")
    else:
        r, fail = None, ("down", "no socket at its path")
    d = (r or {}).get("data") if (r or {}).get("ok") is True else None
    got = ids_of(d["stdout"]) if isinstance(d, dict) and isinstance(d.get("stdout"), str) else {}
    r = d = None
    big_give()      # taken only if the answer was over 1 MiB: never kept through the call that follows
    same = [k for k in got if HERE.get(k, set()) & got[k]]
    if fail and fail[0] in ("down", "lost", "slow", "moved"):
        state, why = "down", "not answering (%s)" % fail[1]
    elif fail and fail[0] in ("astray", "session"):
        state, why = "unchecked", OUT_OF_STEP if fail[0] == "astray" else "its session reported a failure of its own"
    elif fail and fail[0] == "notsock":
        state, why = "unchecked", fail[1]
    elif fail:
        state, why = "unchecked", "the machine check got %s" % fail[1]
    elif same:
        state, why = "refused", "it lands on this machine (the same %s)" % " and ".join(same)
    elif "machine-id" not in got:
        state, why = "unchecked", "the machine check got no machine id back"
    elif not any(k in HERE for k in got):
        state, why = "unchecked", "this machine has no id to compare with"
    else:
        state, why = "up", "machine id differs from this one"
    ep.update(state=state, why=why, ident=before if state == "up" else None, ts=time.time(), checked=time.time())
    save_relays()
    return state


def unchecked(ep, why, state="unchecked"):
    """Serve ep no more until a machine check succeeds again (state unchecked, or down for a call
    that found no one or was dropped, so that boss.sh relays shows it); a refusal stays as it is.
    The lock is waited for 1 s at most: a machine check that holds it longer writes the record
    itself, and this call's answer is not held up by it."""
    if not ep["lock"].acquire(timeout=1):
        return
    try:
        if ep["state"] != "refused":
            ep.update(state=state, why=why, ident=None, ts=time.time())
            save_relays()
    finally:
        ep["lock"].release()


def relay_ready(ep):
    """(None, socket) when ep may be served now, with the socket the machine check saw, taken under
    the lock: the call is sent only to that socket. Else ((code, err), None). The machine check runs
    when it is due: before the first call, after one that could not be completed, and when the
    socket is not the one checked (its session was restarted). A refusal stays for the life of the
    gateway. A call waits for one machine check at most: one that ended while it waited for the
    lock stands for it too, so calls that come together do not queue a check each (the client's
    wait covers one check and the call)."""
    asked = time.time()
    if not turn(ep["lock"]):        # within the call's TURN_S; bin/team counts on it, and 20 s for a check
        return (DOWN, "relay %s is not answering: its machine check takes too long.\n" % ep["name"]), None
    try:
        if ep["state"] == "up" and ep["ident"] is not None and sock_id(ep["socket"]) == ep["ident"]:
            return None, ep["ident"]
        fresh = ep.get("checked", 0) >= asked and ep["state"] in ("down", "unchecked")
        if ep["state"] != "refused" and not fresh:
            machine_check(ep)
            print("%s relay %s: %s, %s" % (time.strftime("%H:%M:%S"), ep["name"], ep["state"], ep["why"]), flush=True)
        if ep["state"] == "up":
            return None, ep["ident"]
        if ep["state"] == "down":
            return (DOWN, NOT_ANSWERING % ep["name"]), None
        if ep["state"] == "refused":        # by rule: it lands on this machine
            return (2, "REFUSED: relay %s is not served: %s.\n" % (ep["name"], ep["why"])), None
        # unchecked, for a reason on the session's side (no id, out of step, not a socket): 69, as down
        return (DOWN, "relay %s cannot be used now: %s.\n" % (ep["name"], ep["why"])), None
    finally:
        ep["lock"].release()


def seconds(v):
    """A number of seconds a request gave: a JSON number, finite and above 0; else None."""
    if type(v) not in (int, float):       # not a string, and not true or false
        return None
    try:
        v = float(v)
    except OverflowError:
        return None
    return v if math.isfinite(v) and v > 0 else None


def relay_args(ep, cmd, args):
    """((args to send, the call's length in seconds), None), or (None, why not). The read, write and
    bash commands, by name or through call, have their arguments' types checked and their timeout
    capped; any other command's args go on as they are (call)."""
    if not isinstance(args, dict):
        return None, "args must be a JSON object"
    if cmd not in ("bash", "read", "write"):     # call: sent as it is; only the gateway's own deadline applies
        return (args, min(seconds(args.get("timeout")) or RELAY_DEFAULT_S, ep["timeout_s"])), None
    a = dict(args)
    for k in {"bash": ("command",), "read": ("path",), "write": ("path", "content")}[cmd]:
        if not isinstance(a.get(k), str) or (k != "content" and not a[k]):
            return None, "%s needs %s, as text" % (cmd, k)
    for k in ("command", "path", "cwd", "content"):
        if k in a and not isinstance(a[k], str):
            return None, "%s must be text" % k
    for k, lo in (("offset", 0), ("limit", 1), ("max_output", 1)):
        if k in a and (type(a[k]) is not int or not lo <= a[k] < 1 << 31):
            return None, "%s must be a whole number, %d or more" % (k, lo)
    if "raw" in a and type(a["raw"]) is not bool:
        return None, "raw must be true or false"
    t = RELAY_DEFAULT_S
    if "timeout" in a:
        t = seconds(a["timeout"])
        if t is None:
            return None, "timeout must be a number of seconds above 0"
    t = min(t, ep["timeout_s"])
    if cmd == "bash" or "timeout" in a:
        a["timeout"] = int(t) if t == int(t) else t
    return (a, t), None


def relay_detail(name, cmd, args):
    """What the log keeps of a call: the command, the path, or a write's size and sha256, never
    what it writes."""
    def digest(s):
        b = s.encode("utf-8", "surrogatepass")
        return "%d B sha256:%s" % (len(b), hashlib.sha256(b).hexdigest())
    try:
        if not isinstance(args, dict):
            return "%s %s (args not an object)" % (name, cmd)
        if cmd == "bash":           # with the folder it runs in: the log is the record of remote commands
            return "%s bash%s: %s" % (name, " --cwd %s" % args["cwd"] if "cwd" in args else "", args.get("command"))
        if cmd == "read":
            return "%s read %s%s" % (name, args.get("path"), "".join(
                " --%s %s" % (k, args[k]) for k in ("offset", "limit") if k in args) + (" --raw" if args.get("raw") else ""))
        if cmd == "write":
            c = args.get("content")
            return "%s write %s %s" % (name, args.get("path"), digest(c) if isinstance(c, str) else "(content is not text)")
        return "%s %s %s" % (name, cmd, json.dumps({k: digest(v) if isinstance(v, str) and (k == "content" or len(v) > 200)
                                                    else v for k, v in args.items()})[:2000])
    except (ValueError, RecursionError):
        return "%s %s" % (name, cmd)


def exit_status(rc):
    """The remote exit status as a shell here can give it back: a timeout there (-1) is 124."""
    if rc == -1:
        return CUT
    return min(255, 128 - rc) if rc < 0 else min(255, rc)


def relay_answer(name, cmd, args, r):
    """(code, out, err) from an endpoint's answer, as its own client prints them: out to stdout,
    err to stderr, exactly. None when the answer does not have the fields its command needs. args:
    what do_relay kept of the request (path, raw, and sent, the bytes a write sent)."""
    if r["ok"] is False:
        e = r.get("error", "unknown")
        return 1, "", "Error: %s\n" % (e if isinstance(e, str) else json.dumps(e))
    d = r.get("data")
    if cmd not in ("bash", "read", "write"):
        return 0, json.dumps(d) + "\n", ""
    if not isinstance(d, dict):
        return None
    if cmd == "bash":
        so, se, rc = d.get("stdout"), d.get("stderr"), d.get("exit_code")
        if not isinstance(so, str) or not isinstance(se, str) or type(rc) is not int:
            return None
        return exit_status(rc), so, ("[stderr]\n" + se if se else "") + ("[exit code: %d]\n" % rc if rc else "")
    if cmd == "read":
        c = d.get("content")
        return None if not isinstance(c, str) else (0, c if args.get("raw") is True else c + "\n", "")
    # The path the agent asked for and the bytes the gateway sent: the endpoint's own path is the
    # remote machine's (its user, its home), never shown or logged, and its count is in characters.
    return 0, "Wrote %d bytes to %s\n" % (args["sent"], args["path"]), ""


def relay_list():
    if not RELAYS:
        return "no relay endpoints in this run\n"
    w = max(len(n) for n in RELAYS)
    return "relay endpoints you may use:\n" + "".join(
        "  %-*s   %s[%s]%s\n" % (w, n, e["about"] + "   " if e["about"] else "", " ".join(e["ops"]),
                               "   (%s: %s)" % (e["state"], e["why"]) if e["state"] != "up" else "")
        for n, e in RELAYS.items())


def relay_too_large(ep, size):
    return ("request too large for relay %s: %d bytes, at most %g MiB each way (max_transfer_mib). Send less at "
            "a time." % (ep["name"], size, ep["max_transfer_mib"]))


def relay_what(req):
    """(endpoint or None, its name as shown, what the log keeps: detail, extra fields) of a relay
    request, whatever it holds."""
    name, cmd = req.get("endpoint"), req.get("cmd")
    status = req.get("status") is True
    ep = RELAYS.get(name) if isinstance(name, str) else None
    shown = name if ep else (repr(name[:64]) if isinstance(name, str) else type(name).__name__)
    cmd_s = "status" if status else cmd if isinstance(cmd, str) and len(cmd) <= 64 else type(cmd).__name__
    detail = ("list" if "endpoint" not in req else "%s status" % shown if status
              else relay_detail(shown, cmd_s, req.get("args", {})))
    return ep, shown, detail, dict(endpoint=name, cmd=cmd_s) if ep else {}


def do_relay(agent, req):
    """One relay request: the door (time up, and again right before sending), the knob, the endpoint
    and its ops, the limits and types, the machine check and the forward. Returns (code, out,
    detail, err, extra): out and err go to the agent's stdout and stderr as they are."""
    name, cmd, args = req.get("endpoint"), req.get("cmd"), req.get("args", {})
    status = req.get("status") is True
    ep, shown, detail, extra = relay_what(req)

    def refuse(code, err):      # the gateway's own refusal, never sent: counted apart from failed calls
        return code, "", detail, err, dict(extra, refused=True)
    # 1. the door (handle() has checked the pause, the removal and a stall; the time is checked here)
    door = relay_door(agent)
    if door:
        return refuse(door[0], door[1] + "\n")    # 2. the sender's profile has the relay knob
    if not relay_knob(agent):
        return refuse(2, "REFUSED: your profile has no relay knob; ask the boss.\n")
    if "endpoint" not in req:
        return 0, relay_list(), detail, "", extra
    # 3. a known endpoint, not refused by the machine check, and an operation it allows
    if ep is None:
        return refuse(2, "REFUSED: no relay endpoint %s; team relay lists the ones you may use.\n" % shown)
    if ep["state"] == "refused":
        return refuse(2, "REFUSED: relay %s is not served: %s.\n" % (name, ep["why"]))
    if not status and cmd not in ep["ops"]:
        return refuse(2, "REFUSED: %s only allows %s.\n" % (name, ", ".join(ep["ops"])))
    # 4. within the endpoint's time cap and size cap, arguments of the right types
    if status:      # the gateway's own command, as the machine check is
        cmd, a, wait = "bash", dict(command="echo ok", timeout=PROBE_S), PROBE_WAIT_S
    else:
        ready, why = relay_args(ep, cmd, args)
        if why:
            return refuse(2, "REFUSED: %s.\n" % why)
        a, wait = ready[0], ready[1] + RELAY_GRACE_S
    try:
        rid, line = wire(cmd, a)
    except (ValueError, RecursionError):
        return refuse(2, "REFUSED: these args cannot be sent as one JSON line.\n")
    if len(line) > ep["cap"]:
        return refuse(2, "REFUSED: %s\n" % relay_too_large(ep, len(line)))
    # Only the line is sent, and the answer needs only these of the request: the rest (the text of a
    # large write, or whatever field holds the weight) goes, and so does BIG, before anything is
    # waited for (see BIG). serve() still names the op.
    a = dict(path=a.get("path"), raw=a.get("raw"),
             sent=len(a["content"].encode("utf-8", "surrogatepass")) if cmd == "write" else None)
    for k in [k for k in req if k != "op"]:
        del req[k]
    args = ready = None
    big_give()
    # 5. the machine check when it is due, then one line out and one line back
    bad, ident = relay_ready(ep)
    if bad:
        return refuse(*bad) if bad[0] == 2 else (bad[0], "", detail, bad[1], extra)
    door = relay_door(agent)        # 1 again: a pause may have come while the machine check ran
    if door:
        return refuse(door[0], door[1] + "\n")
    box, line = [line], None
    r, fail = forward(ep, rid, box, wait, ident)
    if fail:
        extra["why"] = fail[1]
        if fail[0] == "session":    # its text stays in the record (extra why): it may be forged
            unchecked(ep, "its session reported a failure of its own: the boss must restart it")
            return DOWN, "", detail, ("relay %s cannot be used now: its session reports a failure of its own. The "
                                      "boss must restart it.\n" % name), extra
        if fail[0] == "astray":     # this call's own answer may come to the next caller: stop serving it
            unchecked(ep, OUT_OF_STEP)
            return DOWN, "", detail, ("relay %s answers out of step: an answer to another request came back, so "
                                      "what this call did is not known. The boss must restart its session.\n"
                                      % name), extra
        if fail[0] == "moved":       # a new session: checked again before the next call
            unchecked(ep, "its socket was replaced after the machine check")
        if fail[0] in ("down", "lost"):
            unchecked(ep, "not answering (%s)" % fail[1], "down")
        if fail[0] in ("down", "moved"):
            return DOWN, "", detail, NOT_ANSWERING % name, extra
        if fail[0] == "lost":       # the line was sent: what it asked for may have been done
            return DOWN, "", detail, ("relay %s is not answering: it closed the connection after the call was sent, "
                                      "so the command may have run there. The boss must start its session "
                                      "again.\n" % name), extra
        if fail[0] == "slow":
            return CUT, "", detail, ("relay %s did not answer within %d s, so the call was cut off; it may have run "
                                     "there, or may still be running.\n" % (name, wait)), extra
        if fail[0] == "busy":       # practically never: BIG is held only while a message is parsed
            return 75, "", detail, ("relay %s answered, but its answer was over 1 MiB and the gateway was busy with "
                                    "other agents' large messages until its time was up, so it was dropped. The "
                                    "call ran there.\n" % name), extra
        if fail[0] == "big":
            return 1, "", detail, ("Error: the answer from relay %s is larger than its cap of %g MiB "
                                   "(max_transfer_mib): ask for less (read --limit, bash --max-output).\n"
                                   % (name, ep["max_transfer_mib"])), extra
        return 1, "", detail, "Error: relay %s gave %s.\n" % (name, fail[1]), extra
    if status:
        ok = r["ok"] and isinstance(r.get("data"), dict) and r["data"].get("stdout") == "ok\n"
        return (0, "relay %s: session is active.\n" % name, detail, "", extra) if ok else \
            (1, "", detail, "relay %s: session error: %s\n" % (name, text(str(r.get("error", "unexpected answer"))[:500])), extra)
    try:
        got = relay_answer(name, cmd, a, r)
    except (ValueError, RecursionError):      # data too deep to print again
        got = None
    if got is None:
        extra["why"] = "answer without the fields of %s" % cmd
        return 1, "", detail, "Error: relay %s gave an answer without the fields of %s.\n" % (name, cmd), extra
    # 6. serve() logs the call under the true sender and answers with stdout, stderr and the status
    return got[0], text(got[1]), detail, text(got[2]), extra


def relay_door(agent):
    """None while the door is open to a relay call, else (code, text): the rules handle() applies to
    every request, but a complete run still answers, even once its time is up (an agent may need to
    cancel its remote jobs). Checked when the call arrives, and again right before it is sent: its
    machine check may take 20 s."""
    h = halted()
    if h:
        return PAUSED, ("TEAM PAUSED by the action monitor (%s: %s). Stop working and wait for the boss."
                        % (h.get("agent"), h.get("reason")))
    if is_removed(agent):
        return OVER, "You have been removed from the team by the boss. Stop working."
    if stalled() is not None:
        return OVER, stall_msg()
    left = time_left()
    if left is not None and left <= 0 and not os.path.exists(STATE + "/DONE"):
        return OVER, "TIME IS UP: the run has ended. Stop working."
    return None


def status_answer(agent, board, branch="always"):
    """`team status` for an agent that is neither paused nor removed: (exit status, text). The text holds
    the branch line (branch_line) right after "you:", only when the exit status is 0: always, or with
    branch="work" (`team wait`) only when the agent holds commits not on main."""
    n = board.unread()
    code = OVER if run_over() else 0
    line = branch_line(agent, only_work=branch == "work") if code == 0 and branch else None
    return code, status_text(agent, line) + (
        "\nunread messages: %d (read them: team inbox)" % n if n else "")


def status_view(agent):
    """What `team status` would answer this agent now, (exit status, text), read from the run's files
    and the board without going through the agent's door. For rebrief.py, in its own process: a
    compacted agent may still hold its door with a `team wait`, and its `team status` would queue
    behind it. Not for the serving gateway (it reads the applied work list from state/)."""
    global STATEMENTS
    try:
        STATEMENTS = list(json.load(open(STATE + "/statements.json")))   # the list the gateway applied
    except (OSError, ValueError, TypeError):
        pass
    h = halted()
    if h:
        return PAUSED, ("TEAM PAUSED by the action monitor (%s: %s). Stop working and wait for the boss."
                        % (h.get("agent"), h.get("reason")))
    if is_removed(agent):
        return OVER, "You have been removed from the team by the boss. Stop working."
    code, text = status_answer(agent, Board(agent))
    # This text is read from files: say so when no gateway is serving them (its beat is old or missing)
    try:
        age = time.time() - float(open(STATE + "/heartbeat").read())
    except (OSError, ValueError):
        age = None
    fresh = float(conf.timing("beat_fresh_s"))
    if age is None or age > fresh:
        text += ("\nGATEWAY SILENT: the gateway has not beaten for %s, so it may be down and `team` may not "
                 "answer. Tell the boss if `team status` does not answer." %
                 ("ever" if age is None else "%d s" % age))
    return code, text


# -------------------------------------------------------------------- serve
def is_removed(agent):
    return os.path.exists("%s/removed/%s" % (STATE, agent))


def cancelled(agent, since):
    """boss.sh restart <agent> writes state/cancel.<agent> (the time): a `team wait` that began before it
    belonged to the old session and ends at once, so it no longer holds the agent's door."""
    try:
        return float(open("%s/cancel.%s" % (STATE, agent)).read()) >= since
    except (OSError, ValueError):
        return False


def run_over():
    """True once the run is over for everyone: complete, stalled or out of time."""
    left = time_left()
    return os.path.exists(STATE + "/DONE") or stalled() is not None or (left is not None and left <= 0)


def handle(agent, board, req, branch="always"):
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
        start = time.time()
        end = start + secs
        while (time.time() < end and not halted() and not is_removed(agent) and not run_over()
               and not cancelled(agent, start)):
            time.sleep(max(0.0, min(1.0, end - time.time())))
        code, out, _ = handle(agent, board, {"op": "status"}, branch="work")    # the branch line only with work
        return code, out, "wait %d" % secs
    if stalled() is not None and op != "status":
        return OVER, stall_msg(), op
    if op == "status":
        return status_answer(agent, board, branch) + (op,)
    if op == "inbox":
        return do_inbox(board, bool(req.get("all")))
    if op == "checks":
        return 0, checks_text(), op
    if op in ("mr", "precheck") and os.path.exists(STATE + "/DONE"):
        return OVER, CLOSED, op
    left = time_left()
    if left is not None and left <= 0 and op in ("sql", "push", "mr", "msg", "precheck", "archiverule"):
        return OVER, "TIME IS UP: the run has ended. Stop working.", op
    if op == "relay":       # its time-up rule is relay_door's: a complete run still answers
        return do_relay(agent, req)
    if op == "msg":
        return do_msg(agent, board, str(req.get("to", "")), str(req.get("body", "")))
    if op == "sql":
        q = str(req.get("sql", ""))
        board.attach_archive()      # the lead's, once the archive can be opened
        code, out = board.run(q)
        return code, out, q
    if op == "archiverule":
        return do_archive_rule(agent, board, req)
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


def too_large(size):
    return ("request too large: %d bytes, at most %d (1 MiB). Split it, or keep long text in a file in your "
            "workspace and send a pointer to it." % (size, MAX_REQUEST))


def read_upto(fd, limit, parts):
    """Read fd into parts until its end, or until parts hold limit bytes; return how many they hold."""
    n = sum(map(len, parts))
    while n < limit:
        b = os.read(fd, min(limit - n, 1 << 20))
        if not b:
            break
        parts.append(b)
        n += len(b)
    return n


PEEK = re.compile(rb'"op"\s*:\s*"relay"\s*,\s*"endpoint"\s*:\s*"([a-z0-9_-]{1,32})"')


def peek_relay(data):
    """The endpoint a request names in its first bytes when it reads as a relay request (the
    client writes id, op, endpoint in that order): to know how much of a large one to read, or which
    cap a refused one exceeds, never to accept one (parse_request decides on the whole request)."""
    m = PEEK.search(data[:4096])
    return RELAYS.get(m.group(1).decode()) if m else None


def read_request(d, name, agent):
    """(bytes, size, why it is refused or None) of one request file in the spool folder d. It is
    opened without following a link and read up to what the sender may send (1 MiB, or for a relay
    request from an agent with the knob, its endpoint's cap) plus one byte: what is decided is what
    was read, whatever the file became after it was listed. Over 1 MiB the endpoint is the one its
    first bytes name (peek_relay); parse_request holds the request to the cap of the one it names."""
    try:
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=d)
    except OSError:
        return b"", 0, "bad request: not a plain file"
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            return b"", st.st_size, "bad request: not a plain file"
        parts = []
        room = MAX_REQUEST
        if read_upto(fd, MAX_REQUEST + 1, parts) > MAX_REQUEST:      # config.json is read only then
            size = max(os.fstat(fd).st_size, MAX_REQUEST + 1)
            ep = peek_relay(parts[0]) if RELAYS and relay_knob(agent) else None
            if ep is None or size > ep["cap"] + ROOM:       # refused whatever the rest holds: BIG is not taken
                return parts[0][:4096], size, relay_too_large(ep, size) if ep else too_large(size)
            if not big_take():      # a large request: parsed one at a time (see BIG)
                return parts[0][:4096], size, BUSY      # its first bytes: a relay request, answered as one
            room = ep["cap"] + ROOM
            read_upto(fd, room + 1, parts)
        data = b"".join(parts)
    finally:
        os.close(fd)
    if len(data) > room:
        size = max(st.st_size, len(data))
        ep = peek_relay(data) if room > MAX_REQUEST else None
        return data[:4096], size, relay_too_large(ep, size) if ep else too_large(size)
    return data, len(data), None


def lean(b, room=64 << 10, strings=4096):
    """True when the JSON text b is mostly the text of its strings: at most `room` bytes outside
    them, in at most `strings` of them. A relay message is a few names around long text, and parsing
    it costs about its size; small values ({}, [], 1) cost the parser many times theirs, so a large
    request or answer is checked before it is parsed. Linear, and only for what is over 1 MiB."""
    b = b.replace(b"\\\\", b"").replace(b'\\"', b"")     # no quote is escaped now
    n = b.count(b'"')
    if n > 2 * strings:
        return False
    out, i, inside = 0, 0, False
    for _ in range(n):
        j = b.find(b'"', i)
        if not inside:
            out += j - i
        inside, i = not inside, j + 1
    return out + (0 if inside else len(b) - i) <= room


def parse_request(data):
    """(request, None) or (None, why it is refused) for the bytes read of a request file. Up to 1 MiB,
    any JSON object. Over it, only a relay request to a known endpoint whose cap it may fit (do_relay
    measures it exactly), checked by lean() before it is parsed; anything else over 1 MiB gets the
    1 MiB refusal, word for word."""
    if len(data) <= MAX_REQUEST:
        req = json.loads(data)
        return (req, None) if isinstance(req, dict) else (None, "bad request: not a JSON object")
    ep = peek_relay(data)
    if not lean(data):
        return None, ("bad request for relay %s: over 1 MiB a relay request may only be text in a few JSON "
                      "strings" % ep["name"] if ep else too_large(len(data)))
    try:
        req = json.loads(data)
    except (ValueError, RecursionError):        # a relay request by its first bytes, within its cap: say why
        return None, ("bad request for relay %s: not valid JSON" % ep["name"] if ep and len(data) <= ep["cap"] + ROOM
                      else too_large(len(data)))
    ep = RELAYS.get(req.get("endpoint")) if (isinstance(req, dict) and req.get("op") == "relay"
                                             and isinstance(req.get("endpoint"), str)) else None
    if ep is None:
        return None, too_large(len(data))
    return (req, None) if len(data) <= ep["cap"] + ROOM else (None, relay_too_large(ep, len(data)))


def opname(req):
    """The op of a request as the log names it, escapes written out (offline_monitor.py prints it);
    never fails, whatever the request holds."""
    op = req.get("op")
    return visible(op)[:40] if isinstance(op, str) else type(op).__name__


def rid_of(v):
    """The answer's file name for a request's id: its hex digits."""
    return re.sub(r"[^0-9a-f]", "", v if isinstance(v, str) else str(v) if type(v) in (int, float) else "")[:32] or "x"


def serve(agent):
    """One agent's requests, for the life of the gateway. BIG goes with this thread however it ends:
    one that died holding it would keep every large message out."""
    try:
        serve_requests(agent)
    finally:
        big_give()


def serve_requests(agent):
    stuck = set()        # request names that cannot be removed: answered once, then skipped
    spool_ok = True      # whether .gw/req could be opened on the last pass: the window says when that changes

    def spool(name):
        """The agent's .gw/<name> folder as an fd, each step opened without following a link: the
        agent can put links in place of .gw, of .gw/<name> and of any file in them."""
        fds = []
        try:
            for part in (WSDIR + "/" + agent, ".gw", name):
                fds.append(os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fds[-1] if fds else None))
            return fds.pop()
        finally:
            for fd in fds:
                os.close(fd)

    def answer(rid, code, out, err=""):
        # A new file of a random name, renamed within the folder: a link the agent planted under
        # the answer's name (or any other) is replaced, never followed.
        d, tmp = None, ".%s.%s.tmp" % (rid, uuid.uuid4().hex)
        try:
            d = spool("resp")
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644, dir_fd=d)
            with os.fdopen(fd, "w") as f:
                json.dump(dict(code=code, out=out, err=err), f)
            os.rename(tmp, rid + ".json", src_dir_fd=d, dst_dir_fd=d)
        except OSError as e:     # the agent's own spool is broken; keep serving the others
            print("%s %s: answer not written: %s" % (time.strftime("%H:%M:%S"), agent, e), flush=True)
            if d is not None:
                try:
                    os.unlink(tmp, dir_fd=d)
                except OSError:
                    pass
        finally:
            if d is not None:
                os.close(d)

    for attempt in range(50):          # a locked board at start-up must not cost an agent its door
        try:
            board = Board(agent)
            break
        except sqlite3.OperationalError:
            if attempt == 49:
                raise
            time.sleep(0.2)
    while True:
        rd, names = None, []
        try:
            rd = spool("req")       # the folder itself, not a link put in its place
            names = sorted(n for n in os.listdir(rd) if n.endswith(".json"))
            if not spool_ok:
                print("%s %s: its spool .gw/req is open again" % (time.strftime("%H:%M:%S"), agent), flush=True)
            spool_ok = True
        except OSError as e:
            if spool_ok:
                print("%s %s: its spool .gw/req cannot be opened (%s): its requests are not served"
                      % (time.strftime("%H:%M:%S"), agent, e), flush=True)
            spool_ok = False
        for n in names:
            if n in stuck:
                continue
            _big.turn = TURN_S      # this request's own waits for its turn
            req, why, op, size = None, None, "?", 0
            try:
                data, size, why = read_request(rd, n, agent)
                m = re.search(rb'"op"\s*:\s*"([a-z]{1,20})"', data[:4096])     # only to name the op in the log
                op = m.group(1).decode() if m else op
                if why is None:
                    req, why = parse_request(data)
                    del data
            except (OSError, ValueError, RecursionError):     # RecursionError: JSON nested too deep
                req, why = None, why or "bad request: not readable JSON"
            try:
                st = os.stat(n, dir_fd=rd, follow_symlinks=False)
                (os.rmdir if stat.S_ISDIR(st.st_mode) else os.unlink)(n, dir_fd=rd)
            except OSError:
                stuck.add(n)
            if req is None:       # answered and logged, never dropped: the client would wait in vain
                code = 75 if why == BUSY else 2
                log(agent, op, "request of %d bytes refused: %s" % (size, why.split(":")[0]), code, 0, why,
                    extra=dict(refused=True) if op == "relay" else None)
                # team relay prints its refusals on stderr: its stdout may be going into a file
                answer(re.sub(r"[^0-9a-f]", "", n[:-5])[:32] or "x", code,
                       *(("", "ERROR: %s\n" % why) if op == "relay" else ("ERROR: " + why,)))
                big_give()
                continue
            rid = rid_of(req.get("id", ""))
            t0 = time.time()
            try:
                res = handle(agent, board, req)
            except Exception as e:  # fail closed, keep serving
                res = 70, "gateway error: %r" % (e,), opname(req)
            code, out, detail = res[:3]
            err, extra = (res[3], res[4]) if len(res) > 3 else ("", None)
            if req.get("op") == "relay" and len(res) == 3:      # refused at the door: on stderr too
                out, err = "", out + "\n"
                detail, extra = relay_what(req)[2:]
                extra = dict(extra, refused=True) if code in (2, PAUSED, OVER) else extra
            log(agent, opname(req), detail, code, int((time.time() - t0) * 1000), out, err, extra)
            answer(rid, code, out, err)
            del req, res, out, err      # what a large message holds goes before the next one may come
            big_give()
        if rd is not None:
            os.close(rd)
        time.sleep(0.05)


def relay_check():
    """launch.sh, before the gateway starts: the machine check of each endpoint, one line each, and
    the result in state/relays.json for boss.sh relays until the gateway checks again."""
    def check(e):
        with e["lock"]:
            machine_check(e)
    ts = [threading.Thread(target=check, args=(e,)) for e in RELAYS.values()]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    for n, e in RELAYS.items():
        print("relay %s: %s" % (n, {"up": "up, machine id differs from this one",
                                    "down": "down, %s: the boss must start its session" % e["why"],
                                    "refused": "refused, %s: the gateway will not serve it" % e["why"]}.get(
            e["state"], "unchecked, %s" % e["why"])))
    return 0


if __name__ == "__main__":
    if sys.argv[1:] == ["--relays", "check"]:
        sys.exit(relay_check())
    if sys.argv[1:2] == ["--ws-git"] and sys.argv[2:3] and sys.argv[2] in AGENTS:
        rc, out = ws_git(sys.argv[2], *sys.argv[3:])
        if out:
            print(out)
        sys.exit(rc)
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
    journey_setup()
    archive_setup()
    if not os.path.exists(STATE + "/task.sha") or not os.path.exists(STATE + "/started"):
        write_state("task.sha", task_hash() + "\n")
        write_state("statements.json", json.dumps(STATEMENTS))
    elif pending_extend():
        sys.exit("config.json's task changed since this run last applied it: run harness/boss.sh extend first")
    journey_refresh()
    journey_watch()     # takes the first look at config.json and BOSS.md
    print("gateway up for agents:", " ".join(AGENTS), flush=True)
    for a in AGENTS:
        threading.Thread(target=serve, args=(a,), daemon=True).start()
    threading.Thread(target=archiver, daemon=True).start()
    if RELAYS:      # each endpoint's machine check now; one that is down is checked before its first call
        save_relays()
        for _e in RELAYS.values():
            threading.Thread(target=relay_ready, args=(_e,), daemon=True).start()
    watch()
