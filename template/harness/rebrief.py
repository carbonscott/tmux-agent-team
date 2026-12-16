"""SessionStart hook (matcher compact): put an agent back on its feet after its context was compacted.
usage: rebrief.py <agent> [--part I/N | --count]   (Claude Code runs it; the hook's JSON is on stdin)

1. Appends one line to records/rebrief.jsonl: {ts, agent, source, session}, source and session
   from the hook's stdin ("compact" after an automatic or a manual compaction). Part 1 only.
2. Prints what Claude Code adds to the agent's context: one [harness] line, the agent's
   rejoining brief (render.py <agent> --compact: the brief's first line comes right after the
   [harness] line), and a `team status` digest: the gateway's own status text for that agent
   (gateway.status_view: time left, done on main, still open, main, the pause, complete, stalled
   or time-up line, unread messages), computed here from the run's state, the board and
   central.git, read-only. It does not go through the agent's door: an agent compacted while its
   `team wait` was pending (it pressed Escape, say) still holds the door, and a `team status` sent
   through it would wait behind that request. Over STATUS_S seconds, the digest says so.

Claude Code shows the model at most 10,000 UTF-16 units of each hook's output, and over that only a
file path and a preview (fit.py), so each output is kept under LIMIT. Part 1 (and the hook with no
--part) keeps the opening paragraph, the sections "Why you are rejoining" and Limits, and the digest
(STATUS_MAX at most) whole, and as many other sections, each whole, as fit beside them. The digest's
room is reserved whatever its length, so the same sections stay out every time. Those sections come
in parts 2 to N, each from a hook of its own (mk_settings.py writes one per part, and one spare: a
spare prints nothing). With no other part, a marker names them and says which board tables hold the
lead's orders (an agent cannot read harness/ to see the rest). --count prints how many parts the
brief needs now.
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
import fit  # noqa: E402

R = conf.R
_P = conf.paths()
RECDIR, WSDIR = _P["records"], _P["workspaces"]
AGENT = sys.argv[1] if len(sys.argv) > 1 else ""
_A = sys.argv[2:]
if not AGENT or not (_A == [] or _A == ["--count"] or (len(_A) == 2 and _A[0] == "--part"
                                                     and re.fullmatch(r"[1-9][0-9]*/[1-9][0-9]*", _A[1]))):
    sys.exit("usage: rebrief.py <agent> [--part I/N | --count]")
COUNT = _A == ["--count"]
PART, PARTS = map(int, _A[1].split("/")) if _A[:1] == ["--part"] else (1, 1)
LIMIT = fit.BUDGET  # UTF-16 units; Claude Code's limit for one hook's output is 10,000
STATUS_S = 10       # seconds the status digest may take to read
STATUS_MAX = 2000   # units of the digest
STATUS_ROOM = STATUS_MAX + 120  # the digest's room in part 1, with its heading and its cut note
HEAD = "[harness] Your context was compacted. Your brief and the run's status follow."

d = {}
if not COUNT:
    try:
        d = json.loads(sys.stdin.read() or "{}")
        d = d if isinstance(d, dict) else {}
    except ValueError:
        d = {}
if not COUNT and PART == 1:
    try:
        os.makedirs(RECDIR, exist_ok=True)
        with open(RECDIR + "/rebrief.jsonl", "a") as f:
            f.write(json.dumps(dict(ts=round(time.time(), 3), agent=AGENT, source=d.get("source"),
                                    session=d.get("session_id"))) + "\n")
    except OSError as e:
        print("[harness] (rebrief: could not write the record: %s)" % e, file=sys.stderr)

KEEP = ("## Why you are rejoining", "## Limits")     # never cut, with the opening paragraph and the digest


def orders():
    t = conf.tables()
    return ("The lead's orders (the working loop, the tables' layouts) are on the board: `team sql \"SELECT * FROM "
            "%s\"`; the crews are in `%s`, the to-do list in `%s`." % (t["announce"], t["assign"], t["subtasks"]))


def first(brief, status, n):
    """Part 1, under LIMIT: the [harness] line, then the brief in its own order, then the digest. The opening
    paragraph, "Why you are rejoining", Limits and the digest are kept whole; the other sections are kept
    while they fit beside the digest's room, each whole. Returns the text and the sections left out, joined."""
    U = fit.units
    parts = re.split(r"(?m)^(?=## )", brief)
    head, secs = parts[0], [(p.split("\n", 1)[0].strip(), p) for p in parts[1:]]
    fixed = U(HEAD) + 2 + U(head) + sum(U(p) for h, p in secs if h in KEEP) + 2 + STATUS_ROOM + 1
    room = LIMIT - fixed - 600          # 600: the marker
    out, cut = [head], []
    for h, p in secs:
        if h in KEEP or U(p) <= room:
            room -= 0 if h in KEEP else U(p)
            out.append(p)
        else:
            cut.append((h, p))
    if cut:
        names = ("the section%s %s of your brief" % ("" if len(cut) == 1 else "s", ", ".join('"%s"' % h[3:] for h, p in cut)))
        if n > 1:
            mark = ("[harness] Not here, to fit what Claude Code shows of one hook's output: %s. They come in the "
                    "other parts of this brief, each from a hook of its own: the outputs that start \"[harness] Your "
                    "brief, part\".\n\n" % names)
        else:
            mark = ("[harness] Cut here to fit what Claude Code shows of a hook's output: %s. They read as in the "
                    "brief you started from. %s\n\n" % (names, orders()))
        at = next((i for i, p in enumerate(out) if p.startswith("## Why you are rejoining")), len(out))
        out.insert(at, mark)
    text = "".join(out).rstrip("\n")
    whole = HEAD + "\n\n" + text + "\n\n" + status
    if U(whole) > LIMIT:      # the kept parts alone are too long (a very long opening): cut the brief's end
        tail = "\n[harness] (the brief is cut here to fit)"
        text = fit.head(text, max(0, LIMIT - U(HEAD) - U(status) - 4 - U(tail))) + tail
        whole = HEAD + "\n\n" + text + "\n\n" + status
    return whole, "".join(p for h, p in cut)


