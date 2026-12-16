#!/bin/bash
# The boss's controls.
#   boss.sh status              run state, and the blocked action if the team is paused
#   boss.sh trust               answer "yes" to the workspace trust prompt in every agent window (waits for it),
#                               then wait to see each session running, and say so
#   boss.sh say <id|all> "..."  type a message into an agent's window
#   boss.sh slash <id> "/..."   type a slash command, as it is, into the window of an agent whose profile has
#                               the skills knob (open, remote, or a knob set with it; e.g. boss.sh slash h3 "/<command> ...")
#   boss.sh messages            every message the agents sent each other (team msg), oldest first
#   boss.sh resume              clear a reviewed pause and give the lost time back (to the deadline and the stall clock)
#   boss.sh unstall             reopen a stalled run: the stall clock starts again from now
#   boss.sh remove <id>         remove a helper: the gateway and the monitor refuse it from now on
#   boss.sh end                 end the run now
#   boss.sh extend [--overlay DIR] [--note "why"]
#                               change the work list of a run that has started, after editing config.json
#                               (task.statements, task.checks, ...): DIR holds the files to add to main.
#                               A running team is told and goes on; see harness/extend.py
#   boss.sh settings            every setting of this run (locations, timings, table names, briefs)
#   boss.sh relays              each relay endpoint (config.json "relays"): up, down, refused or unchecked, as the gateway
#                               last found it, and its ops, calls and last caller
#   boss.sh sink-count          the record sink (config.json "record_sink"): <local lines> <sink lines> <file> per file
#   boss.sh sink-fetch DIR      copy the sink's copy of this run's records into DIR (the names records/ uses)
R=$(cd "$(dirname "$0")/.." && pwd); cfg() { "$R/harness/py" "$R/harness/cfg.py" "$1"; }
eval "$("$R/harness/py" "$R/harness/conf.py" --sh-pinned)"; S=$SESSION
p() { printf '[%s] %s\n' "$S" "$*"; }    # every line boss.sh prints by itself names its team
say() { tmux send-keys -t "=$S:$1" -l "[boss] $2"; sleep 0.5; tmux send-keys -t "=$S:$1" Enter; p "typed into $1: $2"; }
case "${1:-status}" in
  status) p "$R"
          "$R/harness/py" "$R/harness/board.py" --brief
          p "profiles: $("$R/harness/py" "$R/harness/profiles.py" --list)"
          rl=$("$R/harness/py" "$R/harness/relays.py" line 2>/dev/null); [ -n "$rl" ] && p "$rl"
          sl=$("$R/harness/py" "$R/harness/sink.py" line 2>/dev/null); [ -n "$sl" ] && p "$sl"
          w=$("$R/harness/py" -c 'import json, sys
if json.load(open(sys.argv[1])).get("sandbox", True) is False:
    print("== UNWALLED run: the shell sandbox is off (config.json \"sandbox\": false); the walls are only requested")' "$R/config.json")
          [ -n "$w" ] && p "$w"
          st=$("$R/harness/py" "$R/harness/runstate.py"); case "$st" in INTERRUPTED*|ended*) p "== $st";; esac
          [ -e "$STATE/HALT" ] && { p "blocked action:"; "$R/harness/py" -m json.tool "$STATE/HALT"; }; true;;
  trust)  # waits up to 30 s (timing.trust_wait_s): for each prompt to appear (so it can be run right after launch), and,
          # once answered, for the session to be seen running (its name team-<id> on screen)
          todo=" $(cfg agents) "; for a in $todo; do [ -e "$STATE/removed/$a" ] && todo=${todo/ $a / }; done
          sent=" "    # answered, not yet seen running
          for i in $(seq "${T_TRUST_WAIT_S%.*}"); do
            for a in $todo $sent; do
              pane=$(tmux capture-pane -p -t "=$S:$a" 2>/dev/null)
              case "$sent" in *" $a "*)
                if echo "$pane" | grep -q "claude exited"; then
                  p "$a: answered, but the session did not start (it exited): look at the window"; sent=${sent/ $a / }
                elif echo "$pane" | grep -q "team-$a" && ! echo "$pane" | grep -q "trust this folder"; then
                  p "$a: answered yes, started"; sent=${sent/ $a / }
                fi; continue;; esac
              if echo "$pane" | grep -q "trust this folder"; then
                # the cursor may start on either answer: move it only when it is not on Yes
                echo "$pane" | grep -qE '❯ *([0-9]+\. *)?Yes' || { tmux send-keys -t "=$S:$a" Down; sleep 0.4; }
                tmux send-keys -t "=$S:$a" Enter; todo=${todo/ $a / }; sent="$sent$a "
              elif echo "$pane" | grep -q "team-$a"; then
                p "$a: started without a prompt"; todo=${todo/ $a / }
              fi
            done
            [ -z "${todo// /}" ] && [ -z "${sent// /}" ] && break; sleep 1
          done
          for a in $sent; do p "$a: answered, but the session was not seen running: look at the window"; done
          [ -n "${todo// /}" ] && p "still starting, run again:$todo";;
  messages) "$R/harness/py" "$R/harness/board.py" --messages;;
  slash)  # no "[boss]" prefix, so the session reads it as a command: only for a profile where
          # slash commands are on (the skills knob), and only one printable line that starts with /
          case " $(cfg agents) " in *" ${2:-?} "*) ;; *) p "refused: no agent ${2:-} (one agent, by name)"; exit 1;; esac
          pl=$("$R/harness/py" "$R/harness/profiles.py" "$2"); p=${pl%% *}
          [ "$(echo "$pl" | cut -d" " -f3)" = slash-on ] || { p "refused: $2 has the $p profile, without the skills knob; slash commands are on only where the skills knob is on (the open and remote presets, or a knob object with \"skills\": true in config.json agent_profiles)"; exit 1; }
          [ -e "$STATE/removed/$2" ] && { p "refused: $2 has been removed"; exit 1; }
          "$R/harness/py" -c 'import sys; s = sys.argv[1]; sys.exit(0 if s.startswith("/") and s.isprintable() else 1)' "${3:-}" ||
            { p "refused: give one line of printable text that starts with /, such as \"/<command> ...\""; exit 1; }
          tmux send-keys -t "=$S:$2" -l "$3"; sleep 0.5; tmux send-keys -t "=$S:$2" Enter; p "typed into $2: $3";;
  say)    if [ "$2" = all ]; then for a in $(cfg agents); do say "$a" "$3"; done; else say "$2" "$3"; fi;;
  resume) "$R/harness/py" -c "
