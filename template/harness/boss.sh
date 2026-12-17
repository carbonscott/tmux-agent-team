#!/bin/bash
# The boss's controls.
#   boss.sh status              run state, each agent's last recorded action (last seen: h1 3 min ago, ...),
#                               and the blocked action if the team is paused
#   boss.sh trust               answer "yes" to the workspace trust prompt in every agent window (waits for it),
#                               then wait to see each session running, and say so
#   boss.sh say <id|all> "..."  type a message into an agent's window
#   boss.sh slash <id> "/..."   type a slash command, as it is, into the window of an agent whose profile has
#                               the skills knob (open, remote, or a knob set with it; e.g. boss.sh slash h3 "/<command> ...")
#   boss.sh messages            every message the agents sent each other (team msg), oldest first
#   boss.sh archive ["<SQL>"]   the board's archive (rows archive passes moved off the board), read-only: with no
#                               argument the passes so far, the rows per archived table and the lead's rules; with
#                               one, that query on the archive file
#   boss.sh resume              clear a reviewed pause and give the lost time back (to the deadline and the stall clock)
#   boss.sh unstall             reopen a stalled run: the stall clock starts again from now
#   boss.sh remove <id>         remove a helper: the gateway and the monitor refuse it from now on
#   boss.sh restart <id>        replace one agent's session with a fresh one from its rejoining brief, in the same
#                               workspace and window, under the same name; the others keep running
#   boss.sh end                 end the run now
#   boss.sh extend [--overlay DIR] [--note "why"]
#                               change the work list of a run that has started, after editing config.json
#                               (task.statements, task.checks, ...): DIR holds the files to add to main.
#                               A running team is told and goes on; see harness/extend.py
#   boss.sh arm-boss <notes>    write boss.settings.json beside the boss's notes file (BOSS.md): SessionStart hooks
#                               that print the brief (the notes above "## Log", in parts, a hook each), the log's
#                               newest lines and one status line per team they list (team: <work dir>), at the start
#                               and after a compaction, resume or /clear; prints the claude command that uses them
#                               (harness/launch-boss.sh arms the notes and starts that session in tmux)
#   boss.sh settings            every setting of this run (locations, timings, table names, briefs)
#   boss.sh relays              each relay endpoint (config.json "relays"): up, down, refused or unchecked, as the gateway
#                               last found it, and its ops, calls and last caller
#   boss.sh sink-count          the record sink (config.json "record_sink"): <local lines> <sink lines> <file> per file
#   boss.sh sink-fetch DIR      copy the sink's copy of this run's records into DIR (the names records/ uses)
R=$(cd "$(dirname "$0")/.." && pwd); cfg() { "$R/harness/py" "$R/harness/cfg.py" "$1"; }
eval "$("$R/harness/py" "$R/harness/conf.py" --sh-pinned)"; S=$SESSION
p() { printf '[%s] %s\n' "$S" "$*"; }    # every line boss.sh prints by itself names its team
say() { tmux send-keys -t "=$S:=$1" -l "[boss] $2"; sleep 0.5; tmux send-keys -t "=$S:=$1" Enter; p "typed into $1: $2"; }
# trust <agent ...>: waits up to 30 s (timing.trust_wait_s): for each prompt to appear (so it can be run right after
# launch), and, once answered, for the session to be seen running (its name team-<id> on screen)
trust() {
  local todo=" $* " a i pane
  local sent=" "    # answered, not yet seen running
  for i in $(seq "${T_TRUST_WAIT_S%.*}"); do
    for a in $todo $sent; do
      pane=$(tmux capture-pane -p -t "=$S:=$a" 2>/dev/null)
      case "$sent" in *" $a "*)
        if echo "$pane" | grep -q "claude exited"; then
          p "$a: answered, but the session did not start (it exited): look at the window"; sent=${sent/ $a / }
        elif echo "$pane" | grep -q "team-$a" && ! echo "$pane" | grep -q "trust this folder"; then
          p "$a: answered yes, started"; sent=${sent/ $a / }
        fi; continue;; esac
      if echo "$pane" | grep -q "trust this folder"; then
        # the cursor may start on either answer: move it Down until the line with ❯ says Yes, looking
        # again after each move, and press Enter only then (never on "No, exit"); else try next round
        k=0
        while ! echo "$pane" | grep -qE '❯ *([0-9]+\. *)?Yes' && [ $k -lt 3 ]; do
          tmux send-keys -t "=$S:=$a" Down; sleep 0.4; k=$((k+1))
          pane=$(tmux capture-pane -p -t "=$S:=$a" 2>/dev/null)
        done
        if echo "$pane" | grep -q "trust this folder" && echo "$pane" | grep -qE '❯ *([0-9]+\. *)?Yes'; then
          tmux send-keys -t "=$S:=$a" Enter; todo=${todo/ $a / }; sent="$sent$a "
        fi
      elif echo "$pane" | grep -q "team-$a"; then
        p "$a: started without a prompt"; todo=${todo/ $a / }
      fi
    done
    [ -z "${todo// /}" ] && [ -z "${sent// /}" ] && break; sleep 1
  done
  for a in $sent; do p "$a: answered, but the session was not seen running: look at the window"; done
  [ -n "${todo// /}" ] && p "still starting, run again:$todo"; true   # every agent answered: exit 0
}
case "${1:-status}" in
  status) p "$R"
          "$R/harness/py" "$R/harness/board.py" --brief
          p "profiles: $("$R/harness/py" "$R/harness/profiles.py" --list)"
          p "$("$R/harness/py" "$R/harness/seen.py")"    # minutes since each agent's last recorded action
          rl=$("$R/harness/py" "$R/harness/relays.py" line 2>/dev/null); [ -n "$rl" ] && p "$rl"
          sl=$("$R/harness/py" "$R/harness/sink.py" line 2>/dev/null); [ -n "$sl" ] && p "$sl"
          w=$("$R/harness/py" -c 'import json, sys
if json.load(open(sys.argv[1])).get("sandbox", True) is False:
    print("== UNWALLED run: the shell sandbox is off (config.json \"sandbox\": false); the walls are only requested")' "$R/config.json")
          [ -n "$w" ] && p "$w"
          st=$("$R/harness/py" "$R/harness/runstate.py"); case "$st" in INTERRUPTED*|ended*) p "== $st";; esac
          [ -e "$STATE/HALT" ] && { p "blocked action:"; "$R/harness/py" -m json.tool "$STATE/HALT"; }; true;;
  trust)  todo=""; for a in $(cfg agents); do [ -e "$STATE/removed/$a" ] || todo="$todo $a"; done; trust $todo;;
  messages) "$R/harness/py" "$R/harness/board.py" --messages;;
  archive) shift; "$R/harness/py" "$R/harness/archive_board.py" show "$@";;
  slash)  # no "[boss]" prefix, so the session reads it as a command: only for a profile where
          # slash commands are on (the skills knob), and only one printable line that starts with /
          case " $(cfg agents) " in *" ${2:-?} "*) ;; *) p "refused: no agent ${2:-} (one agent, by name)"; exit 1;; esac
          pl=$("$R/harness/py" "$R/harness/profiles.py" "$2"); p=${pl%% *}
          [ "$(echo "$pl" | cut -d" " -f3)" = slash-on ] || { p "refused: $2 has the $p profile, without the skills knob; slash commands are on only where the skills knob is on (the open and remote presets, or a knob object with \"skills\": true in config.json agent_profiles)"; exit 1; }
          [ -e "$STATE/removed/$2" ] && { p "refused: $2 has been removed"; exit 1; }
          "$R/harness/py" -c 'import sys; s = sys.argv[1]; sys.exit(0 if s.startswith("/") and s.isprintable() else 1)' "${3:-}" ||
            { p "refused: give one line of printable text that starts with /, such as \"/<command> ...\""; exit 1; }
          # Claude Code filters its command menu as the text arrives; an Enter sent before the menu has caught
          # up picks whatever entry was first (a live run got /auto-mode-setup for /compact). So wait until
          # the pane shows the whole command, and a moment more, before Enter (at most about 4 s).
          tmux send-keys -t "=$S:=$2" -l "$3"
          for i in 1 2 3 4 5 6; do sleep 0.5; tmux capture-pane -p -t "=$S:=$2" 2>/dev/null | grep -qF -- "$3" && break; done
          sleep 1; tmux send-keys -t "=$S:=$2" Enter; p "typed into $2: $3";;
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
  restart) # one agent's session replaced by a fresh one from its rejoining brief (run-agent.sh <id> --restart), in its
          # own workspace and window, under the same name; the other windows are not touched
          a=${2:-}
          case " $(cfg agents) " in *" $a "*) [ -n "$a" ];; *) false;; esac ||
            { p "refused: no agent ${a:-given} (one agent, by name: $(cfg agents))"; exit 1; }
          [ -e "$STATE/removed/$a" ] && { p "refused: $a has been removed; a removed agent is not restarted"; exit 1; }
          tmux has-session -t "=$S" 2>/dev/null ||
            { p "refused: the run is not live (no tmux session $S); ./launch.sh --resume starts every agent again"; exit 1; }
          [ -e "$STATE/DONE" ] && { p "refused: the run is complete"; exit 1; }
          [ -e "$STATE/STALLED" ] && { p "refused: the run has stalled (boss.sh unstall reopens it)"; exit 1; }
          [ -e "$STATE/HALT" ] && { p "refused: the team is paused; review the pause and run boss.sh resume first"; exit 1; }
          "$R/harness/py" -c "import time,sys;sys.exit(0 if time.time()>float(open('$STATE/deadline').read()) else 1)" 2>/dev/null &&
            { p "refused: the run's time is up"; exit 1; }
          # a `team wait` the old session left in the gateway would hold the agent's door: the gateway ends
          # it at once (gateway.cancelled); then, below, the old session's requests and answers go
          date +%s.%N > "$STATE/cancel.$a"
          # the old session's whole process tree, then the pane's own process (respawn-pane -k)
          # (list-panes, not display-message: display-message falls back to another window when this one is gone)
          pid=$(tmux list-panes -t "=$S:=$a" -F '#{pane_pid}' 2>/dev/null | head -1)
          killed=$("$R/harness/py" - "${pid:-}" <<'PY'
import os, signal, sys, time
top = sys.argv[1]
if not top.isdigit():
    print(0); sys.exit()
kids = {}
for p in os.listdir("/proc"):
    try:
        if p.isdigit():
            kids.setdefault(int(open("/proc/%s/stat" % p).read().rsplit(")", 1)[1].split()[1]), []).append(int(p))
    except (OSError, IndexError, ValueError):
        pass
tree, todo = [], [int(top)]
while todo:
    for c in kids.get(todo.pop(), []):
        tree.append(c); todo.append(c)
for sig in (signal.SIGTERM, signal.SIGKILL):
    for c in tree:
        try:
            os.kill(c, sig)
        except OSError:
            pass
    end = time.time() + 5
    while sig == signal.SIGTERM and time.time() < end and any(os.path.exists("/proc/%d" % c) for c in tree):
        time.sleep(0.2)
print(len(tree))
PY
)
          sleep 1.5      # the gateway looks at the cancel at least once a second, and answers the wait
          # what the old session sent and never read: requests not yet served, answers never fetched (find
          # does not follow a link put in place of a spool folder, nor delete one inside it)
          stale=0
          if [ -L "$WSDIR/$a" ] || [ -L "$WSDIR/$a/.gw" ] || [ -L "$WSDIR/$a/.gw/req" ] || [ -L "$WSDIR/$a/.gw/resp" ]; then
            p "note: $a's spool (.gw, .gw/req or .gw/resp) is a link: it is left as it is, not cleared"
          else
            stale=$(for d in req resp; do find "$WSDIR/$a/.gw/$d" -maxdepth 1 -type f -name '*.json*' -print -delete 2>/dev/null; done | wc -l)
          fi
          tmux respawn-pane -k -t "=$S:=$a" -c "$WSDIR/$a" \
              "TEAM_REMOTE_CONTROL=${TEAM_REMOTE_CONTROL:-} bash $R/harness/run-agent.sh $a --restart" ||
            { p "refused: tmux could not restart the window $S:$a (is it there? tmux list-windows -t '=$S:')"; exit 1; }
          rm -f "$STATE/stops.$a"
          "$R/harness/py" -c "import json,sys,time
