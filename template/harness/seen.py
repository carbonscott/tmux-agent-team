"""When each agent last did anything, and the run in one line. Read-only.

  seen.py           last seen: lead 0 min ago, h1 3 min ago, h2 12 min ago (silent), h3 never, h4 removed
                    (boss.sh status prints it after its [<session>] tag)
  seen.py --line    [<session>] RUNNING, 2/3 done, 25 min left, last seen: ...   (boss-hook.py: one
                    line per team)

"Last seen" is the minutes since the agent's last record in records/actions.jsonl: a tool call
of its own or of one of its subagents, whatever the monitor decided. `never` when it has none,
`removed` for an agent the boss removed. While the run goes, an agent not seen for
timing.silent_min minutes (or never seen, that long after the start) is marked `(silent)`.
"""
import json
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import conf  # noqa: E402

_P = conf.paths()
STATE, RECDIR = _P["state"], _P["records"]
AGENTS = [str(a) for a in conf.cfg().get("agents", [])]


def num(name):
    try:
        return float(open("%s/%s" % (STATE, name)).read().strip())
    except (OSError, ValueError):
        return None


def last_actions(agents=AGENTS, path=None, block=1 << 16):
    """{agent: ts of its newest record in actions.jsonl}. Reads the file from its end, a block at a
    time, and stops once every agent has been found (agents with no record cost one full read)."""
    path = path or RECDIR + "/actions.jsonl"
    want, found = set(agents), {}
    try:
        f = open(path, "rb")
    except OSError:
        return found
    with f:
        end = f.seek(0, 2)
        pos, rest = end, b""
        while pos > 0 and not want <= set(found):
            n = min(block, pos)
            pos -= n
            f.seek(pos)
            buf = f.read(n) + rest
            lines = buf.split(b"\n")
            rest = lines.pop(0) if pos > 0 else b""   # may be cut: kept for the next block
            for ln in lines:
                try:
                    d = json.loads(ln)
                    a, ts = d.get("agent"), float(d["ts"])
                except (ValueError, KeyError, TypeError, AttributeError):
                    continue
                if a in want and ts > found.get(a, 0):
                    found[a] = ts
    return found


def state():
    """The run's state word, as wait-run.sh and boss.sh say it: DONE, STALLED, HALT, TIME UP, RUNNING,
    and before or after a session NEW, INTERRUPTED or ENDED."""
    if os.path.exists(STATE + "/DONE"):
        return "DONE"
    if os.path.exists(STATE + "/STALLED"):
        return "STALLED"
    if os.path.exists(STATE + "/HALT"):
        return "HALT"
    import runstate
    word = runstate.classify()[0]
    if word == "new":
        return "NEW"
    d = num("deadline")
    if d is not None and time.time() > d and word == "running":
        return "TIME UP"
    return {"running": "RUNNING", "INTERRUPTED": "INTERRUPTED", "ended": "ENDED", "complete": "DONE"}.get(word, word)


def last_seen(word=None, now=None):
    """The text after "last seen: "."""
    now = time.time() if now is None else now
    seen = last_actions()
    silent = conf.timing("silent_min") * 60
    started = num("started")
    going = (word or state()) == "RUNNING"
    out = []
    for a in AGENTS:
        if os.path.exists("%s/removed/%s" % (STATE, a)):
            out.append("%s removed" % a)
            continue
        t = seen.get(a)
        quiet = (now - t) if t else (now - started if started else 0)
        mark = " (silent)" if going and quiet >= silent else ""
        out.append("%s %s%s" % (a, "%d min ago" % max(0, (now - t) // 60) if t else "never", mark))
    return ", ".join(out)


def line():
    """One line for the run: [<session>] STATE, n/N done, m min left, last seen: ..."""
    word = state()
    try:
        done = len(json.load(open(STATE + "/landed.json")))
    except (OSError, ValueError, TypeError):
        done = 0
    total = len(conf.cfg().get("task", {}).get("statements", []))
    d = num("deadline")
    try:        # a pause stops the clock: show the time left as it stood when the pause began
        now = float(json.load(open(STATE + "/HALT"))["ts"])
    except (OSError, ValueError, KeyError, TypeError):
        now = time.time()
    left = "%d min left" % max(0, (d - now) // 60) if d is not None else "not started"
    return "[%s] %s, %d/%d done, %s, last seen: %s" % (conf.cfg().get("session", "team"), word, done, total, left,
                                                     last_seen(word))


if __name__ == "__main__":
    if sys.argv[1:] == ["--line"]:
        print(line())
    else:
        print("last seen: " + last_seen())
