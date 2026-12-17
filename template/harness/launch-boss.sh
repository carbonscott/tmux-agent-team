#!/bin/bash
# Hand the run to a boss session: start the boss's own Claude Code session in a tmux session of its own,
# armed against compaction. The planning session (the one that planned the run with the user) runs it
# after ./setup.sh; the boss session then takes the run from step 4 (Test before launch) to the finish.
#
# usage: harness/launch-boss.sh [--notes FILE] [--trust] [--no-rc] [--prompt TEXT] [-- <claude arguments>]
#
#   1. Arms the notes (boss.sh arm-boss): boss.settings.json beside them, SessionStart hooks that print
#      the brief (the notes above "## Log", a hook per part), the log's newest lines and one status line
#      per team at the start of the session and again after every compaction, resume or /clear. The boss
#      starts from the same brief it gets back after a compaction.
#   2. Starts `claude --name boss-<session> --remote-control boss-<session> --settings <that file>` in the
#      tmux session boss-<session>, in the work directory. Its first message loads this skill
#      (/tmux-agent-team) and says to go on from the first step not yet done.
#   3. Waits up to 90 s for the hook's own record of the session's start (a "startup" line in
#      boss-hook.jsonl beside the notes): the session is up and its hook ran.
#
#   --notes FILE   the boss's notes (default: BOSS.md in the work directory); it must exist
#   --trust        answer yes to Claude Code's folder-trust prompt for the work directory, if it asks
#                  (without it the prompt is left for the user, and the script exits 4)
#   --no-rc        no Remote Control
#   --prompt TEXT  the first message, in place of the default
#   -- ...         arguments for claude itself, e.g. -- --permission-mode auto --model claude-opus-5-5
#   BOSS_TMUX_SOCKET=<name> starts it on a private tmux server (tmux -L <name>); a team the boss
#   launches from there is on that server too. BOSS_START_WAIT_S changes the 90 s wait.
#
# Exit codes: 0 started · 1 refused · 2 no tmux or claude (or the run's pinned Claude Code is missing) · 3 the session exists
#             4 waiting at the folder-trust prompt · 5 not confirmed in time
R=$(cd "$(dirname "$0")/.." && pwd)
eval "$("$R/harness/py" "$R/harness/conf.py" --sh-pinned)" || exit 1
S=$SESSION; B=boss-$S
p() { printf '[%s] %s\n' "$S" "$*"; }
notes=$R/BOSS.md; trust=""; rc=1; prompt=""; extra=()
while [ $# -gt 0 ]; do
  case "$1" in
    --notes) [ -n "${2:-}" ] || { p "refused: --notes needs a file"; exit 1; }; notes=$2; shift 2;;
    --trust) trust=1; shift;;
    --no-rc) rc=""; shift;;
    --prompt) [ -n "${2:-}" ] || { p "refused: --prompt needs a text"; exit 1; }; prompt=$2; shift 2;;
    --) shift; extra=("$@"); break;;
    *) p "refused: unknown option $1"; sed -n '6p' "$0" | sed 's/^# //'; exit 1;;
  esac
done
[ -f "$notes" ] || { p "refused: no notes file at $notes. Write the brief into it first (SKILL.md, step 3): the approved plan and its decisions, with a line team: $R"; exit 1; }
notes=$(cd "$(dirname "$notes")" && pwd)/$(basename "$notes")
for bin in tmux claude; do command -v "$bin" >/dev/null || { p "$bin not found on PATH"; exit 2; }; done
# the run's Claude Code (harness/claudepin.py): the binary recorded at setup, with its updater off; else `claude`
CLAUDE=$("$R/harness/py" "$R/harness/claudepin.py" --bin) || exit 2
pre=""; [ "$CLAUDE" = claude ] || pre="export DISABLE_AUTOUPDATER=1; "
T=(tmux); [ -n "${BOSS_TMUX_SOCKET:-}" ] && T=(tmux -L "$BOSS_TMUX_SOCKET")
if "${T[@]}" has-session -t "=$B" 2>/dev/null; then
  p "the tmux session $B already exists: a boss session is running for this team; not starting a second one"
  p "  attach: ${T[*]} attach -t $B"; exit 3
fi

