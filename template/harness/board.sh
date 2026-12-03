#!/bin/bash
# Live view for people: run state plus the team's board, refreshed every 10 seconds
# (config.json timing.board_refresh_s).
R=$(cd "$(dirname "$0")/.." && pwd); eval "$("$R/harness/py" "$R/harness/conf.py" --sh-pinned)"
while true; do clear; COLUMNS=$(tput cols 2>/dev/null || echo 200) "$R/harness/py" "$R/harness/board.py"; sleep "$T_BOARD_REFRESH_S"; done