open(sys.argv[1]+'/restarts.jsonl','a').write(json.dumps(dict(ts=round(time.time(),3), agent=sys.argv[2], by='boss', killed=int(sys.argv[3] or 0), stale=int(sys.argv[4] or 0)))+'\n')" \
              "$RECORDS" "$a" "${killed:-0}" "${stale:-0}"
          p "restarted $a: a fresh session from its rejoining brief, in $WSDIR/$a (old session's processes stopped: ${killed:-0}); the other agents keep running"
          trust "$a"; true;;
  end)    "$R/harness/py" -c "import time;open('$STATE/deadline','w').write(str(time.time()))"; p "run ended";;
  extend) shift
          out=$("$R/harness/py" "$R/harness/extend.py" "$@"); rc=$?
          echo "$out" | while IFS= read -r l; do p "$l"; done
          [ $rc -eq 0 ] || exit $rc
          # a running team is told the fact, never how to do the work; agents that had stopped start again
          if tmux has-session -t "=$S" 2>/dev/null; then
            # the reminders stop when a run completes: start them again for the new work
            pgrep -f "$R/harness/remind.sh" >/dev/null ||
              { tmux send-keys -t "=$S:=reminders" -l "bash $R/harness/remind.sh"; tmux send-keys -t "=$S:=reminders" Enter; }
            for a in $(cfg agents); do
              [ -e "$STATE/removed/$a" ] && continue
              say "$a" "The boss changed the work list. Run team status and team checks, bring in main (git fetch origin main && git merge origin/main) and read STATEMENTS.md again. The run goes on."
            done
          else p "no team is running: ./launch.sh --relaunch starts a new one on this work list"; fi;;
  arm-boss) # a settings file for the boss's own session: SessionStart hooks (at the start, and after a compaction, resume or
          # /clear) that print the brief (the notes above "## Log", in parts), the log's newest lines and one status line per
          # team the notes list (team: <work dir>); see boss-hook.py
          [ -f "${2:-}" ] || { p "refused: give the boss's notes file, e.g. boss.sh arm-boss $R/BOSS.md (it must exist)"; exit 1; }
          out=$("$R/harness/py" - "$R" "$2" <<'PY'
import json, os, shlex, sys
R, notes = sys.argv[1], os.path.abspath(sys.argv[2])
sys.path.insert(0, R + "/harness")
bh = __import__("boss-hook")
text = open(notes).read()
added = not bh.LOG.search(text)
if added:       # the brief is what is above this line; the boss's log goes under it
    with open(notes, "a") as f:
        f.write(("\n" if text and not text.endswith("\n") else "") + "\n## Log\n")
    text = open(notes).read()
brief = bh.brief_log(text)[0]
m = len(bh.parts(notes, brief))
n = max(1, m) + 1           # one spare part hook: it prints nothing unless the brief grows
run = "%s %s" % (shlex.quote(R + "/harness/py"), shlex.quote(R + "/harness/boss-hook.py"))
q = shlex.quote(notes)
hooks = [{"type": "command", "command": "%s --live %s" % (run, q), "timeout": 120}]
hooks += [{"type": "command", "command": "%s --part %d/%d %s" % (run, i, n, q), "timeout": 60} for i in range(1, n + 1)]
path = os.path.join(os.path.dirname(notes), "boss.settings.json")
conf = __import__("conf")
bad = [b for b in conf.window_problems(conf.cfg()) if "boss_compact_window" in b]
if bad:
    sys.exit("refused: " + bad[0])
st = {"hooks": {"SessionStart": [{"matcher": k, "hooks": hooks} for k in ("compact", "startup", "resume", "clear")]},
      # the boss's own compaction window (config.json boss_compact_window)
      "autoCompactWindow": conf.boss_window()}
pin = __import__("claudepin").record()     # a run pinned to one Claude Code version: the boss's updater stays off
if pin:
    st["env"] = {"DISABLE_AUTOUPDATER": "1"}
json.dump(st, open(path, "w"), indent=1)
print(path)
print(" ".join(bh.teams(notes, text)))
print(m, n, bh.fit.units(brief), brief.count("\n"), "added" if added else "-")
print(shlex.quote(pin["path"]) if pin else "")
print(st["autoCompactWindow"])
PY
) || exit 1
          f=$(sed -n 1p <<<"$out"); teams=$(sed -n 2p <<<"$out"); read -r m n u l a <<<"$(sed -n 3p <<<"$out")"
          cc=$(sed -n 4p <<<"$out"); cc=${cc:+DISABLE_AUTOUPDATER=1 $cc}   # the run's Claude Code, when it is pinned
          win=$(sed -n 5p <<<"$out")
          nf=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
          p "wrote $f: SessionStart hooks (at the start of a session, and after a compaction, resume or /clear) that print your brief (lines 1 to $l of $nf, $u characters) in $m part(s), one hook each and one spare, then your log's newest lines and one status line per team"
          p "the boss's compaction window: $win tokens (autoCompactWindow; config.json boss_compact_window)"
          [ "$a" = added ] && p "added a line \"## Log\" at the end of $nf: your brief is what is above it, written once; add your log lines under it"
          [ "$m" -gt 4 ] && p "WARNING: the brief takes $m hooks, and every compaction puts all of it back ($u characters). Move long material into files and give their paths or URLs in the brief instead"
          if grep -qE '^\s*([-*]\s+)?team:' "$2"; then p "teams listed in it: ${teams:-none}"
          else p "it lists no team (lines 'team: <work dir>'), so the hook shows this one: ${teams:-none}. Add one line per team you run: team: $R"; fi
          p "start the boss session with:            ${cc:-claude} --settings $f"
          p "or carry on its last conversation with: ${cc:-claude} --continue --settings $f"
          p "or hand the run to a new boss session in tmux: harness/launch-boss.sh (SKILL.md, step 3)";;
  settings) "$R/harness/py" "$R/harness/conf.py" --show;;
  relays) "$R/harness/py" "$R/harness/relays.py" table;;
  sink-count) "$R/harness/py" "$R/harness/sink.py" count;;
  sink-fetch) [ -n "${2:-}" ] || { p "usage: boss.sh sink-fetch DIR"; exit 2; }
          "$R/harness/py" "$R/harness/sink.py" fetch "$2";;
  *)      sed -n "2,/^R=/{/^#/p}" "$0";;
esac
