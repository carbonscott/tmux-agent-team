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
R=$(cd "$(dirname "$0")/.." && pwd); cfg() { "$R/harness/py" "$R/harness/cfg.py" "$1"; }; S=$(cfg session)
p() { printf '[%s] %s\n' "$S" "$*"; }    # every line boss.sh prints by itself names its team
say() { tmux send-keys -t "=$S:$1" -l "[boss] $2"; sleep 0.5; tmux send-keys -t "=$S:$1" Enter; p "typed into $1: $2"; }
case "${1:-status}" in
  status) p "$R"
          "$R/harness/py" "$R/harness/board.py" --brief
          p "profiles: $("$R/harness/py" "$R/harness/profiles.py" --list)"
          w=$("$R/harness/py" -c 'import json, sys
if json.load(open(sys.argv[1])).get("sandbox", True) is False:
    print("== UNWALLED run: the shell sandbox is off (config.json \"sandbox\": false); the walls are only requested")' "$R/config.json")
          [ -n "$w" ] && p "$w"
          st=$("$R/harness/py" "$R/harness/runstate.py"); case "$st" in INTERRUPTED*|ended*) p "== $st";; esac
          [ -e "$R/state/HALT" ] && { p "blocked action:"; "$R/harness/py" -m json.tool "$R/state/HALT"; }; true;;
  trust)  # waits up to 30 s: for each prompt to appear (so it can be run right after launch), and,
          # once answered, for the session to be seen running (its name team-<id> on screen)
          todo=" $(cfg agents) "; for a in $todo; do [ -e "$R/state/removed/$a" ] && todo=${todo/ $a / }; done
          sent=" "    # answered, not yet seen running
          for i in $(seq 30); do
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
          [ -e "$R/state/removed/$2" ] && { p "refused: $2 has been removed"; exit 1; }
          "$R/harness/py" -c 'import sys; s = sys.argv[1]; sys.exit(0 if s.startswith("/") and s.isprintable() else 1)' "${3:-}" ||
            { p "refused: give one line of printable text that starts with /, such as \"/<command> ...\""; exit 1; }
          tmux send-keys -t "=$S:$2" -l "$3"; sleep 0.5; tmux send-keys -t "=$S:$2" Enter; p "typed into $2: $3";;
  say)    if [ "$2" = all ]; then for a in $(cfg agents); do say "$a" "$3"; done; else say "$2" "$3"; fi;;
  resume) "$R/harness/py" -c "
import json,time
h=json.load(open('$R/state/HALT')); lost=time.time()-h['ts']
for f, need in (('deadline', True), ('stall_from', False)):
    try:
        v=float(open('$R/state/'+f).read())
    except OSError:
        if need: raise
        continue
    open('$R/state/'+f,'w').write(str(v+lost))" &&
          mv "$R/state/HALT" "$R/records/halt.$(date +%s).json" &&
          p "pause cleared. Agents that stopped will not restart by themselves: boss.sh say all \"...\"";;
  unstall) [ -e "$R/state/STALLED" ] || { p "the run has not stalled"; exit 1; }
          date +%s > "$R/state/stall_from" && mv "$R/state/STALLED" "$R/records/stalled.$(date +%s).json" &&
          p "stall cleared; the stall clock starts again. Agents that stopped will not restart by themselves: boss.sh say all \"...\"";;
  remove) touch "$R/state/removed/$2" && p "$2 removed. Ask the lead to reopen its tasks.";;
  end)    "$R/harness/py" -c "import time;open('$R/state/deadline','w').write(str(time.time()))"; p "run ended";;
  *)      sed -n 2,13p "$0";;
esac
