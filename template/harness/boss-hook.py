"""SessionStart hooks for the boss's own Claude Code session: its brief, its newest log lines and every
team's state, put in its context at the start of a session and again after a compaction, resume or /clear.
usage: boss-hook.py --live <notes>        the [boss-hook] lines, the newest log lines, one status line per team
       boss-hook.py --part I/N <notes>    part I of the brief (N: how many part hooks arm-boss wrote)
       boss-hook.py --count <notes>       how many parts the brief needs now
       boss-hook.py <notes>               all of it in one output, as far as one hook's output holds it
(harness/boss.sh arm-boss <notes> writes the settings that run them.)

The notes file (BOSS.md) has two parts. The brief, everything above its line "## Log", is written at
the hand-off and stays as it is: why the run exists, the plan, the decisions and who made them, what
the user wants, what the boss may decide alone, and a path or a URL for anything long. The log, from
"## Log" on, is where the boss adds lines while the run goes.

Claude Code shows the model at most 10,000 UTF-16 units of each hook's output, and over that only a
file path and a preview (fit.py). So the brief is split into parts (fit.split: before a "## " heading
where it can be) that each fit in one hook's output with its label, and arm-boss writes one hook per
part, and one spare. Hooks finish in any order, so each part says its number and which lines of the
notes it holds. A spare hook prints nothing. If the brief has grown past the hooks written for it, the
last one says which lines are not shown and where to read them.

The live hook prints one [boss-hook] line, how to get the skill's steps back (a compaction may
summarise them away), the newest lines of the log (LOG_ROOM units at most), then one line per team:

  [<session>] RUNNING, 2/3 done, 25 min left, last seen: lead 0 min ago, h1 3 min ago, h2 never

and appends {ts, source, session, teams} to boss-hook.jsonl beside the notes (launch-boss.sh waits
for its startup line). The teams are the work directories named in the notes on lines of the form

  team: <absolute path of a work directory>

(a leading "- " or "* " is allowed). With no such line, the notes file's own folder is taken when it
is a work directory. Each line comes from that team's own harness/seen.py --line, so each team is
read with its own settings.
"""
import json
import os
import re
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fit  # noqa: E402

LOG_ROOM = 3000     # units of the log's newest lines in the live hook's output
LABEL_ROOM = 800    # units for a part's label and the note of a brief grown too long, besides the path twice
SKILL = ("You are the boss of the team%s below, run with the tmux-agent-team skill. If that skill's steps are no "
         "longer in your context, load it again (the Skill tool, tmux-agent-team) and read \"While it runs\" and "
         "\"Finish\" before you act. Leave your brief as it is; add new log lines at the end of your notes, under "
         "their line \"## Log\".")
TEAM = re.compile(r"^\s*(?:[-*]\s+)?team:\s*(\S.*?)\s*$")
LOG = re.compile(r"(?mi)^## log[ \t]*$")
WHY = {"compact": "Your context was compacted.", "startup": "A new session.", "resume": "A resumed session.",
       "clear": "Your context was cleared."}


def brief_log(text):
    """(brief, log): the brief is the notes above their first line "## Log", the log is the rest."""
    m = LOG.search(text)
    return (text, "") if not m else (text[:m.start()], text[m.start():])


def parts(notes, brief):
    """The brief in parts, each small enough for one hook's output with its label."""
    return fit.split(brief, fit.BUDGET - LABEL_ROOM - 2 * fit.units(notes)) if brief.strip() else []


def teams(notes, text):
    out = []
    for ln in text.splitlines():
        m = TEAM.match(ln)
        if m and m.group(1) not in out:
            out.append(m.group(1))
    if not out:
        here = os.path.dirname(notes)
        if os.path.isfile(os.path.join(here, "harness", "seen.py")):
            out.append(here)
    return out


def team_line(d):
    if not os.path.isabs(d):
        return "[?] %s: not an absolute path; write team: <absolute path of the work directory>" % d
    seen = os.path.join(d, "harness", "seen.py")
    if not os.path.isfile(seen):
        return "[?] %s: no team here (no harness/seen.py)" % d
    try:
        r = subprocess.run([os.path.join(d, "harness", "py"), seen, "--line"], capture_output=True, text=True,
                           timeout=20, cwd=d)
        ln = r.stdout.strip().splitlines()
        return ln[-1] if r.returncode == 0 and ln else "[?] %s: seen.py failed: %s" % (
            d, (r.stderr.strip().splitlines() or ["exit %d" % r.returncode])[-1][:200])
    except subprocess.TimeoutExpired:
        return "[?] %s: no answer within 20 s" % d
    except OSError as e:
        return "[?] %s: %s" % (d, e)