def later(rest, i, n):
    """Part i (2 or more) of n hooks: the sections part 1 left out, in parts; "" from a spare hook."""
    ps = fit.split(rest, LIMIT - 600)
    if i - 1 > len(ps):
        return ""
    out = ("[harness] Your brief, part %d of %d, after a compaction: sections part 1 had no room for. Part 1 "
           "has the rest of your brief and the run's status.\n\n%s" % (i, len(ps) + 1, ps[i - 2].rstrip("\n")))
    if i == n and len(ps) + 1 > n:
        names = [ln[3:].strip() for p in ps[n - 1:] for ln in p.splitlines() if ln.startswith("## ")]
        out += ("\n\n[harness] Your brief is longer than its hooks hold: what follows here in it is not shown%s. "
                "It reads as in the brief you started from. %s" % (
                    " (the section%s %s)" % ("" if len(names) == 1 else "s", ", ".join('"%s"' % x for x in names))
                    if names else "", orders()))
    return out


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
                           text=True, timeout=30, stdin=subprocess.DEVNULL).stdout.rstrip("\n")
except (OSError, subprocess.SubprocessError) as e:
    brief = "(the brief could not be rendered: %s)" % e
if COUNT or PART > 1:       # which sections part 1 leaves out does not depend on the digest
    rest = first(brief, "", max(2, PARTS))[1]
    if COUNT:
        print(1 + len(fit.split(rest, LIMIT - 600)) if rest else 1)
    else:
        out = later(rest, PART, PARTS) if rest else ""
        if out:
            print(out)
    sys.exit(0)
try:     # the gateway's own status text, read here: never through the agent's door (see the top)
    import gateway  # noqa: E402
    status = _within(lambda: gateway.status_view(AGENT)[1], STATUS_S)
    if status is None:
        status = "(the run's status could not be read within %d s: run `team status` yourself)" % STATUS_S
except Exception as e:      # the brief still goes back
    status = "(the run's status could not be read (%s): run `team status` yourself)" % e
if fit.units(status) > STATUS_MAX:
    status = fit.head(status, STATUS_MAX) + "\n(cut: run `team status` for the rest)"
status = "## The run now (`team status`)\n\n" + status
print(first(brief, status, PARTS)[0])
