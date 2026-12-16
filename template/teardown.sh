#!/bin/bash
# Stop everything this run started.
#   ./teardown.sh                  stop the tmux session, the gateway and the agent sessions; keep the files
#   ./teardown.sh --archive [DIR]  stop, seal the repository and the records into one dated file in DIR
#                                  (default: the folder that holds this work directory), then delete the
#                                  run's files. Nothing is deleted unless the file was written and read back.
#   ./teardown.sh --purge          stop, then delete the run's files for good, keeping nothing
# With a record sink (config.json "record_sink"), every mode first sends what records/ holds beyond
# what the sink has, then compares every file with the sink's copy and says whether every line is
# there and identical; when not, it names each file and teardown.sh exits non-zero.
# A board or a tools folder whose location was given (config.json "paths", TEAM_BOARD_DB,
# TEAM_TOOLS_DIR) is never deleted: it is meant to outlive the run.
R=$(cd "$(dirname "$0")" && pwd)
mode=${1:-}
case "$mode" in
  ""|--purge) ;;
  --archive) DEST=${2:-$(dirname "$R")}
             "$R/harness/py" "$R/harness/archive.py" --check "$DEST" || exit 1;;
  *)         sed -n 2,12p "$0"; exit 2;;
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
purge() { "$R/harness/py" "$R/harness/purge.py"; }
case "$mode" in
  --purge)   purge;;
  --archive) f=$("$R/harness/py" "$R/harness/archive.py" "$DEST") && [ -s "$f" ] ||
               { echo "the archive was not written: the run is stopped and its files are kept"; exit 1; }
             purge
             echo "archived: $f";;
esac
exit $FLUSHED
