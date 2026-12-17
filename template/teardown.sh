#!/bin/bash
# Stop everything this run started.
#   ./teardown.sh                  stop the tmux session, the gateway and the agent sessions; keep the files
#   ./teardown.sh --archive [DIR]  stop, seal the repository and the records into one dated file in DIR
#                                  (default: the folder that holds this work directory), then delete the
#                                  run's files. Nothing is deleted unless the file was written and read back.
#   ./teardown.sh --purge          stop, then delete the run's files for good, keeping nothing
# With a record sink (config.json "record_sink"), every mode first sends what records/ holds beyond
# what the sink has, then compares every file with the sink's copy and says whether every line is
# there and identical; when not, it names each file and teardown.sh exits non-zero, and --archive
# and --purge stop there, keeping every file (state/sink.json, state/sink_run included), unless
# --force is given too.
# A board or a tools folder whose location was given (config.json "paths", TEAM_BOARD_DB,
# TEAM_TOOLS_DIR) is never deleted: it is meant to outlive the run. The board's archive (the rows
# archive passes moved off it, beside the board) goes or stays with the board, and never into the
# sealed file, which leaves the board out.
R=$(cd "$(dirname "$0")" && pwd)
FORCE=; args=()
for x in "$@"; do [ "$x" = --force ] && FORCE=1 || args+=("$x"); done
set -- "${args[@]}"
mode=${1:-}
case "$mode" in
  ""|--purge) ;;
  --archive) DEST=${2:-$(dirname "$R")}
             "$R/harness/py" "$R/harness/archive.py" --check "$DEST" || exit 1;;
  *)         sed -n 2,16p "$0"; exit 2;;
esac
eval "$("$R/harness/py" "$R/harness/conf.py" --sh-pinned)"
tmux kill-session -t "=$SESSION" 2>/dev/null && echo "tmux session stopped"
# the gateway holds a lock on config.json while it serves: stop whoever holds it, however it was
# started; then, for a gateway that did not take the lock, the old way
"$R/harness/py" "$R/harness/runstate.py" --stop-gateway
pkill -f "$R/harness/gateway.py" 2>/dev/null && echo "gateway stopped"
# agent sessions take a few seconds to exit after their windows close
left() { "$R/harness/py" "$R/harness/runstate.py" --left; }
free() { "$R/harness/py" "$R/harness/runstate.py" --lock >/dev/null; }
for i in $(seq "${T_TEARDOWN_WAIT_S%.*}"); do [ -z "$(left)" ] && free && break; sleep 1; done
if [ -z "$(left)" ] && free; then echo "nothing from this run is still running"
else
  [ -n "$(left)" ] && echo "still running (process ids): $(left)"
  free || echo "still running: $("$R/harness/py" "$R/harness/runstate.py" --lock)"
fi
# config.json "record_sink": stop the shipper, then send what is left, before anything is archived or deleted
pkill -f "$R/harness/sink.py run" 2>/dev/null
"$R/harness/py" "$R/harness/sink.py" flush; FLUSHED=$?
if [ "$FLUSHED" != 0 ] && [ -n "$mode" ] && [ -z "$FORCE" ]; then
  echo "teardown.sh $mode stopped here: the record sink does not hold every line of records/ as it is here (above)."
  echo "The run is stopped and every file is kept, state/sink.json and state/sink_run included. Either:"
  echo "  start the sink again (or fix what the lines above name), then run ./teardown.sh $mode again; or"
  echo "  keep the sink's copy first (harness/boss.sh sink-fetch <dir>), then ./teardown.sh $mode --force"
  exit 1
fi
[ "$FLUSHED" != 0 ] && [ -n "$mode" ] && echo "--force: going on with $mode although the sink does not hold every line"
purge() { "$R/harness/py" "$R/harness/purge.py"; }
case "$mode" in
  --purge)   purge;;
  --archive) f=$("$R/harness/py" "$R/harness/archive.py" "$DEST") && [ -s "$f" ] ||
               { echo "the archive was not written: the run is stopped and its files are kept"; exit 1; }
             purge
             echo "archived: $f";;
esac
exit $FLUSHED
