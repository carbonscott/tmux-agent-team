"""Print the run state and the team's board. Read-only. Used by board.sh."""
import json
import os
import sqlite3
import sys
import time
import unicodedata
import urllib.parse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import conf  # noqa: E402

R = conf.R
_P = conf.paths()
STATE, RECDIR, BOARD, T = _P["state"], _P["records"], _P["board"], conf.tables()
W = int(os.environ.get("COLUMNS", "200"))
HIDDEN = {"Cc", "Cf", "Zl", "Zp", "Cs", "Co", "Cn"}     # as in gateway.py: never put raw on the boss's screen


def visible(s):
    """s with every control or format character but newline and tab written as an escape (\\x1b, \\r)."""
    return "".join(("\\r" if c == "\r" else "\\x%02x" % ord(c) if ord(c) < 256 else "\\u%04x" % ord(c))
                   if c not in "\n\t" and unicodedata.category(c) in HIDDEN else c for c in s)


def show(db, title, sql):
    print("-- " + title)
    try:
        for row in db.execute(sql).fetchall():
            print((" | ".join("" if v is None else visible(str(v)).replace("\n", " ") for v in row))[:W])
    except sqlite3.Error as e:
        print("   (%s)" % e)


def messages_in(path):
    """[(id, ts, sender, recipient, body)] of the messages table in the SQLite file path, [] without one."""
    if not os.path.exists(path):
        return []
    try:
        db = sqlite3.connect("file:%s?mode=ro" % urllib.parse.quote(path), uri=True, timeout=5)
        try:
            return db.execute("SELECT id, ts, sender, recipient, body FROM messages ORDER BY id").fetchall()
        finally:
            db.close()
    except sqlite3.Error:
        return []


if "--messages" in sys.argv:      # boss.sh messages: every message, the archived ones too, oldest first
    # A pass moves a message that was read, and is older than archive_interval_s, into the board's archive
    # (archive_board.py); the boss reads it there. Ids are never used twice; a pass that stopped part way may
    # leave one in both files for a moment: it is shown once, as live.
    every = {r[0]: (r, True) for r in messages_in(conf.archive_of(BOARD))}
    every.update({r[0]: (r, False) for r in messages_in(BOARD)})
    for i in sorted(every):
        (_, ts, snd, rcp, body), old = every[i]
        print("#%d %s UTC%s  %s -> %s: %s" % (i, ts, " (archived)" if old else "", snd, rcp,
                                             visible(body).replace("\n", "\n    ")))
    print("(%d message%s)" % (len(every), "" if len(every) == 1 else "s"))
    n = sum(1 for _, old in every.values() if old)
    if n:
        print("(%d of them archived: moved off the board once read and older than archive_interval_s)" % n)
    sys.exit(0)



def stopped_at():
    """(when, why) the run's clocks stopped, or None while they run: the start of a pause in
    progress, or the last heartbeat of a run that is down. Both are given back to the deadline
    and the stall clock later, so the boss is shown the value as it stood then."""
    marks = []
    try:
        marks.append((float(json.load(open(STATE + "/HALT"))["ts"]),
                      "as at the start of the pause %s; boss.sh resume gives the paused time back"))
    except (OSError, ValueError, KeyError, TypeError):
        pass
    if os.path.exists(STATE + "/started") and not os.path.exists(STATE + "/DONE"):
        import runstate
        if runstate.classify()[0] == "INTERRUPTED" and runstate.last_beat()[0]:
            marks.append((runstate.last_beat()[0], "as at the last heartbeat %s; the run is down, and "
                          "./launch.sh --resume gives the time down back"))
    if not marks:
        return None
    t, why = min(marks)
    return t, why % time.strftime("%H:%M:%S", time.localtime(t))


stop = stopped_at()
now = stop[0] if stop else time.time()
try:
    left = int((float(open(STATE + "/deadline").read()) - now) // 60)
except (OSError, ValueError):
    left = "?"
try:
    done = " ".join(json.load(open(STATE + "/landed.json")))
except (OSError, ValueError):
    done = ""
if os.path.exists(STATE + "/DONE"):
    import runclock     # running time: the pauses and the time down before a resume do not count
    run, paused, down = runclock.used(RECDIR, float(open(STATE + "/started").read()),
                                      float(open(STATE + "/DONE").read()))
    print("== RUN COMPLETE in %.1f min%s  done on main: %s" % (run / 60, " (clock stopped: paused %.1f min, down %.1f min)"
                                                               % (paused / 60, down / 60) if paused or down else "", done or "-"))
else:
    print("== %s  time left: %s min%s  done on main: %s" % (time.strftime("%H:%M:%S"), left,
                                                         " (%s)" % stop[1] if stop else "", done or "-"))
stall_min = conf.cfg().get("stall_min") or 0
if os.path.exists(STATE + "/STALLED"):
    print("== STALLED: no merge was accepted for %s min (stall_min). The run is over; what landed stays on main."
          % stall_min)
elif stall_min and not os.path.exists(STATE + "/DONE"):
    try:   # the stall clock is shown to the boss only, so agents are not tempted to land filler to reset it
        idle = (now - float(open(STATE + "/stall_from").read())) / 60
        print("== stall clock: %.0f of %s min without an accepted merge%s" % (max(0, idle), stall_min,
              " (stopped %s)" % stop[1].split(";")[0].replace("as at", "at") if stop else ""))
    except (OSError, ValueError):
        pass
if os.path.exists(STATE + "/HALT"):
    print("== TEAM PAUSED: " + open(STATE + "/HALT").read()[:400])
if os.path.exists(BOARD):
    db = sqlite3.connect("file:%s?mode=ro" % BOARD, uri=True)
    tables = [r[0] for r in db.execute("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'")]
    print("-- tables: " + ", ".join("%s (%d)" % (t, db.execute('SELECT count(*) FROM "%s"' % t).fetchone()[0]) for t in tables))
    if "--brief" in sys.argv:
        sys.exit(0)
    for t in (T["assign"], T["subtasks"]):
        if t in tables:
            show(db, t, 'SELECT * FROM "%s"' % t)
    if T["notes"] in tables:
        show(db, "%s (last 6)" % T["notes"], 'SELECT * FROM "%s" ORDER BY rowid DESC LIMIT 6' % T["notes"])
if "--brief" in sys.argv:
    sys.exit(0)
try:
    lines = open(RECDIR + "/merges.jsonl").read().splitlines()[-6:]
    print("-- merges")
    for l in lines:
        d = json.loads(l)
        print(time.strftime("%H:%M:%S", time.localtime(d["ts"])), d["agent"], d["title"][:60], "->", " ".join(d["landed"]))
except OSError:
    pass
