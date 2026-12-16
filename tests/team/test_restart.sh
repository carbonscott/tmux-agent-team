#!/bin/bash
# restart: boss.sh restart <id> replaces one agent's session with a fresh one from its rejoining
# brief, in its own workspace and tmux window, under the same name, while the others keep
# running; it refuses an unknown or removed agent and a run that is not live, records
# {ts, agent, by} in records/restarts.jsonl, and answers the trust prompt for that agent.
. "$(dirname "$0")/../lib.sh"
mk_workdir lead h1 h2; setup_wd; launch >/dev/null 2>&1
S=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['session'])" "$W/config.json")
B="$W/harness/boss.sh"; T="^\[$S\] "
rs() { ( cd / && bash "$B" restart "$@" 2>&1 ); }
refused() {   # refused <label> <regex> <args...>: tagged refusal, exit 1, nothing restarted, nothing recorded
  local label=$1 pat=$2 out rc; shift 2; : > "$STUB_DIR/calls.log"; out=$(rs "$@"); rc=$?
  if grep -qE "${T}refused: $pat" <<<"$out" && [ $rc -eq 1 ] && ! grep -q respawn "$STUB_DIR/calls.log" && [ ! -s "$W/records/restarts.jsonl" ]
  then ok "$label"; else no "$label" "rc=$rc $out $(cat "$STUB_DIR/calls.log")"; fi; }

refused "an unknown agent is refused"            'no agent nobody'        nobody
refused "no agent named is refused"              'no agent given'
touch "$W/state/removed/h2"
refused "a removed agent is refused"             'h2 has been removed'    h2
rm -f "$W/state/removed/h2"
python3 -c "import json,time; json.dump(dict(ts=time.time(), agent='h2', tool='Bash', reason='probe'), open('$W/state/HALT','w'))"
refused "a paused team is refused"               'the team is paused'     h1
rm -f "$W/state/HALT"; date +%s > "$W/state/DONE"
refused "a complete run is refused"              'the run is complete'    h1
rm -f "$W/state/DONE"; echo '{}' > "$W/state/STALLED"
refused "a stalled run is refused"               'the run has stalled'    h1
rm -f "$W/state/STALLED"; cp "$W/state/deadline" "$TOP/deadline"; date +%s > "$W/state/deadline"; sleep 1
refused "a run out of time is refused"           "the run's time is up"   h1
cp "$TOP/deadline" "$W/state/deadline"; rm -f "$STUB_DIR/session"
refused "a run with no session is refused"       'the run is not live'    h1
touch "$STUB_DIR/session"

# h1 "had worked": two tool calls under its old session, through the real monitor
mon() { echo "{\"session_id\": \"$2\", \"tool_name\": \"Bash\", \"tool_input\": {\"command\": \"git status\"}, \"cwd\": \"$W/ws/$1\"}" | python3 "$W/harness/hook.py" "$1" >/dev/null; }
mon h1 old-session; mon h2 h2-session
python3 -c "
import json; L = open('$W/records/actions.jsonl').read().splitlines()
open('$W/records/actions.jsonl', 'w').write(''.join(json.dumps(dict(json.loads(l), ts=json.loads(l)['ts'] - 900)) + '\n' for l in L))"
check "before: h1 was last seen 15 min ago" 'h1 15 min ago' bash "$B" status

# the old session's process tree: a pane process with children and a grandchild; and another window's
bash -c 'sleep 301 & bash -c "sleep 302 & wait" & wait' & PANE=$!
bash -c 'sleep 303 & wait' & OTHER=$!
sleep 0.5; echo "$PANE" > "$STUB_DIR/pane_pid"
mkdir -p "$STUB_DIR/panes/h1"
printf 'Do you trust this folder?\n  1. No\n❯ 2. Yes\n' > "$STUB_DIR/panes/h1/1"; echo "x team-h1 y" > "$STUB_DIR/panes/h1/2"
: > "$STUB_DIR/calls.log"
out=$(rs h1); rc=$?
check "it reports the restart, tagged" "${T}restarted h1: a fresh session from its rejoining brief, in $W/ws/h1 \(old session's processes stopped: 3\); the other agents keep running\$" echo "$out"
[ $rc -eq 0 ] && ok "and exits 0" || no "and exits 0" "rc=$rc $out"
check "the window h1 is respawned in its workspace with the rejoining brief" "respawn-pane -k -t =$S:=h1 -c $W/ws/h1 TEAM_REMOTE_CONTROL= bash $W/harness/run-agent.sh h1 --restart\$" cat "$STUB_DIR/calls.log"
refute "no other window is touched" "(respawn-pane|kill-window|kill-pane|kill-session|new-window|send-keys).* -t =$S:=?(lead|h2|gateway|board|reminders)" cat "$STUB_DIR/calls.log"
check "the trust prompt is answered in h1's window only" "send-keys -t =$S:=h1 Enter" cat "$STUB_DIR/calls.log"
check "and the session is seen running" "${T}h1: answered yes, started\$" echo "$out"
refute "every line it prints is tagged" '^[^[]' echo "$out"
sleep 0.5
check "the old session's children and grandchildren are stopped" '^none$' sh -c "pgrep -f 'sleep 30[12]' || echo none"
check "another window's processes are not" '^[0-9]+$' pgrep -f 'sleep 303'
kill "$PANE" "$OTHER" 2>/dev/null; pkill -f 'sleep 303'; wait 2>/dev/null
check "records/restarts.jsonl has the restart" '^\{"ts": [0-9.]+, "agent": "h1", "by": "boss", "killed": 3, "stale": [0-9]+\}$' tail -1 "$W/records/restarts.jsonl"
check "offline_monitor.py counts it" 'sessions restarted by the boss \(boss.sh restart\): 1' sh -c "cd '$W' && python3 harness/offline_monitor.py"