# 1. arm the notes
out=$(bash "$R/harness/boss.sh" arm-boss "$notes" 2>&1) || { echo "$out"; exit 1; }
grep -v 'start the boss session with\|or carry on its last conversation\|or hand the run to a new boss session' <<<"$out"
settings=$(dirname "$notes")/boss.settings.json
log=$(dirname "$notes")/boss-hook.jsonl
before=$( [ -f "$log" ] && wc -l < "$log" || echo 0 )

# 2. start the session
[ -n "$prompt" ] || prompt="/tmux-agent-team You are the boss of the team in $R. A planning session made this run's plan with the user, and the user approved it. Your SessionStart hooks have just printed your brief (your notes, $notes, above their line \"## Log\", in one or more parts): why the run exists, the approved plan and its decisions; then the newest lines of your log and one status line for the team. Do not plan again. Go on from the first step not yet done (the status line and your log say where the run is): before the launch that is step 4, Test before launch; then launch, watch and finish as this skill says. Leave your brief as it is, and add new log lines at the end of $notes, under \"## Log\"."
args=("$CLAUDE" --name "$B")
[ -n "$rc" ] && args+=(--remote-control "$B")
args+=(--settings "$settings" "${extra[@]}" -- "$prompt")
# the boss's compaction window is boss.settings.json's (boss_compact_window): a variable left in this shell, or in the
# tmux server's, would beat it without a word, so none reaches the session
cmd="unset CLAUDE_CODE_AUTO_COMPACT_WINDOW CLAUDE_AUTOCOMPACT_PCT_OVERRIDE; $pre$(printf '%q ' "${args[@]}"); echo '[claude exited; shell kept open]'; exec bash"
TMUX= LANG=${LANG:-C.UTF-8} "${T[@]}" new-session -d -s "$B" -x 200 -y 50 -c "$R" "$cmd" || { p "tmux could not start $B"; exit 2; }
p "started the tmux session $B in $R: ${pre:+DISABLE_AUTOUPDATER=1 }$CLAUDE --name $B${rc:+ --remote-control $B} --settings $settings${extra[*]:+ ${extra[*]}}"

# 3. wait for the hook's record of the start; answer the folder-trust prompt only with --trust
started() { [ -f "$log" ] && tail -n +"$((before + 1))" "$log" | grep -q '"source": "startup"'; }
for _ in $(seq "${BOSS_START_WAIT_S:-90}"); do
  sleep 1
  started && break
  pane=$("${T[@]}" capture-pane -p -t "=$B:" 2>/dev/null) || break
  if grep -q "claude exited" <<<"$pane"; then break; fi
  if grep -q "trust this folder" <<<"$pane"; then
    if [ -z "$trust" ]; then
      p "$B is waiting at Claude Code's folder-trust prompt for $R."
      p "  Attach (${T[*]} attach -t $B) and choose whether to trust it; the boss starts once you do."
      p "  (harness/launch-boss.sh --trust answers yes for you.)"
      exit 4
    fi
    # the cursor may start on either answer: move it Down until the line with ❯ says Yes, then Enter
    k=0
    while ! grep -qE '❯ *([0-9]+\. *)?Yes' <<<"$pane" && [ $k -lt 3 ]; do
      "${T[@]}" send-keys -t "=$B:" Down; sleep 0.4; k=$((k + 1))
      pane=$("${T[@]}" capture-pane -p -t "=$B:" 2>/dev/null)
    done
    grep -qE '❯ *([0-9]+\. *)?Yes' <<<"$pane" && { "${T[@]}" send-keys -t "=$B:" Enter; p "answered yes to the folder-trust prompt (--trust)"; sleep 1; }
  fi
done
if ! started; then
  p "could not confirm that $B started: no startup line in $log. Last screen:"
  "${T[@]}" capture-pane -p -t "=$B:" 2>/dev/null | grep -v '^\s*$' | tail -8 | sed 's/^/    /'
  exit 5
fi
p "the boss session is up, and its SessionStart hooks printed $(basename "$notes") (a startup line in $log)"
if [ -n "$rc" ]; then
  for _ in $(seq 15); do
    "${T[@]}" capture-pane -p -t "=$B:" 2>/dev/null | grep -q "remote-control is active" && { p "  Remote Control: $B (active)"; rc=seen; break; }
    sleep 1
  done
  [ "$rc" = seen ] || p "  Remote Control: not confirmed on screen; run /remote-control in the session"
fi
p "  attach: ${T[*]} attach -t $B"
p "the boss session has the run now: talk to it there, not here"
