"""SessionStart hook (matcher compact): put an agent back on its feet after its context was compacted.
usage: rebrief.py <agent>   (Claude Code runs it; the hook's JSON is on stdin)

1. Appends one line to records/rebrief.jsonl: {ts, agent, source, session}, source and session
   from the hook's stdin ("compact" after an automatic or a manual compaction).
2. Prints what Claude Code adds to the agent's context: one [harness] line, the agent's
   rejoining brief (render.py <agent> --compact: the brief's first line comes right after the
   [harness] line), and a `team status` digest: the gateway's own status text for that agent
   (gateway.status_view: time left, done on main, still open, main, the pause, complete, stalled
   or time-up line, unread messages), computed here from the run's state, the board and
   central.git, read-only. It does not go through the agent's door: an agent compacted while its
   `team wait` was pending (it pressed Escape, say) still holds the door, and a `team status` sent
   through it would wait behind that request. Over STATUS_S seconds, the digest says so.

Claude Code shows the model at most 10,000 characters of a hook's output (over that, only a
file path and a preview), so the whole is kept under LIMIT characters. The opening paragraph, the
sections "Why you are rejoining" and Limits, and the digest (STATUS_MAX characters at most) are
kept whole; the other sections are cut, whole, where they do not fit, and a marker names them and
says which board tables hold the lead's orders (an agent cannot read harness/ to see the rest).
"""
import json
import os
import re
import subprocess
import sys
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import conf  # noqa: E402

R = conf.R
_P = conf.paths()
RECDIR, WSDIR = _P["records"], _P["workspaces"]
AGENT = sys.argv[1]
LIMIT = 9000        # characters; Claude Code's limit for one hook's output is 10,000
STATUS_S = 10       # seconds the status digest may take to read
STATUS_MAX = 2000   # characters of the digest
HEAD = "[harness] Your context was compacted. Your brief and the run's status follow."

try:
    d = json.loads(sys.stdin.read() or "{}")
    d = d if isinstance(d, dict) else {}
except ValueError:
    d = {}
try:
    os.makedirs(RECDIR, exist_ok=True)
    with open(RECDIR + "/rebrief.jsonl", "a") as f:
        f.write(json.dumps(dict(ts=round(time.time(), 3), agent=AGENT, source=d.get("source"),
                                session=d.get("session_id"))) + "\n")
except OSError as e:
    print("[harness] (rebrief: could not write the record: %s)" % e, file=sys.stderr)

KEEP = ("## Why you are rejoining", "## Limits")     # never cut, with the opening paragraph and the digest


def fit(brief, status):
    """The hook's output, under LIMIT characters: the [harness] line, then the brief in its own order,
    then the digest. The opening paragraph, "Why you are rejoining", Limits and the digest are kept
    whole; the other sections are kept while they fit, each whole, and a marker names the ones cut."""
    parts = re.split(r"(?m)^(?=## )", brief)
    head, secs = parts[0], [(p.split("\n", 1)[0].strip(), p) for p in parts[1:]]
    fixed = len(HEAD) + 2 + len(head) + sum(len(p) for h, p in secs if h in KEEP) + 2 + len(status) + 1
    room = LIMIT - fixed - 600          # 600: the marker
    out, cut = [head], []
    for h, p in secs:
        if h in KEEP or len(p) <= room:
            room -= 0 if h in KEEP else len(p)
            out.append(p)
        else:
            cut.append(h[3:])
    if cut:
        t = conf.tables()
        mark = ("[harness] Cut here to fit what Claude Code shows of a hook's output: the section%s %s of your "
                "brief. They read as in the brief you started from. The lead's orders (the working loop, the "
                "tables' layouts) are on the board: `team sql \"SELECT * FROM %s\"`; the crews are in `%s`, the "
                "to-do list in `%s`.\n\n" % ("" if len(cut) == 1 else "s", ", ".join('"%s"' % c for c in cut),
                                              t["announce"], t["assign"], t["subtasks"]))
        at = next((i for i, p in enumerate(out) if p.startswith("## Why you are rejoining")), len(out))
        out.insert(at, mark)
    text = "".join(out).rstrip("\n")
    whole = HEAD + "\n\n" + text + "\n\n" + status
    if len(whole) > LIMIT:      # the kept parts alone are too long (a very long opening): cut the brief's end
        tail = "\n[harness] (the brief is cut here to fit)"
        text = text[:max(0, LIMIT - len(HEAD) - len(status) - 4 - len(tail))] + tail
        whole = HEAD + "\n\n" + text + "\n\n" + status
    return whole


def _within(fn, limit):
    """fn() run in a thread: its result, None after limit seconds; its exception raised here."""
    out = []

    def run():
        try:
            out.append((True, fn()))
        except Exception as e:
            out.append((False, e))
    t = threading.Thread(target=run, daemon=True)
    t.start()
    t.join(limit)
    if not out:
        return None
    if not out[0][0]:
        raise out[0][1]
    return out[0][1]


py = os.path.join(R, "harness", "py")
try:
    brief = subprocess.run([py, R + "/harness/render.py", AGENT, "--compact"], capture_output=True,
                           text=True, timeout=30).stdout.rstrip("\n")
except (OSError, subprocess.SubprocessError) as e:
    brief = "(the brief could not be rendered: %s)" % e
try:     # the gateway's own status text, read here: never through the agent's door (see the top)
    import gateway  # noqa: E402
    status = _within(lambda: gateway.status_view(AGENT)[1], STATUS_S)
    if status is None:
        status = "(the run's status could not be read within %d s: run `team status` yourself)" % STATUS_S
except Exception as e:      # the brief still goes back
    status = "(the run's status could not be read (%s): run `team status` yourself)" % e
if len(status) > STATUS_MAX:
    status = status[:STATUS_MAX] + "\n(cut: run `team status` for the rest)"
status = "## The run now (`team status`)\n\n" + status
print(fit(brief, status))