# the fresh session: run-agent.sh as the window runs it, with the stub claude
( cd "$W" && bash harness/run-agent.sh h1 --restart ) </dev/null >/dev/null 2>&1
check "claude gets the rejoining brief" 'You are `h1`, a helper on a team of 3 agents. You are rejoining a run' cat "$STUB_DIR/claude.argv.json"
check "which says why: the boss restarted this session alone" 'The boss restarted your session alone' cat "$STUB_DIR/claude.argv.json"
check "it runs with h1's own settings" "$W/harness/settings/h1.json" cat "$STUB_DIR/claude.argv.json"
check "under the same name" '"--name", "team-h1"' cat "$STUB_DIR/claude.argv.json"
mon h1 new-session
check "the records show h1's actions before and after, under the same name" '^old-session new-session$' python3 -c "
import json; print(' '.join(d['session'] for d in map(json.loads, open('$W/records/actions.jsonl')) if d['agent'] == 'h1'))"
check "status just after: h1 last seen under a minute ago" "${T}last seen: lead never, h1 0 min ago, h2 15 min ago \(silent\)\$" bash "$B" status

# a restart with no prompt; the stop guard's count starts again
rm -rf "$STUB_DIR/panes"; echo "x team-h2 y" > "$STUB_DIR/pane"; rm -f "$STUB_DIR/pane_pid"; echo '[1, 2]' > "$W/state/stops.h2"
out=$(rs h2)
check "a session that starts without a prompt is reported" "${T}h2: started without a prompt\$" echo "$out"
check "with no pane process to find, nothing else is stopped" "processes stopped: 0" echo "$out"
[ ! -e "$W/state/stops.h2" ] && ok "the restarted agent's stop guard starts again" || no "the restarted agent's stop guard starts again"
check "the lead can be restarted too" "${T}restarted lead: " rs lead
check "boss.sh usage lists restart" 'boss.sh restart <id>' bash "$B" help
check "SKILL.md's command table lists restart" '^\| `harness/boss.sh restart <id>` \|' cat "$REPO/SKILL.md"

# fixes-1 #8: a window is named exactly (=<session>:=<name>), so h1 can never hit h10 (tmux would
# take "=<session>:h1" as a prefix of h10 when h1 is gone; display-message even falls back to another
# window, so the pane's process is found with list-panes)
mk_workdir lead h1 h10; setup_wd; launch >/dev/null 2>&1; touch "$STUB_DIR/session"
S=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['session'])" "$W/config.json"); B="$W/harness/boss.sh"
# fixes-2 F: launch.sh names the session exactly too (=<session>:), so a session whose name starts
# another's is never the one targeted
check "launch.sh creates every window in =<session>:" "new-window -d -t =$S: -n h10 " cat "$STUB_DIR/calls.log"
refute "launch.sh targets no session by a bare name" "(set-option|new-window|list-windows|send-keys|kill-session|has-session) (-d )?-t ($S|=$S)[ ]" cat "$STUB_DIR/calls.log"
refute "no script targets a session by a bare name" "tmux [a-z-]+ (-[a-z] )*-t \"\\\$(S|SESSION)\"" sh -c "cat '$W'/harness/*.sh '$W'/*.sh"
: > "$STUB_DIR/calls.log"; echo "x team-h1 y" > "$STUB_DIR/pane"
rs h1 >/dev/null; bash "$B" say h1 "hello" >/dev/null; bash "$B" slash h1 "/goal x" >/dev/null 2>&1; bash "$B" trust >/dev/null 2>&1
check "restart h1 targets the window h1 exactly" "respawn-pane -k -t =$S:=h1 " cat "$STUB_DIR/calls.log"
check "and finds its process with list-panes on =h1" "list-panes -t =$S:=h1 " cat "$STUB_DIR/calls.log"
refute "nothing targets a window by a name tmux could take as a prefix" "-t =$S:[^=]" cat "$STUB_DIR/calls.log"
refute "display-message is not used to find a pane" 'display-message' cat "$STUB_DIR/calls.log"
check "say, slash and trust name it exactly too" "send-keys -t =$S:=h1 -l \[boss\] hello" cat "$STUB_DIR/calls.log"
check "remind.sh types into =<session>:=lead" '"=\$S:=lead"' cat "$W/harness/remind.sh"
refute "no script targets an agent window by prefix" '"=\$S:\$|"=\$S:[a-z]' sh -c "cat '$W'/harness/*.sh '$W'/*.sh"

