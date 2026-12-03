#!/bin/bash
# Installs what this task's checker needs into tools/. setup.sh runs it once, before any agent
# starts, because agents have no network. Replace it for your own task, or delete it.
set -eu
R=$(cd "$(dirname "$0")/.." && pwd)
# the tools folder: setup.sh names it in TEAM_TOOLS (tools/ here, unless config.json "paths" moved it)
TOOLS=${TEAM_TOOLS:-$R/tools}; mkdir -p "$TOOLS/bin"
# the task's own environment, built by uv on the work directory's Python (tools/py, from setup.sh)
uv venv -q --python "$TOOLS/py/bin/python" "$TOOLS/venv"
uv pip install -q --python "$TOOLS/venv/bin/python" pytest
# tools/bin is on the agents' PATH and on the merge job's PATH
printf '#!/bin/sh\nexec "%s/venv/bin/python" -m pytest -p no:cacheprovider "$@"\n' "$TOOLS" > "$TOOLS/bin/pytest"
chmod +x "$TOOLS/bin/pytest"
