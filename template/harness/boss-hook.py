"""SessionStart hook for the boss's own Claude Code session: the boss's notes and every team's state
back in its context after a compaction (and at the start of a session).
usage: boss-hook.py <notes file>   (harness/boss.sh arm-boss <notes file> writes the settings that run it)

Prints one [boss-hook] line, the notes file (BOSS.md) whole, then one line per team the boss runs:

  [<session>] RUNNING, 2/3 done, 25 min left, last seen: lead 0 min ago, h1 3 min ago, h2 never

The teams are the work directories named in the notes file on lines of the form

  team: <absolute path of a work directory>

(a leading "- " or "* " is allowed). With no such line, the notes file's own folder is taken when it
is a work directory. Each line comes from that team's own harness/seen.py --line, so each team is
read with its own settings. Appends {ts, source, session, teams} to boss-hook.jsonl beside the notes.

Claude Code shows the model at most 10,000 characters of a hook's output, so the whole is kept under
LIMIT: the team lines are kept, and the notes are cut, with a line that says where to read the rest.
"""
import json
import os
import re
import subprocess
import sys
import time

LIMIT = 9000
TEAM = re.compile(r"^\s*(?:[-*]\s+)?team:\s*(\S.*?)\s*$")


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


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: boss-hook.py <notes file>")
    notes = os.path.abspath(os.path.expanduser(sys.argv[1]))
    try:
        d = json.loads(sys.stdin.read() or "{}") if not sys.stdin.isatty() else {}
        d = d if isinstance(d, dict) else {}
    except ValueError:
        d = {}
    try:
        text = open(notes).read()
    except OSError as e:
        text = "(the notes file cannot be read: %s)" % e
    dirs = teams(notes, text)
    lines = [team_line(t) for t in dirs] or ["(no team: lines in %s, and its folder is not a work directory)" % notes]
    try:
        with open(os.path.join(os.path.dirname(notes), "boss-hook.jsonl"), "a") as f:
            f.write(json.dumps(dict(ts=round(time.time(), 3), source=d.get("source"), session=d.get("session_id"),
                                    teams=dirs)) + "\n")
    except OSError:
        pass
    why = {"compact": "Your context was compacted.", "startup": "A new session.",
           "resume": "A resumed session.", "clear": "Your context was cleared."}.get(d.get("source"), "")
    head = ("[boss-hook] %s Your notes (%s) and one status line per team follow." % (why, notes)).replace("  ", " ")
    status = "## Your teams now (%d)\n\n%s" % (len(dirs), "\n".join(lines))
    room = LIMIT - len(head) - len(status) - 30
    if len(text) > room:
        cut = "\n[boss-hook] (the notes are cut here: %d of %d characters shown; read the rest in %s)" % (
            max(0, room - 200), len(text), notes)
        text = text[:max(0, room - 200)] + cut
    print("%s\n\n## %s\n\n%s\n\n%s" % (head, os.path.basename(notes), text.rstrip("\n"), status))


if __name__ == "__main__":
    main()