# fixes-1 #7: reopening the claims of helpers that posted nothing within the grace time is for a resumed
# run only; after a restart or a compaction the helpers never left
rb() { ( cd "$W" && python3 harness/render.py lead "$@" ); }
check "--resume: the lead reopens the claims of helpers that do not come back" 'posted nothing within [0-9]+ minutes' rb --resume
check "--resume: then keeps the team moving as step 4" '^4\. \*\*Keep the team moving' rb --resume
for v in --restart --compact; do
  refute "$v: no sentence about helpers that posted nothing in the grace time" 'posted nothing within' rb $v
  # fixes-2 E: the removed helpers' claims are reopened after every kind of rejoin
  check "$v: the removed helpers' claims are still reopened" 'Removed by the boss earlier, not coming back: .*Reopen every claim a removed helper holds' rb $v
  check "$v: keeping the team moving is still step 4" '^4\. \*\*Keep the team moving' rb $v
done
for v in --resume --restart --compact ""; do
  refute "render.py lead ${v:-(first brief)}: no marker is printed" 'ONLY_RESUME|NOT_RESUME' rb $v
done

# fixes-2 J: a `team wait` the old session left in the gateway no longer holds the door after a restart:
# the gateway ends it at once, the old session's requests and answers are removed, and the new
# session's first `team status` is answered within a few seconds
mk_workdir lead h1 h2; setup_wd; launch >/dev/null 2>&1; touch "$STUB_DIR/session"; start_gateway
B="$W/harness/boss.sh"; rm -rf "$STUB_DIR/panes"; echo "x team-h1 y" > "$STUB_DIR/pane"
( cd "$W/ws/h1" && PATH="$W/bin:$PATH" exec team wait 100 ) >/dev/null 2>&1 & OLD=$!
sleep 2; echo "$OLD" > "$STUB_DIR/pane_pid"      # the old session's process tree: the waiting client
echo '{"id": "deadbeef", "op": "whoami"}' > "$W/ws/h1/.gw/resp/0ld.json"     # an answer nobody fetched
t0=$(date +%s); out=$(rs h1); t=$(( $(date +%s) - t0 ))
check "the restart is reported" "restarted h1" echo "$out"
[ "$t" -lt 15 ] && ok "and takes a few seconds (${t} s)" || no "and takes a few seconds" "${t} s"
t0=$(date +%s%N); st=$(cd "$W/ws/h1" && PATH="$W/bin:$PATH" timeout 20 team status 2>&1); rc=$?; ms=$(( ($(date +%s%N) - t0) / 1000000 ))
check "the new session's first team status is answered" '^you: h1' echo "$st"
[ "$ms" -lt 5000 ] && ok "  within a few seconds (${ms} ms)" || no "  within a few seconds" "${ms} ms rc=$rc"
refute "no stale answer is left in h1's spool" . sh -c "ls '$W/ws/h1/.gw/resp' '$W/ws/h1/.gw/req' | grep json"
check "the gateway log shows the old wait of 100 s ended within seconds" '"detail": "wait 100", "code": 0, "ms": [0-9]{1,4},' grep '"agent": "h1"' "$W/records/gateway.jsonl"
check "the restart record counts what was removed" '"stale": [1-9]' tail -1 "$W/records/restarts.jsonl"
( cd "$W/ws/h1" && PATH="$W/bin:$PATH" exec team wait 3 ) >/dev/null 2>&1 & NEW=$!; t0=$(date +%s)
wait $NEW; t=$(( $(date +%s) - t0 ))
[ "$t" -ge 2 ] && ok "a wait the new session starts is not cancelled by the old flag (${t} s)" || no "a wait the new session starts is not cancelled" "${t} s"
# fixes-3 4: a spool reached through a link is never cleared
stop_gateway
mkdir -p "$TOP/elsewhere"; echo keep > "$TOP/elsewhere/x.json"
mv "$W/ws/h1/.gw/resp" "$TOP/resp.real"; ln -s "$TOP/elsewhere" "$W/ws/h1/.gw/resp"
out=$(rs h1)
check "restart says the linked spool is left as it is" "h1's spool .* is a link: it is left as it is, not cleared" echo "$out"
check "and deletes nothing through the link" '^keep$' cat "$TOP/elsewhere/x.json"
rm "$W/ws/h1/.gw/resp"; mv "$TOP/resp.real" "$W/ws/h1/.gw/resp"
mv "$W/ws/h1/.gw" "$TOP/gw.real"; ln -s "$TOP/elsewhere" "$W/ws/h1/.gw"; mkdir -p "$TOP/elsewhere/req"; echo keep > "$TOP/elsewhere/req/y.json"
rs h1 >/dev/null
check "a linked .gw is not cleared either" '^keep$' cat "$TOP/elsewhere/req/y.json"
rm "$W/ws/h1/.gw"; mv "$TOP/gw.real" "$W/ws/h1/.gw"
finish