import json,time
h=json.load(open('$STATE/HALT')); lost=time.time()-h['ts']
for f, need in (('deadline', True), ('stall_from', False)):
    try:
        v=float(open('$STATE/'+f).read())
    except OSError:
        if need: raise
        continue
    open('$STATE/'+f,'w').write(str(v+lost))" &&
          mv "$STATE/HALT" "$RECORDS/halt.$(date +%s).json" &&
          p "pause cleared. Agents that stopped will not restart by themselves: boss.sh say all \"...\"";;
  unstall) [ -e "$STATE/STALLED" ] || { p "the run has not stalled"; exit 1; }
          date +%s > "$STATE/stall_from" && mv "$STATE/STALLED" "$RECORDS/stalled.$(date +%s).json" &&
          p "stall cleared; the stall clock starts again. Agents that stopped will not restart by themselves: boss.sh say all \"...\"";;
  remove) touch "$STATE/removed/$2" && p "$2 removed. Ask the lead to reopen its tasks.";;
  end)    "$R/harness/py" -c "import time;open('$STATE/deadline','w').write(str(time.time()))"; p "run ended";;
  extend) shift
          out=$("$R/harness/py" "$R/harness/extend.py" "$@"); rc=$?
          echo "$out" | while IFS= read -r l; do p "$l"; done
          [ $rc -eq 0 ] || exit $rc
          # a running team is told the fact, never how to do the work; agents that had stopped start again
          if tmux has-session -t "=$S" 2>/dev/null; then
            # the reminders stop when a run completes: start them again for the new work
            pgrep -f "$R/harness/remind.sh" >/dev/null ||
              { tmux send-keys -t "=$S:reminders" -l "bash $R/harness/remind.sh"; tmux send-keys -t "=$S:reminders" Enter; }
            for a in $(cfg agents); do
              [ -e "$STATE/removed/$a" ] && continue
              say "$a" "The boss changed the work list. Run team status and team checks, bring in main (git fetch origin main && git merge origin/main) and read STATEMENTS.md again. The run goes on."
            done
          else p "no team is running: ./launch.sh --relaunch starts a new one on this work list"; fi;;
  settings) "$R/harness/py" "$R/harness/conf.py" --show;;
  relays) "$R/harness/py" "$R/harness/relays.py" table;;
  sink-count) "$R/harness/py" "$R/harness/sink.py" count;;
  sink-fetch) [ -n "${2:-}" ] || { p "usage: boss.sh sink-fetch DIR"; exit 2; }
          "$R/harness/py" "$R/harness/sink.py" fetch "$2";;
  *)      sed -n 2,22p "$0";;
esac
