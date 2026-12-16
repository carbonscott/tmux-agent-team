#!/bin/bash
# A time-left reminder typed into the lead's window every 5 minutes (config.json timing.remind_s;
# TEAM_REMIND_S overrides it). Quiet while the team is paused or the run is stalled (boss.sh
# unstall may reopen it); it stops only when the run is complete or out of time. boss.sh extend
# starts it again when it gives a complete run new work.
R=$(cd "$(dirname "$0")/.." && pwd); eval "$("$R/harness/py" "$R/harness/conf.py" --sh-pinned)"; S=$SESSION
while sleep "${TEAM_REMIND_S:-$T_REMIND_S}"; do
  [ -e "$STATE/DONE" ] && { echo "run complete; reminders stop"; break; }
  # the stall flag: state/STALLED, in the run's state folder
  [ -e "$STATE/STALLED" ] && { echo "run stalled; no reminder (boss.sh unstall would reopen it)"; continue; }
  [ -e "$STATE/HALT" ] && { echo "team paused; no reminder"; continue; }
  left=$("$R/harness/py" -c "import time;print(int((float(open('$STATE/deadline').read())-time.time())//60))")
  [ "$left" -le 0 ] && { echo "time is up"; break; }
  msg="[harness] Time left: $left min. Done: $("$R/harness/py" -c "import json;print(' '.join(json.load(open('$STATE/landed.json'))) or 'nothing yet')"). Keep going."
  tmux send-keys -t "=$S:=lead" -l "$msg"; sleep 0.5; tmux send-keys -t "=$S:=lead" Enter
  echo "$(date +%T) sent: $msg"
done
