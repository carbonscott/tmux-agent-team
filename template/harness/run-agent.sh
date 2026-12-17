#!/bin/bash
# Runs one agent's Claude Code session inside its tmux window. usage: run-agent.sh <id> [--resume | --takeover]
# With --resume the agent starts, as a fresh session, from the brief for rejoining a run; with
# --takeover, from the brief for a new team that starts where an earlier one stopped.
R=$(cd "$(dirname "$0")/.." && pwd); A=$1
eval "$("$R/harness/py" "$R/harness/conf.py" --sh-pinned)"
cd "$WSDIR/$A" || exit 1
# auto memory off (also in the settings file): an agent does not load the owner's notes on this folder
export PATH=$R/bin:$TOOLS/bin:$PATH CLAUDE_CODE_STOP_HOOK_BLOCK_CAP=100000 CLAUDE_CODE_DISABLE_AUTO_MEMORY=1
# the compaction window is the run's (autoCompactWindow in the agent's settings): a variable left in the shell that
# started the run would beat it without a word, so none reaches the session
unset CLAUDE_CODE_AUTO_COMPACT_WINDOW CLAUDE_AUTOCOMPACT_PCT_OVERRIDE
PROMPT="$("$R/harness/py" "$R/harness/render.py" "$A" ${2:+"$2"})"
RC=(); [ -n "${TEAM_REMOTE_CONTROL:-}" ] && RC=(--remote-control "team-$A")
# config.json: "model" (empty means Claude Code's default) and "effort" (default medium)
MODEL=$("$R/harness/py" -c "import json;print(json.load(open('$R/config.json')).get('model') or '')")
EFFORT=$("$R/harness/py" -c "import json;print(json.load(open('$R/config.json')).get('effort') or 'medium')")
[ -n "$MODEL" ] && RC+=(--model "$MODEL")
# The agent's profile (harness/profiles.py: a preset or a set of knobs) decides its tools. The default (no profile
# given) adds web, subagents, skills and slash commands to the shell and file tools; the sealed preset has
# only those, with slash commands off. The sandbox stays on in both. No profile has MCP servers
# (--strict-mcp-config); sessions may still be offered EndConversation and tools that plugins
# register, which the monitor (hook.py) refuses.
read -r PROFILE TOOLS_LIST SLASH <<<"$("$R/harness/py" "$R/harness/profiles.py" "$A")"
[ -n "$TOOLS_LIST" ] || { echo "no profile for $A: check config.json (harness/profiles.py --check)"; exec bash; }
[ "$SLASH" = slash-on ] || RC+=(--disable-slash-commands)
# "--" keeps the brief from being read as another tool name.
# --setting-sources project,local: the owner's ~/.claude/settings.json (permissions.allow, autoMode
# rules, env, statusLine, plugins, hooks) is not loaded; the agent's own --settings file still is.
# The run's Claude Code (harness/claudepin.py): the binary recorded at setup, with its updater off; `claude` from
# PATH for a run with no record. A recorded binary that is missing is refused: never another version.
CLAUDE=$("$R/harness/py" "$R/harness/claudepin.py" --bin) || { echo "[$A not started: see the line above]"; exec bash; }
[ "$CLAUDE" = claude ] || export DISABLE_AUTOUPDATER=1
"$CLAUDE" --name "team-$A" "${RC[@]}" \
  --settings "$R/harness/settings/$A.json" --setting-sources project,local \
  --permission-mode auto --effort "$EFFORT" \
  --tools "$TOOLS_LIST" --strict-mcp-config \
  -- "$PROMPT"
echo "[claude exited; shell kept open so the window persists]"; exec bash
