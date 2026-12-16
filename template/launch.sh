#!/bin/bash
# Start the team in one tmux session: gateway, board, one window per agent, reminders.
#   ./launch.sh              start a new run
#   ./launch.sh --resume     continue an interrupted run: the same board, main and removals; the
#                            deadline moves later by the time the run was down (harness/runstate.py)
#   ./launch.sh --relaunch   start a new team on a run whose team was stopped (./teardown.sh): the
#                            same repository, main and board, fresh sessions for the agents now in
#                            config.json. The time down is given back; a stall is cleared.
set -eu
R=$(cd "$(dirname "$0")" && pwd); cfg() { "$R/harness/py" "$R/harness/cfg.py" "$1"; }
CONF=$("$R/harness/py" "$R/harness/conf.py" --sh) || { echo "Nothing was started."; exit 1; }; eval "$CONF"
S=$SESSION; MODE=${1:-}
case "$MODE" in ""|--resume|--relaunch) ;; *) echo "usage: ./launch.sh [--resume | --relaunch]"; exit 2;; esac
tmux has-session -t "=$S" 2>/dev/null && { echo "tmux session $S already exists"; exit 1; }
[ -d "$WSDIR" ] || { echo "run ./setup.sh first"; exit 1; }
# config.json may have changed since setup (before a resume, say): check it again
"$R/harness/py" "$R/harness/profiles.py" --check || { echo "fix profile / agent_profiles / sandbox in config.json. Nothing was started."; exit 1; }
"$R/harness/py" "$R/harness/exam.py" --check || { echo "Nothing was started."; exit 1; }
RUN=$("$R/harness/py" "$R/harness/runstate.py")
BRIEF=$MODE      # which brief the agents start from: the first one, --resume (rejoin) or --takeover
if [ -z "$MODE" ]; then
  case "$RUN" in
    INTERRUPTED*) echo "This run was interrupted: it started, is not complete, and its tmux session is gone."
                  echo "  ./launch.sh --resume       continue it: same board, same main, the time it was down given back"
                  echo "  ./launch.sh --relaunch     start a new team on it: same board and main, fresh sessions"
                  echo "  ./teardown.sh --archive    put it away as one sealed file"
                  echo "Nothing was started."; exit 1;;
    complete*|ended*) echo "This work directory holds a run that is $RUN"
                  echo "Put it away with ./teardown.sh --archive before starting another. Nothing was started."; exit 1;;
  esac
  rm -f "$STATE"/DONE "$STATE"/STALLED "$STATE"/HALT "$STATE"/task.sha "$STATE"/stops.* "$STATE"/removed/* 2>/dev/null || true
  [ -e "$STATE/landed.json" ] || echo '[]' > "$STATE/landed.json"
  # a board that already holds an earlier team's tables (a board location that was given): the
  # agents start from the takeover brief, and the lead adopts the board instead of setting it up
  [ "$("$R/harness/py" "$R/harness/runstate.py" --board-used)" = yes ] && BRIEF=--takeover
else
  "$R/harness/py" "$R/harness/extend.py" --pending || { echo "Nothing was started."; exit 1; }
  if [ "$MODE" = --relaunch ]; then
    # workspaces and settings for agents the new team adds
    ( cd "$R" && ./setup.sh ) > "$STATE/setup.relaunch.log" 2>&1 || { cat "$STATE/setup.relaunch.log"; echo "setup.sh failed. Nothing was started."; exit 1; }
    BRIEF=--takeover
  fi
  "$R/harness/py" "$R/harness/runstate.py" "$MODE"
  rm -f "$STATE"/stops.* 2>/dev/null || true
fi
# each relay endpoint, one line: up, down (its session is not started), refused (it lands on this machine)
# or unchecked (its machine check could not be completed, and why)
"$R/harness/py" "$R/harness/gateway.py" --relays check || true
# the sandbox can hide only what exists, so name the home directory's entries again now
OUT=$("$R/harness/py" "$R/harness/mk_settings.py")
grep -A9 '^WARNING' <<<"$OUT" || true   # an unwalled run says so on every launch
tmux new-session -d -s "$S" -n gateway -c "$R" "$R/harness/py -u $R/harness/gateway.py; exec bash"
tmux set-option -t "=$S:" remain-on-exit on
tmux new-window -d -t "=$S:" -n board -c "$R" "bash $R/harness/board.sh; exec bash"
# config.json "record_sink": the shipper sends every line of records/ to the sink, in its own window
if "$R/harness/py" "$R/harness/sink.py" on; then
  "$R/harness/py" "$R/harness/sink.py" check || true
  tmux new-window -d -t "=$S:" -n sink -c "$R" "$R/harness/py -u $R/harness/sink.py run; exec bash"
fi
if [ -z "$MODE" ]; then
  sleep 1
  "$R/harness/py" -c "import time;open('$STATE/deadline','w').write(str(time.time()+$(cfg budget_min)*60))"
  date +%s > "$STATE/started"; cp "$STATE/started" "$STATE/stall_from"   # stall clock: see stall_min
fi
for a in $(cfg agents); do
  # a helper the boss removed stays removed: it gets no window and the gateway still refuses it
  [ "$MODE" = --resume ] && [ -e "$STATE/removed/$a" ] && continue
  tmux new-window -d -t "=$S:" -n $a -c "$WSDIR/$a" "TEAM_REMOTE_CONTROL=${TEAM_REMOTE_CONTROL:-} bash $R/harness/run-agent.sh $a $BRIEF"
done
tmux new-window -d -t "=$S:" -n reminders -c "$R" "bash $R/harness/remind.sh; exec bash"
tmux list-windows -t "=$S:" -F '#{window_index} #{window_name}'
echo "If an agent window asks whether to trust its workspace folder, answer it (harness/boss.sh trust)."
