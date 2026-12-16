#!/bin/bash
# Blocks until the run completes, stalls, pauses, or runs out of time, or MAX seconds pass (default
# 540: config.json timing.wait_run_max_s).
# First line of output: DONE, STALLED, HALT, TIME UP, or STILL RUNNING, then the team's session
# name in brackets (e.g. "DONE [my-team]"). Exit status 0.
# A run that has not been launched yet (no state/deadline: ./launch.sh writes it) prints
# "NOT LAUNCHED [<session>]" and one line saying so, and exits 5. A launch that is under way (its tmux
# session is up) is given up to 90 s (TEAM_LAUNCH_WAIT_S) to write the deadline first.
R=$(cd "$(dirname "$0")/.." && pwd); eval "$("$R/harness/py" "$R/harness/conf.py" --sh-pinned)"
MAX=${1:-$T_WAIT_RUN_MAX_S}; MAX=${MAX%.*}; t0=$(date +%s); S=$SESSION
# launch.sh writes the deadline after the windows it starts first and the record sink's check (up to
# about a minute): while its tmux session is up, wait for it, for at most LAUNCH_WAIT_S
LAUNCH_WAIT_S=${TEAM_LAUNCH_WAIT_S:-90}
while [ ! -e "$STATE/deadline" ] && tmux has-session -t "=$S" 2>/dev/null && [ $(( $(date +%s) - t0 )) -lt "$LAUNCH_WAIT_S" ]; do
  sleep 0.5
done
if [ ! -e "$STATE/deadline" ]; then
  echo "NOT LAUNCHED [$S]"
  echo "this run has not been launched yet (no $STATE/deadline): run ./launch.sh first, then wait-run.sh"
  exit 5
fi
while true; do
  [ -e "$STATE/DONE" ] && { echo "DONE [$S]"; break; }
  [ -e "$STATE/STALLED" ] && { echo "STALLED [$S]"; cat "$STATE/STALLED"; echo; break; }
  [ -e "$STATE/HALT" ] && { echo "HALT [$S]"; cat "$STATE/HALT"; break; }
  "$R/harness/py" -c "import time,sys;sys.exit(0 if time.time()>float(open('$STATE/deadline').read()) else 1)" && { echo "TIME UP [$S]"; break; }
  [ $(( $(date +%s) - t0 )) -ge $MAX ] && { echo "STILL RUNNING [$S]"; break; }
  sleep "$T_WAIT_RUN_POLL_S"
done
echo "done on main: $(cat "$STATE/landed.json" 2>/dev/null || echo '[]')"
