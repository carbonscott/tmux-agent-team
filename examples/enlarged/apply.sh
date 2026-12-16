#!/bin/bash
# Lays the enlarged (15-statement) example task over a fresh copy of the template that has not
# been set up yet.   usage: examples/enlarged/apply.sh <work dir>
set -eu
[ $# -eq 1 ] || { echo "usage: $0 <work dir>" >&2; exit 2; }
H=$(cd "$(dirname "$0")" && pwd)
W=$1
[ -f "$W/config.json" ] || { echo "refusing: $W/config.json is missing (give a fresh copy of the template)" >&2; exit 1; }
[ ! -e "$W/central.git" ] || { echo "refusing: $W/central.git exists (the work dir is already set up)" >&2; exit 1; }
[ ! -e "$W/paths.pin.json" ] || { echo "refusing: $W/paths.pin.json exists (the work dir is already set up)" >&2; exit 1; }
[ "$(cd "$W" && pwd -P)" != "$(cd "$(dirname "$0")/../../template" 2>/dev/null && pwd -P)" ] || { echo "refusing: $W is the repository's own template: copy it first" >&2; exit 1; }
mkdir -p "$W/task"
rm -rf "$W/task/seed" "$W/task/probe"
cp -r "$H/seed" "$W/task/seed"
cp "$H/install.sh" "$W/task/install.sh"
cp -r "$H/probe" "$W/task/probe"
python3 - "$W/config.json" "$H/config.task.json" <<'PY'
import json, sys
cfg_path, task_path = sys.argv[1:]
cfg = json.load(open(cfg_path))
cfg["task"] = json.load(open(task_path))
with open(cfg_path, "w") as f:
    json.dump(cfg, f, indent=2)
    f.write("\n")
PY
n=$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["task"]["statements"]))' "$W/config.json")
echo "applied the enlarged task to $W:"
echo "  task/seed/      replaced ($(ls "$W/task/seed/tests" | wc -l) test files)"
echo "  task/install.sh and task/probe/ copied"
echo "  config.json     task block set ($n statements); every other key left as it was"
echo "next: set \"agents\" and \"budget_min\" in $W/config.json, then continue with the setup steps"
