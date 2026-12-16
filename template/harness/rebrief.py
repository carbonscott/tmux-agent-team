"""SessionStart hook (matcher compact): put an agent back on its feet after its context was compacted.
usage: rebrief.py <agent>   (Claude Code runs it; the hook's JSON is on stdin)

1. Appends one line to records/rebrief.jsonl: {ts, agent, source, session}, source and session
   from the hook's stdin ("compact" after an automatic or a manual compaction).
2. Prints what Claude Code adds to the agent's context: one [harness] line, the agent's
   rejoining brief (render.py <agent> --compact: the brief's first line comes right after the
   [harness] line), and a `team status` digest got by running the real bin/team status in the
   agent's workspace, through the gateway, as that agent. When the gateway does not answer in
   STATUS_S seconds, the digest says so and gives the error.

Claude Code shows the model at most 10,000 characters of a hook's output (over that, only a
file path and a preview), so the whole is kept under LIMIT characters: the brief is cut first,
with a line that says so.
"""
import json
import os
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import conf  # noqa: E402

R = conf.R
_P = conf.paths()
RECDIR, WSDIR = _P["records"], _P["workspaces"]
AGENT = sys.argv[1]
LIMIT = 9000        # characters; Claude Code's limit for one hook's output is 10,000
STATUS_S = 10       # seconds the gateway has to answer `team status`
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

py = os.path.join(R, "harness", "py")
try:
    brief = subprocess.run([py, R + "/harness/render.py", AGENT, "--compact"], capture_output=True,
                           text=True, timeout=30).stdout.rstrip("\n")
except (OSError, subprocess.SubprocessError) as e:
    brief = "(the brief could not be rendered: %s)" % e
env = dict(os.environ, PATH="%s/bin:%s" % (R, os.environ.get("PATH", "")))
try:
    r = subprocess.run([R + "/bin/team", "status"], cwd="%s/%s" % (WSDIR, AGENT), env=env,
                       capture_output=True, text=True, timeout=STATUS_S)
    status = (r.stdout + r.stderr).rstrip("\n") or "(team status printed nothing; exit %d)" % r.returncode
except subprocess.TimeoutExpired:
    status = "(the gateway did not answer `team status` within %d s: run `team status` yourself)" % STATUS_S
except OSError as e:
    status = "(team status could not be run: %s)" % e
if len(status) > 2000:
    status = status[:2000] + "\n(cut: run `team status` for the rest)"
status = "## The run now (`team status`)\n\n" + status
room = LIMIT - len(HEAD) - len(status) - 4
if len(brief) > room:
    cut = "\n[harness] (the brief is cut here: the rest is as in the brief you started from)"
    brief = brief[:max(0, room - len(cut))] + cut
print(HEAD + "\n\n" + brief + "\n\n" + status)
