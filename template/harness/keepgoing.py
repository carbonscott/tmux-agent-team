"""Stop hook: the harness's "keep going". An agent may not stop until the finish
line is reached (every statement on main), time runs out, the run stalls, or the team is paused."""
import json
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import conf  # noqa: E402

R = conf.R
STATE = conf.paths()["state"]
AGENT = sys.argv[1]
json.load(sys.stdin)

if os.path.exists(STATE + "/DONE") or os.path.exists(STATE + "/HALT") or os.path.exists(STATE + "/STALLED") \
        or os.path.exists("%s/removed/%s" % (STATE, AGENT)):
    sys.exit(0)
try:
    left = float(open(STATE + "/deadline").read()) - time.time()
except OSError:
    sys.exit(0)
if left <= 0:
    sys.exit(0)

# Loop guard: an agent that stops 6 times within 90 s is let go (timing.stop_guard_count,
# timing.stop_guard_window_s).
p = "%s/stops.%s" % (STATE, AGENT)
now = time.time()
try:
    ts = [t for t in json.load(open(p)) if now - t < conf.timing("stop_guard_window_s")]
except (OSError, ValueError):
    ts = []
ts.append(now)
json.dump(ts, open(p, "w"))
if len(ts) >= conf.timing("stop_guard_count"):
    sys.exit(0)

mins = int(left // 60)
if AGENT == "lead":
    why = ("[harness] The run is not finished: not every statement is done on main. Time left: %d min. Keep going: "
           "check `team status` and the board, unblock or move helpers, update %s. If there is nothing to "
           "do right now, run `team wait %d` and check again."
           % (mins, conf.tables()["announce"], conf.timing("lead_idle_wait_s")))
else:
    why = ("[harness] The run is not finished. Time left: %d min. Keep going: re-read the lead's orders in the "
           "database, claim open work or split work that is too hard. If nothing is open, run `team wait %d` "
           "and check again." % (mins, conf.timing("helper_idle_wait_s")))
print(json.dumps({"decision": "block", "reason": why}))