def part(notes, text, i, n):
    """Part i of the brief, labelled; "" from a spare hook; the last hook names what is not shown."""
    brief = brief_log(text)[0]
    ps = parts(notes, brief)
    if not ps:
        return ("[boss-hook] Your brief is empty: your notes (%s) have nothing above their line \"## Log\"."
                % notes) if i == 1 else ""
    if i > len(ps):
        return ""
    a, b = fit.lines_of(ps, i - 1)
    out = ("[boss-hook] Your brief, part %d of %d: lines %d to %d of %s. Your brief is your notes above their "
           "line \"## Log\"; its parts come from hooks of their own, in any order.\n\n%s"
           % (i, len(ps), a, b, notes, ps[i - 1].rstrip("\n")))
    if i == n and len(ps) > n:
        a = fit.lines_of(ps, n)[0]
        b = fit.lines_of(ps, len(ps) - 1)[1]
        out += ("\n\n[boss-hook] Your brief has grown past the %d parts its hooks were written for: lines %d to %d "
                "are not shown here. Read them now in %s. To have them shown, arm the notes again "
                "(harness/boss.sh arm-boss) and start a new session with them." % (n, a, b, notes))
    return out


def record(notes, d, dirs):
    try:
        with open(os.path.join(os.path.dirname(notes), "boss-hook.jsonl"), "a") as f:
            f.write(json.dumps(dict(ts=round(time.time(), 3), source=d.get("source"), session=d.get("session_id"),
                                    teams=dirs)) + "\n")
    except OSError:
        pass


def live(notes, text, d, dirs, lines, brief_room=None):
    """The live output: the [boss-hook] lines, the newest log lines, one status line per team. With
    brief_room, the brief too, cut to brief_room units (one hook for it all)."""
    brief, log = brief_log(text)
    nb = len(parts(notes, brief))
    if brief_room is None:
        about = ("Your brief, your notes above their line \"## Log\", comes in %d part%s, each from a hook of its "
                 "own: the outputs that start \"[boss-hook] Your brief, part\". Your log's newest lines and one "
                 "status line per team follow." % (nb, "" if nb == 1 else "s"))
    else:
        about = "Your notes (%s) and one status line per team follow." % notes
    out = ("[boss-hook] %s %s" % (WHY.get(d.get("source"), ""), about)).replace("  ", " ")
    out += "\n" + SKILL % ("" if len(dirs) == 1 else "s")
    if brief_room is not None:
        out += "\n\n## Your brief (%s, above its line \"## Log\")\n\n" % notes + fit.clip(
            brief.rstrip("\n"), brief_room, "\n[boss-hook] (your brief is cut here to fit: read the rest in %s)" % notes)
    if log:
        first = brief.count("\n") + 1
        rows = log.rstrip("\n").split("\n")
        tail, n = [], 0
        for r in reversed(rows[1:]):
            n += fit.units(r) + 1
            if n > LOG_ROOM:
                break
            tail.insert(0, r)
        last = first + len(rows) - 1
        out += ("\n\n## Your log (lines %d to %d of %s; the log starts at line %d)\n\n%s"
                % (last - len(tail) + 1, last, notes, first, "\n".join(tail) or "(no lines yet)"))
    else:
        out += ("\n\n## Your log\n\n(your notes have no line \"## Log\": all of them are your brief. Add that "
                "line at their end and write your log under it.)")
    status = "\n\n## Your teams now (%d)\n\n" % len(dirs) + "\n".join(lines)
    note = "\n[boss-hook] (more team lines than fit here: run harness/boss.sh status in each team)"
    return out + fit.clip(status, max(0, fit.BUDGET - fit.units(out)), note)


def main():
    a = sys.argv[1:]
    mode = a.pop(0) if a and a[0] in ("--live", "--part", "--count") else ""
    ij = a.pop(0) if mode == "--part" and a else ""
    if len(a) != 1 or (mode == "--part" and not re.fullmatch(r"[1-9][0-9]*/[1-9][0-9]*", ij)):
        sys.exit("usage: boss-hook.py [--live | --part I/N | --count] <notes file>")
    notes = os.path.abspath(os.path.expanduser(a[0]))
    try:
        text = open(notes).read()
    except OSError as e:
        text = "(the notes file cannot be read: %s)" % e
    if mode == "--count":
        print(len(parts(notes, brief_log(text)[0])))
        return
    try:
        d = json.loads(sys.stdin.read() or "{}") if not sys.stdin.isatty() else {}
        d = d if isinstance(d, dict) else {}
    except ValueError:
        d = {}
    if mode == "--part":
        i, n = map(int, ij.split("/"))
        out = part(notes, text, i, n)
    else:
        dirs = teams(notes, text)
        lines = [team_line(t) for t in dirs] or ["(no team: lines in %s, and its folder is not a work directory)"
                                                  % notes]
        record(notes, d, dirs)
        if mode == "--live":
            out = live(notes, text, d, dirs, lines)
        else:   # one hook for it all: the brief gets what the rest leaves of the budget
            room = fit.BUDGET - fit.units(live(notes, text, d, dirs, lines, 0)) - 100
            out = live(notes, text, d, dirs, lines, max(0, room))
    if out:
        print(fit.clip(out, fit.BUDGET, "\n[boss-hook] (cut here to fit: read the rest in %s)" % notes))


if __name__ == "__main__":
    main()
