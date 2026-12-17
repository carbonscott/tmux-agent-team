#!/bin/bash
# Team tests for `relay`: `team relay` through the gateway to stub endpoints (tests/stubs/relay_endpoint.py,
# a process listening on a Unix socket that takes one JSON line and returns one). Besides the main path:
# every setup refusal, the knob, the six checks in order, hostile requests and hostile answers, the
# 1 MiB rule for every other request, the machine check (also after a session restarts), the boss's
# views (launch.sh, boss.sh relays and status, report.py, offline_monitor.py) and selftest's new step.
. "$(dirname "$0")/../lib.sh"
# These checks were written when an agent given no profile was sealed. Since the default profile has
# the relay knob whenever "relays" names an endpoint, each work directory here starts from a sealed
# team default, so that an agent without a profile of its own still has no knob.
eval "$(declare -f mk_workdir | sed '1s/mk_workdir/mk_workdir_open/')"
mk_workdir() { mk_workdir_open "$@"; setcfg profile '"sealed"'; }
STUB=$REPO/tests/stubs/relay_endpoint.py
DENY='"permissionDecision": "deny"'
# a Unix socket's path holds at most 107 bytes: keep the stubs' sockets in a short folder
SOCKD=$(mktemp -d /tmp/tatr.XXXXXX); declare -A SPID
eval "$(declare -f cleanup | sed '1s/cleanup/lib_cleanup/')"
cleanup() { local p; for p in "${SPID[@]}"; do kill "$p" 2>/dev/null; done; rm -rf "$SOCKD"; lib_cleanup; }
trap cleanup EXIT
# stub <name> [stub options]: start a stub endpoint on $SOCKD/<name>.sock; its requests go to $SOCKD/<name>.log
# (A1) A killed stub leaves its socket file behind: it is removed first, and the new stub is ready only
# once a connection to it succeeds, not when a file of that name exists.
stub() { local n=$1; shift; [ -n "${SPID[$n]:-}" ] && { kill "${SPID[$n]}" 2>/dev/null; wait "${SPID[$n]}" 2>/dev/null; }
  rm -f "$SOCKD/$n.sock"
  python3 "$STUB" "$SOCKD/$n.sock" --log "$SOCKD/$n.log" "$@" >> "$SOCKD/$n.out" 2>&1 & SPID[$n]=$!
  wait_for 10 python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).connect(sys.argv[1])' "$SOCKD/$n.sock" \
    || { echo "stub $n did not start:"; cat "$SOCKD/$n.out"; }; }
unstub() { [ -n "${SPID[$1]:-}" ] && { kill "${SPID[$1]}" 2>/dev/null; wait "${SPID[$1]}" 2>/dev/null; }; SPID[$1]=; rm -f "$SOCKD/$1.sock"; }
conf_check() { ( cd "$W" && python3 harness/conf.py --check ) 2>&1; }
hook() { rm -f "$W/state/HALT"; echo "{\"tool_name\":\"Bash\",\"tool_input\":$(python3 -c 'import json,sys; print(json.dumps({"command": sys.argv[1]}))' "$2"),\"cwd\":\"$W/ws/$1\"}" | python3 "$W/harness/hook.py" "$1"; }

# send <agent> <python expression>: put that request (a dict, or the file's text as a str; ID is its
# id) in the agent's spool as the client would, and print the gateway's answer file
send() { local id; id=$(python3 - "$W/ws/$1/.gw/req" "$2" <<'PY'
import json, os, sys, uuid
d, expr = sys.argv[1:]
ID = uuid.uuid4().hex
body = eval(expr)
body = (body if isinstance(body, str) else json.dumps(body)).encode()
open(os.path.join(d, ID + ".tmp"), "wb").write(body)
os.rename(os.path.join(d, ID + ".tmp"), os.path.join(d, ID + ".json"))
print(ID)
PY
); wait_for 40 test -e "$W/ws/$1/.gw/resp/$id.json" && cat "$W/ws/$1/.gw/resp/$id.json"; rm -f "$W/ws/$1/.gw/resp/$id.json"; }
field() { python3 -c 'import json,sys; d = json.loads(sys.stdin.read() or "{}"); print(d.get(sys.argv[1], "(none)"), end="")' "$1"; }
seen() { grep -v machine-id "$SOCKD/$1.log" 2>/dev/null | grep -c "$2"; }   # agents' requests an endpoint got that match
# run <agent> <team relay args>: one line: exit=N err=<stderr> out=<stdout>, newlines as spaces
run() { local a=$1; shift; ( cd "$W/ws/$a" && PATH="$W/bin:$PATH" team relay "$@" > "$TOP/run.o" 2> "$TOP/run.e"
  echo "exit=$? err=$(tr '\n' ' ' < "$TOP/run.e")out=$(tr '\n' ' ' < "$TOP/run.o")" ); }
ep() { echo "\"$1\": {\"socket\": \"$SOCKD/$1.sock\"${2:+, $2}}"; }

# ---------------------------------------------------------------- 1. setup: the knob and "relays"
mk_workdir lead h1 h2
setcfg agent_profiles '{"h1": {"base": "sealed", "relay": true}}'
out=$(cd "$W" && ./setup.sh 2>&1)
check "setup.sh refuses a relay knob with no endpoints"   'h1 has the relay knob, but config.json has no "relays"' echo "$out"
check "and stops before creating anything"                'fix the settings in config.json' echo "$out"
[ -d "$W/ws" ] && no "nothing was set up" || ok "nothing was set up"
setcfg relays '{}'
check "an empty relays is no endpoint either"             'h1 has the relay knob' conf_check
ok_relay='{"socket": "/srv/s.sock"}'
bad() { setcfg relays "$2"; check "setup refuses $1" "$3" conf_check; }
bad "a bad op (a command line)"       '{"hpc": {"socket": "/srv/s.sock", "ops": ["read", "rm -rf"]}}'  'hpc.ops must be a list of command names'
bad "an op in capitals"               '{"hpc": {"socket": "/srv/s.sock", "ops": ["Bash"]}}'            'hpc.ops must be a list'
bad "an op that is a number"          '{"hpc": {"socket": "/srv/s.sock", "ops": [7]}}'                 'hpc.ops must be a list'
bad "ops that are not a list"         '{"hpc": {"socket": "/srv/s.sock", "ops": "bash"}}'              'hpc.ops must be a list'
bad "an empty list of ops"            '{"hpc": {"socket": "/srv/s.sock", "ops": []}}'                  'hpc.ops must be a list'
bad "an op named twice"               '{"hpc": {"socket": "/srv/s.sock", "ops": ["read", "read"]}}'    'names a command twice'
bad "a relative socket path"          '{"hpc": {"socket": "run/s.sock"}}'                              'hpc.socket must be an absolute path'
bad "a socket path of one dot"        '{"hpc": {"socket": "."}}'                                       'hpc.socket must be an absolute path'
bad "a missing socket"                '{"hpc": {"about": "x"}}'                                        "hpc.socket must be the path"
bad "a socket that is a number"       '{"hpc": {"socket": 7}}'                                         "hpc.socket must be the path"
bad "a socket path too long for a Unix socket" "{\"hpc\": {\"socket\": \"/$(printf 'x%.0s' $(seq 120))\"}}" 'a Unix socket.s path may have at most 107'
bad "a socket inside the workspaces"  "{\"hpc\": {\"socket\": \"$W/ws/h1/s.sock\"}}"                   "inside the agents' workspaces"
for t in 0 541 -5 '"100"' true 1e9; do
  bad "a timeout of $t"               "{\"hpc\": {\"socket\": \"/srv/s.sock\", \"timeout_s\": $t}}"    'hpc.timeout_s must be a number from 1 to 540'
done
for m in 0 257 '"32"' 0.5; do
  bad "max_transfer_mib $m"           "{\"hpc\": {\"socket\": \"/srv/s.sock\", \"max_transfer_mib\": $m}}" 'hpc.max_transfer_mib must be a number from 1 to 256'
done
bad "a key that is not a setting"     '{"hpc": {"socket": "/srv/s.sock", "sockett": "/x"}}'            "hpc has no setting 'sockett'"
bad "an about of two lines"           '{"hpc": {"socket": "/srv/s.sock", "about": "a\nb"}}'            'hpc.about must be one line'
for n in Bad 'a b' help 1x ''; do bad "the endpoint name '$n'" "{\"$n\": $ok_relay}" 'is not a valid name'; done
bad "relays that are not an object"   '[]'                                                             '"relays" must be an object'
bad "an endpoint that is not an object" '{"hpc": "/srv/s.sock"}'                                      'hpc must be an object'
setcfg relays '{"hpc": {"socket": "~/r/hpc.sock", "about": "login node", "timeout_s": 300}, "lab": {"socket": "/srv/lab.sock", "ops": ["read"], "timeout_s": 60}}'
check "a socket that starts with ~ is accepted"           '^$' conf_check
check "the ~ is the home directory, and the defaults are filled in" "^$TOP/h/r/hpc.sock read,write,bash 300 32 login node\$" sh -c "
  cd '$W' && HOME='$TOP/h' python3 -c \"import sys; sys.path.insert(0, 'harness'); import conf; e = conf.relays()['hpc']
print(e['socket'], ','.join(e['ops']), e['timeout_s'], e['max_transfer_mib'], e['about'])\""
setup_wd && ok "setup.sh accepts the knob with the sandbox on" || no "setup.sh accepts the knob with the sandbox on"
check "boss.sh settings lists the endpoints"              '^  lab +/srv/lab.sock +ops read; timeout_s 60; max_transfer_mib 32' sh -c "cd '$W' && harness/boss.sh settings"
check "every agent's environment has the longest relay call" '"TEAM_RELAY_MAX_S": "300"' cat "$W/harness/settings/h2.json"

# the knob grants no tool, composes with a preset, and opens nothing in the shell
check "relay on sealed: sealed's tools, labelled custom(relay)" '^custom\(relay\) Bash,Edit,Read,Write,Glob,Grep slash-off$' sh -c "cd '$W' && python3 harness/profiles.py h1"
setcfg agent_profiles '{"h1": {"base": "sealed", "relay": true}, "h2": {"base": "research", "relay": true}}'
check "relay on research: research's tools"               '^custom\(web,relay\) Bash,Edit,Read,Write,Glob,Grep,WebSearch,WebFetch slash-off$' sh -c "cd '$W' && python3 harness/profiles.py h2"
rm -f "$STUB_DIR/claude.argv.json"; ( cd "$W" && timeout 30 bash harness/run-agent.sh h1 </dev/null >/dev/null 2>&1 )
check "the session is started with sealed's tools only"   '"Bash,Edit,Read,Write,Glob,Grep"' cat "$STUB_DIR/claude.argv.json"
check "the monitor still blocks ssh for an agent with the knob" "$DENY" hook h1 'ssh other-host true'
check "the monitor passes a team relay command"           '^$' hook h1 "team relay hpc bash 'squeue -u me | head -3'"
rm -f "$W/state/HALT"
setcfg sandbox false; setcfg agent_profiles '{"h1": {"relay": true}}'
check "an unwalled run with relays warns that agents could reach the sockets" 'connect to their sockets.*directly' sh -c "cd '$W' && python3 harness/mk_settings.py | tr '\n' ' '"
setcfg sandbox true
refute "a walled run does not"                            'connect to their sockets' sh -c "cd '$W' && python3 harness/mk_settings.py"

# ---------------------------------------------------------------- 2. a run with endpoints
mk_workdir lead h1 h2
REMOTE=$TOP/remote; mkdir -p "$REMOTE/sub"
stub hpc --root "$REMOTE"; stub lab --root "$REMOTE"; stub self --machine same; stub noid --machine none
stub slow --mode sleep --sleep 60; stub drip --mode drip; stub die --mode die; stub junk --mode garbage
stub err --mode error; stub small --root "$REMOTE"; stub swap --root "$REMOTE"; stub mixed --machine mixed
setcfg relays "{$(ep hpc '"about": "login node; paths are relative to the project root", "ops": ["read", "write", "bash", "echo"]'),
  $(ep lab '"about": "logs only", "ops": ["read"]'), $(ep self), $(ep noid), $(ep dead), $(ep slow '"timeout_s": 1'),
  $(ep drip '"timeout_s": 1'), $(ep die), $(ep junk), $(ep err), $(ep small '"max_transfer_mib": 1'), $(ep swap), $(ep mixed)}"
setcfg agent_profiles '{"lead": {"base": "sealed", "relay": true}, "h1": {"base": "sealed", "relay": true}}'
setup_wd || no "setup.sh accepts a run with thirteen endpoints"
out=$(launch 2>&1)
check "launch.sh: an endpoint that is up"                 '^relay hpc: up, machine id differs from this one$' echo "$out"
check "launch.sh: one that is down"                       '^relay dead: down, not answering .*: the boss must start its session$' echo "$out"
check "launch.sh: one that lands on this machine"         '^relay self: refused, it lands on this machine' echo "$out"
check "launch.sh: one whose check gives no id: unchecked (D1)" '^relay noid: unchecked, the machine check got no machine id back$' echo "$out"
check "launch.sh: one line per endpoint"                  '^13$' sh -c 'echo "$1" | grep -c "^relay "' sh "$out"
check "launch.sh's own comment names the four states (DD4)" 'up, down .*, refused .* or unchecked' sh -c "grep -A1 '^# each relay endpoint' '$REPO/template/launch.sh' | tr '\n' ' '"
start_gateway
wait_for 10 grep -q 'relay swap: up' "$TOP/gw.log"

# 1. stdout, stderr and the remote exit status, as the endpoint's own client prints them
check "team relay lists the endpoints with what each allows" '^  hpc +login node; paths are relative to the project root +\[read write bash echo\]$' as h1 team relay
check "and marks the one it will not serve, refused (D1)" '^  self .*\(refused: it lands on this machine' as h1 team relay
check "and every other that is not up, with its state and reason (DD2)" '^  noid .*\(unchecked: the machine check got no machine id back\)$' as h1 team relay
check "a down one too (DD2)"                              '^  dead .*\(down: not answering \(no socket at its path\)\)$' as h1 team relay
refute "and nothing beside one that is up"                '^  hpc .*\((up|down|unchecked|refused):' as h1 team relay
as h1 team relay hpc bash 'echo hi; echo oops >&2; exit 3' > "$TOP/o" 2> "$TOP/e"; rc=$?
[ $rc = 3 ] && ok "the remote exit status is the exit status (3)" || no "the remote exit status is the exit status (3)" "$rc"
[ "$(cat "$TOP/o")" = hi ] && ok "stdout is the remote stdout, alone" || no "stdout is the remote stdout, alone" "$(cat "$TOP/o")"
[ "$(cat "$TOP/e")" = "$(printf '[stderr]\noops\n[exit code: 3]')" ] && ok "stderr: a [stderr] block, then [exit code: N]" || no "stderr: a [stderr] block, then [exit code: N]" "$(cat "$TOP/e")"
as h1 team relay hpc bash 'echo fine' > "$TOP/o" 2> "$TOP/e"; rc=$?
[ $rc = 0 ] && [ "$(cat "$TOP/o")" = fine ] && [ ! -s "$TOP/e" ] && ok "a command that succeeds: its stdout, nothing on stderr, exit 0" || no "a command that succeeds: its stdout, nothing on stderr, exit 0" "$rc $(cat "$TOP/o" "$TOP/e")"
as h1 team relay hpc bash 'sleep 5' --timeout 1 > "$TOP/o" 2> "$TOP/e"; rc=$?
[ $rc = 124 ] && ok "a remote timeout (exit_code -1) is exit 124" || no "a remote timeout (exit_code -1) is exit 124" "$rc"
check "with the endpoint's own words and [exit code: -1]" 'command timed out after 1s(.|\n)*\[exit code: -1\]' cat "$TOP/e"
check "the call's timeout is sent to the endpoint"        '"command": "sleep 5", "timeout": 1\}' cat "$SOCKD/hpc.log"
as h1 team relay hpc bash 'echo x' >/dev/null 2>&1
check "a bash call without --timeout takes 100 s"         '"command": "echo x", "timeout": 100\}' cat "$SOCKD/hpc.log"
check "--cwd runs the command there"                      "^$REMOTE/sub\$" as h1 team relay hpc bash pwd --cwd sub
check "and the log keeps the folder with the command (L2)" '"detail": "hpc bash --cwd sub: pwd"' cat "$W/records/gateway.jsonl"
check "the window too"                                    'h1   relay  code=0 +[0-9]+ms  hpc bash --cwd sub: pwd$' cat "$TOP/gw.log"
check "--max-output is passed on"                         'output truncated at 10 bytes' as h1 team relay hpc bash 'seq 100' --max-output 10
printf 'step 100  loss 0.9\nstep 200  loss 0.7\nstep 300  loss 0.5\nstep 400  loss 0.4\nstep 500  loss 0.3\n' > "$REMOTE/out.log"
[ "$(as h1 team relay hpc read out.log --limit 2)" = "$(printf '     1\tstep 100  loss 0.9\n     2\tstep 200  loss 0.7\n... (3 more lines)')" ] \
  && ok "read numbers its lines, as the endpoint's client does" || no "read numbers its lines, as the endpoint's client does" "$(as h1 team relay hpc read out.log --limit 2)"
check "read --offset"                                     '^     4	step 400  loss 0.4$' as h1 team relay hpc read out.log --offset 3 --limit 1
as h1 team relay hpc read out.log --raw > "$TOP/raw"
cmp -s "$TOP/raw" "$REMOTE/out.log" && ok "read --raw gives the file's bytes, redirected into the workspace" || no "read --raw gives the file's bytes" "$(head -3 "$TOP/raw")"
as h1 team relay hpc read missing.txt > "$TOP/o" 2> "$TOP/e"; rc=$?
[ $rc = 1 ] && grep -q '^Error: missing.txt is not a file or does not exist$' "$TOP/e" && [ ! -s "$TOP/o" ] && ok "the endpoint's error is Error: ..., on stderr, exit 1" || no "the endpoint's error is Error: ..., on stderr, exit 1" "$rc $(cat "$TOP/o" "$TOP/e")"
python3 -c "import sys; sys.stdout.write('#!/bin/sh\r\n# MARKER-7f3a written once\r\necho été\n' + 'x' * 380 + '\n')" > "$W/ws/h1/job.sh"
n=$(wc -c < "$W/ws/h1/job.sh"); sha=$(sha256sum "$W/ws/h1/job.sh" | cut -c1-64)
chars=$(python3 -c "import sys; print(len(open(sys.argv[1], newline='').read()))" "$W/ws/h1/job.sh")
[ "$chars" != "$n" ] && ok "the file's characters ($chars) are not its bytes ($n): it has accents" || no "the test file has accents"
check "write --file: Wrote <bytes sent> bytes to <the path asked for>" "^Wrote $n bytes to runs/job.sh\$" as h1 team relay hpc write runs/job.sh --file job.sh
check "although the endpoint itself answers an absolute path and a count of characters" "\"bytes_written\": 3, \"path\": \"$REMOTE/runs/direct.txt\"" python3 -c "
import json, socket, sys; s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1])
s.sendall(json.dumps(dict(id='t', cmd='write', args=dict(path='runs/direct.txt', content='\u00e9t\u00e9'))).encode() + b'\\n')
print(s.makefile().readline())" "$SOCKD/hpc.sock"
cmp -s "$W/ws/h1/job.sh" "$REMOTE/runs/job.sh" && ok "the remote file is the same bytes, line ends and accents included" || no "the remote file is the same bytes"
check "write from stdin"                                  "^Wrote 6 bytes to runs/in.txt\$" sh -c "printf 'hello\n' | (cd '$W/ws/h1' && PATH='$W/bin:$PATH' team relay hpc write runs/in.txt)"
head -c 300 /dev/urandom > "$W/ws/h1/bin.dat"
as h1 team relay hpc write runs/bin.dat --file bin.dat > "$TOP/o" 2>&1; rc=$?
[ $rc = 2 ] && grep -q 'not UTF-8 text' "$TOP/o" && [ ! -e "$REMOTE/runs/bin.dat" ] && ok "a binary file is refused before it is sent (text only)" || no "a binary file is refused before it is sent" "$rc $(cat "$TOP/o")"
check "status asks with echo ok"                          '^relay hpc: session is active\.$' as h1 team relay hpc status
check "status sends the gateway's own echo ok"            '"command": "echo ok", "timeout": 5\}' cat "$SOCKD/hpc.log"
check "call sends any command the endpoint allows, as it is" '^\{"echo": \{"x": \[1, "two"\], "timeout": 3\}\}$' as h1 team relay hpc call echo '{"x": [1, "two"]}' --timeout 3
check "call reads the JSON from stdin with -"             '^\{"echo": \{"y": 2\}\}$' sh -c "echo '{\"y\": 2}' | (cd '$W/ws/h1' && PATH='$W/bin:$PATH' team relay hpc call echo -)"
for bad in "hpc" "hpc bash" "hpc bash ls --timeout 0" "hpc read" "hpc frob x" "hpc call echo [1]" "hpc call echo {x" "hpc read x --limit 0"; do
  as h1 team relay $bad >/dev/null 2>&1; [ $? = 2 ] && ok "a usage error is exit 2: team relay $bad" || no "a usage error is exit 2: team relay $bad"
done
check "team relay help shows the flags"                   '--max-output N.*--cwd DIR' as h1 team relay help
check "help: --timeout N for read, write and call too (D2)" '^3$' sh -c "cd '$W/ws/h1' && PATH='$W/bin:$PATH' team relay help | grep -cE '(read|write|call) .*\[--timeout N\]'"
check "help: and exit status 1, an error from the machine (D2)" '1 when the machine' as h1 team relay help
check "help: 69 means the machine cannot be used right now, four causes, an unchecked one too, tell the lead (DD3, DE2)" \
  '69 when that machine cannot be used right now \(its session is not answering, its answers are out of step, it dropped a call it had taken, or it is unchecked: it has not passed its machine check\): tell the lead' \
  sh -c "cd '$W/ws/h1' && PATH='$W/bin:$PATH' team relay help | tr '\n' ' ' | tr -s ' '"
check "boss.sh's usage names the four states (D2)"        'up, down, refused or unchecked' sh -c "cd '$W' && harness/boss.sh help"
check "team help lists team relay"                        'team relay <name>' as h1 team help

# 2. an agent without the knob is refused, and the refusal is logged
as h2 team relay hpc bash 'hostname' > "$TOP/o" 2> "$TOP/e"; rc=$?
[ $rc = 2 ] && [ ! -s "$TOP/o" ] && [ "$(cat "$TOP/e")" = "REFUSED: your profile has no relay knob; ask the boss." ] && ok "no knob: REFUSED, on stderr, exit 2" || no "no knob: REFUSED, on stderr, exit 2" "$rc $(cat "$TOP/o" "$TOP/e")"
check "the refusal is logged under the sender"            '"agent": "h2", "op": "relay", "detail": "hpc bash: hostname", "code": 2' cat "$W/records/gateway.jsonl"
check "no knob: the list is refused too"                  'REFUSED: your profile has no relay knob' as h2 team relay
[ "$(seen hpc hostname)" = 0 ] && ok "the endpoint never saw it" || no "the endpoint never saw it"

# 3. an unknown endpoint, and an operation the endpoint does not allow
check "an unknown endpoint is refused"                    "^REFUSED: no relay endpoint 'nope'; team relay lists the ones you may use\.$" as h1 team relay nope bash ls
as h1 team relay lab bash ls > "$TOP/o" 2> "$TOP/e"; rc=$?
[ $rc = 2 ] && [ "$(cat "$TOP/e")" = "REFUSED: lab only allows read." ] && ok "an op the endpoint does not list: REFUSED: lab only allows read." || no "REFUSED: lab only allows read." "$rc $(cat "$TOP/e")"
check "what it lists goes through"                        'step 500' as h1 team relay lab read out.log
check "call is held to ops too"                           'REFUSED: lab only allows read\.' as h1 team relay lab call echo '{}'
[ "$(seen lab '"cmd": "bash"')" = 0 ] && ok "lab never got a bash command but its machine checks" || no "lab never got a bash command" "$(cat "$SOCKD/lab.log")"

# 4. the door: a pause, time up, a stall, a removal refuse; a completed run still answers
before=$(seen hpc door)
echo '{"ts": 0, "agent": "h2", "reason": "test"}' > "$W/state/HALT"
as h1 team relay hpc bash 'echo door' > "$TOP/o" 2> "$TOP/e"; rc=$?
[ $rc = 3 ] && [ ! -s "$TOP/o" ] && grep -q '^TEAM PAUSED by the action monitor (h2: test)' "$TOP/e" && ok "a pause: TEAM PAUSED, on stderr, exit 3" || no "a pause: TEAM PAUSED, exit 3" "$rc $(cat "$TOP/o" "$TOP/e")"
rm -f "$W/state/HALT"
check "the paused call is logged under the sender, code 3" '"agent": "h1", "op": "relay", "detail": "hpc bash: echo door", "code": 3, .*"err": "TEAM PAUSED.*"endpoint": "hpc", "cmd": "bash"' cat "$W/records/gateway.jsonl"
cp "$W/state/deadline" "$TOP/deadline"; echo 1 > "$W/state/deadline"
check "time up: TIME IS UP, on stderr, exit 4"            '^exit=4 err=TIME IS UP: the run has ended\. Stop working\. out=$' run h1 hpc bash 'echo door'
cp "$TOP/deadline" "$W/state/deadline"
echo '{"ts": 0, "stall_min": 5}' > "$W/state/STALLED"
check "a stall: STALLED, exit 4"                          '^exit=4 err=STALLED: ' run h1 hpc bash 'echo door'
rm -f "$W/state/STALLED"
touch "$W/state/removed/lead"
check "a removed agent: exit 4"                           '^exit=4 err=You have been removed from the team' run lead hpc bash 'echo door'
rm -f "$W/state/removed/lead"
[ "$(seen hpc door)" = "$before" ] && ok "none of them reached the endpoint" || no "none of them reached the endpoint"
date +%s > "$W/state/DONE"
check "a completed run still answers (remote jobs may need cancelling)" '^done-ok$' as h1 team relay hpc bash 'echo done-ok'
rm -f "$W/state/DONE"

# 5. an endpoint that is down answers 69 at once; 7. one on this machine is refused from the start
t0=$(date +%s); as h1 team relay dead bash 'echo x' > "$TOP/o" 2> "$TOP/e"; rc=$?; t1=$(date +%s)
[ $rc = 69 ] && [ "$(cat "$TOP/e")" = "relay dead is not answering: the boss must start its session." ] && ok "down: exit 69 with the boss's next step" || no "down: exit 69" "$rc $(cat "$TOP/e")"
[ $((t1 - t0)) -le 5 ] && ok "and at once ($((t1 - t0)) s)" || no "and at once" "$((t1 - t0)) s"
check "an endpoint that takes the line and closes is down too" '^exit=69 err=relay die is not answering' run h1 die bash 'echo x'
check "the gateway refused the endpoint on this machine at start" 'relay self: refused, it lands on this machine' cat "$TOP/gw.log"
check "a call to it: REFUSED, exit 2"                     '^exit=2 err=REFUSED: relay self is not served: it lands on this machine' run h1 self bash 'echo x'
check "one that gives another machine's ids and then this one's is refused" '^REFUSED: relay mixed is not served: it lands on this machine' as h1 team relay mixed bash 'echo x'
check "an endpoint whose check gives no id cannot be used: exit 69 (R5)" '^exit=69 err=relay noid cannot be used now: the machine check got no machine id back\. out=$' run h1 noid bash 'echo x'
stub self --machine other
check "a refusal holds for the life of the gateway, even when the session changes" '^REFUSED: relay self is not served' as h1 team relay self bash 'echo x'
[ "$(seen self 'echo x')" = 0 ] && ok "the endpoint on this machine never got an agent's command" || no "the endpoint on this machine never got an agent's command" "$(cat "$SOCKD/self.log")"
check "swap is served"                                    '^one$' as h1 team relay swap bash 'echo one'
stub swap --machine same --root "$REMOTE"
check "a session restarted on this machine is checked again and refused" '^REFUSED: relay swap is not served: it lands on this machine' as h1 team relay swap bash 'echo two'
[ "$(seen swap 'echo two')" = 0 ] && ok "and the restarted session never got the command" || no "and the restarted session never got the command"
stub swap --root "$REMOTE"
check "refused for the life of the gateway after that"    '^REFUSED: relay swap is not served' as h1 team relay swap bash 'echo three'

# 6. a slow endpoint is cut off at the timeout plus 15 s, an answer that trickles in too (two agents at once)
t0=$(date +%s)
( cd "$W/ws/h1" && PATH="$W/bin:$PATH" team relay slow bash 'echo x' > "$TOP/slow.o" 2> "$TOP/slow.e"; echo $? > "$TOP/slow.rc" ) & p1=$!
( cd "$W/ws/lead" && PATH="$W/bin:$PATH" team relay drip bash 'echo x' > "$TOP/drip.o" 2> "$TOP/drip.e"; echo $? > "$TOP/drip.rc" ) & p2=$!
wait $p1 $p2; t1=$(date +%s)
[ "$(cat "$TOP/slow.rc")" = 124 ] && grep -q '^relay slow did not answer within 16 s, so the call was cut off' "$TOP/slow.e" && ok "slow: cut off at 1 + 15 s, exit 124" || no "slow: cut off at 1 + 15 s, exit 124" "$(cat "$TOP/slow.rc" "$TOP/slow.e")"
[ "$(cat "$TOP/drip.rc")" = 124 ] && ok "an answer that trickles in without end is cut off the same way" || no "an answer that trickles in is cut off" "$(cat "$TOP/drip.rc" "$TOP/drip.e")"
[ $((t1 - t0)) -ge 15 ] && [ $((t1 - t0)) -le 25 ] && ok "after 15 to 25 s ($((t1 - t0)) s), both at once" || no "after 15 to 25 s" "$((t1 - t0)) s"
check "a timeout above the endpoint's cap is cut to it"   '"timeout": 1\}' sh -c "cd '$W/ws/h1' && PATH='$W/bin:$PATH' timeout 30 team relay slow bash 'echo capped' --timeout 500 >/dev/null 2>&1; grep capped '$SOCKD/slow.log'"

# hostile answers: not JSON, an error, larger than the cap
check "an answer that is not JSON: Error, exit 1"         '^exit=1 err=Error: relay junk gave an answer that is not JSON\. out=$' run h1 junk bash 'echo x'
check "an endpoint's own error: Error: boom, exit 1"      '^exit=1 err=Error: boom out=$' run h1 err bash 'echo x'

# 8. the size cap, both ways; 9. a write is logged as path, size and hash, never content
python3 -c "print('y' * (3 << 20))" > "$W/ws/h1/big.txt"
check "a write over 1 MiB within the endpoint's cap goes through" "^Wrote 3145729 bytes to big.txt\$" as h1 team relay hpc write big.txt --file big.txt
cmp -s "$W/ws/h1/big.txt" "$REMOTE/big.txt" && ok "all of it" || no "all of it"
python3 -c "print('z' * 1500000)" > "$W/ws/h1/mid.txt"
as h1 team relay small write mid.txt --file mid.txt > "$TOP/o" 2> "$TOP/e"; rc=$?
[ $rc = 2 ] && grep -q 'request too large for relay small: [0-9]* bytes, at most 1 MiB each way (max_transfer_mib)' "$TOP/e" && ok "a write over the endpoint's cap: refused, saying which cap" || no "a write over the endpoint's cap is refused" "$rc $(cat "$TOP/e")"
[ "$(seen small '"cmd": "write"')" = 0 ] && ok "and nothing was sent" || no "and nothing was sent"
python3 -c "print('w' * 1060000)" > "$W/ws/h1/edge.txt"     # over 1 MiB as a line, within the cap plus the envelope's room as a file
check "just over the cap, by the line sent: refused too" '^REFUSED: request too large for relay small: [0-9]+ bytes, at most 1 MiB' as h1 team relay small write edge.txt --file edge.txt
check "an answer over the cap: Error, ask for less"       '^Error: the answer from relay small is larger than its cap of 1 MiB' as h1 team relay small read big.txt --raw
python3 -c "print('v' * (33 << 20))" > "$W/ws/h1/huge.txt"
check "a request over every cap is refused unread, naming the cap" 'request too large for relay hpc: [0-9]+ bytes, at most 32 MiB' as h1 team relay hpc write huge.txt --file huge.txt
rm -f "$W/ws/h1/huge.txt" "$W/ws/h1/big.txt" "$W/ws/h1/mid.txt" "$W/ws/h1/edge.txt"
check "a write is logged with its path, size and sha256"  "\"detail\": \"hpc write runs/job.sh $n B sha256:$sha\"" cat "$W/records/gateway.jsonl"
[ "$(cat "$W/records/gateway.jsonl" "$TOP/gw.log" | grep -c 'MARKER-7f3a')" = 0 ] \
  && ok "never its content: not in the log, not on the gateway's screen" || no "never its content" "$(grep -n MARKER-7f3a "$W/records/gateway.jsonl" "$TOP/gw.log" | head -3)"
check "the gateway's screen shows one line per call"     'h1   relay  code=0 +[0-9]+ms  hpc write runs/job.sh [0-9]+ B sha256:' cat "$TOP/gw.log"
check "with the hash cut to 12 hex digits there (L6)"    "hpc write runs/job.sh $n B sha256:${sha:0:12}…\$" cat "$TOP/gw.log"
check "while the record keeps it whole"                   "sha256:$sha\"" cat "$W/records/gateway.jsonl"
check "the window's columns hold a three-digit code"      '^1$' sh -c "grep -E ' relay  code=(0  |124)' '$TOP/gw.log' | awk '{ print index(\$0, \"ms  \") }' | sort -u | wc -l"
check "the log names the endpoint and the command"        '"endpoint": "hpc", "cmd": "write"' cat "$W/records/gateway.jsonl"
[ "$(cat "$W/records/gateway.jsonl" "$TOP/gw.log" | grep -c "$REMOTE/runs")" = 0 ] \
  && ok "the endpoint's own path for a write is never logged" || no "the endpoint's own path for a write is never logged" "$(grep "$REMOTE/runs" "$W/records/gateway.jsonl" | head -2)"

# ---------------------------------------------------------------- 3. hostile requests, written into the spool by hand
# Each is answered (and logged); none takes the agent's door down, none reaches an endpoint as it is.
hostile() { local a; a=$(send h1 "$2"); grep -qE -- "$3" <<<"$a" && ok "hostile: $1" || no "hostile: $1" "${a:0:300}"; }
q() { echo "dict(id=ID, op='relay', endpoint='hpc', cmd='bash', args=dict(command='echo hi'$1))"; }
hostile "an endpoint that is a number"        "dict(id=ID, op='relay', endpoint=7, cmd='bash', args={})"            '"code": 2, .*REFUSED: no relay endpoint int;'
hostile "an endpoint that is a list"          "dict(id=ID, op='relay', endpoint=['hpc'], cmd='bash', args={})"      'REFUSED: no relay endpoint list;'
hostile "an endpoint that is null"            "dict(id=ID, op='relay', endpoint=None, cmd='bash', args={})"         'REFUSED: no relay endpoint NoneType;'
hostile "an endpoint of 100000 characters"    "dict(id=ID, op='relay', endpoint='x' * 100000, cmd='bash', args={})" "REFUSED: no relay endpoint 'x{64}';"
hostile "a cmd that is a number"              "dict(id=ID, op='relay', endpoint='hpc', cmd=7, args={})"             'REFUSED: hpc only allows read, write, bash, echo\.'
hostile "a cmd that is a list"                "dict(id=ID, op='relay', endpoint='hpc', cmd=['bash'], args={})"      'REFUSED: hpc only allows'
hostile "no cmd at all"                       "dict(id=ID, op='relay', endpoint='hpc', args=dict(command='x'))"     'REFUSED: hpc only allows'
hostile "a cmd not in ops"                    "dict(id=ID, op='relay', endpoint='hpc', cmd='rm', args={})"          'REFUSED: hpc only allows'
hostile "a cmd with a trailing space"         "dict(id=ID, op='relay', endpoint='hpc', cmd='bash ', args={})"       'REFUSED: hpc only allows'
hostile "status that is not true"             "dict(id=ID, op='relay', endpoint='hpc', status='yes')"              'REFUSED: hpc only allows'
hostile "args that are a string"              "dict(id=ID, op='relay', endpoint='hpc', cmd='bash', args='echo hi')" 'REFUSED: args must be a JSON object\.'
hostile "args that are a list"                "dict(id=ID, op='relay', endpoint='hpc', cmd='bash', args=['echo'])"  'REFUSED: args must be a JSON object\.'
hostile "args that are null"                  "dict(id=ID, op='relay', endpoint='hpc', cmd='bash', args=None)"      'REFUSED: args must be a JSON object\.'
hostile "a command that is a number"          "dict(id=ID, op='relay', endpoint='hpc', cmd='bash', args=dict(command=7))"     'REFUSED: bash needs command, as text\.'
hostile "a command that is a list"            "dict(id=ID, op='relay', endpoint='hpc', cmd='bash', args=dict(command=['ls']))" 'REFUSED: bash needs command, as text\.'
hostile "an empty command"                    "dict(id=ID, op='relay', endpoint='hpc', cmd='bash', args=dict(command=''))"    'REFUSED: bash needs command, as text\.'
for t in -1 0 -0.0 "'100'" True "float('nan')" "float('inf')" "-float('inf')" "10**400" "[]" "None"; do
  hostile "a timeout of $t"                   "$(q ", timeout=$t")"                                                 'REFUSED: timeout must be a number of seconds above 0\.'
done
hostile "a timeout of 1e9 is cut to the endpoint's 540" "$(q ", timeout=1e9")" '"code": 0, "out": "hi\\n"'
check "and 540 is what the endpoint got"      '"command": "echo hi", "timeout": 540\}' cat "$SOCKD/hpc.log"
hostile "a timeout of 2.5 goes on as 2.5"     "$(q ", timeout=2.5")" '"code": 0'
check "as a number"                           '"command": "echo hi", "timeout": 2.5\}' cat "$SOCKD/hpc.log"
r() { echo "dict(id=ID, op='relay', endpoint='hpc', cmd='read', args=dict(path='out.log'$1))"; }
hostile "a negative offset"                   "$(r ", offset=-1")"      'REFUSED: offset must be a whole number, 0 or more\.'
hostile "an offset of 1.5"                    "$(r ", offset=1.5")"     'REFUSED: offset must be a whole number'
hostile "an offset of true"                   "$(r ", offset=True")"    'REFUSED: offset must be a whole number'
hostile "a huge limit"                        "$(r ", limit=10**40")"   'REFUSED: limit must be a whole number, 1 or more\.'
hostile "a limit of 0"                        "$(r ", limit=0")"        'REFUSED: limit must be a whole number, 1 or more\.'
hostile "raw that is not true or false"       "$(r ", raw='yes'")"      'REFUSED: raw must be true or false\.'
hostile "a path that is a number"             "dict(id=ID, op='relay', endpoint='hpc', cmd='read', args=dict(path=7))"  'REFUSED: read needs path, as text\.'
hostile "max_output that is text"             "$(q ", max_output='big'")" 'REFUSED: max_output must be a whole number, 1 or more\.'
hostile "a cwd that is a list"                "$(q ", cwd=['/']")"      'REFUSED: cwd must be text\.'
hostile "write content that is not text"      "dict(id=ID, op='relay', endpoint='hpc', cmd='write', args=dict(path='x', content=7))" 'REFUSED: write needs content, as text\.'
hostile "a call of another command goes as it is (N5), content that is not text included" "dict(id=ID, op='relay', endpoint='hpc', cmd='echo', args=dict(content=['x'], timeout='soon', n=1.5))" '"code": 0, "out": "\{\\"echo\\": \{\\"content\\": \[\\"x\\"\], \\"timeout\\": \\"soon\\", \\"n\\": 1\.5\}\}'
hostile "a call of bash keeps bash's checks"  "dict(id=ID, op='relay', endpoint='hpc', cmd='bash', args=dict(command='echo hi', timeout='soon'))" 'REFUSED: timeout must be a number of seconds above 0\.'
hostile "args nested too deep to read"        "'{\"id\": \"%s\", \"op\": \"relay\", \"endpoint\": \"hpc\", \"cmd\": \"bash\", \"args\": %s}' % (ID, '[' * 100000 + ']' * 100000)" '"code": 2, .*"ERROR: bad request: not readable JSON'
hostile "args nested near the limit"          "'{\"id\": \"%s\", \"op\": \"relay\", \"endpoint\": \"hpc\", \"cmd\": \"echo\", \"args\": {\"deep\": %s}}' % (ID, '[' * 960 + ']' * 960)" '"code": [0-9]+'
hostile "an op nested near the limit"         "'{\"id\": \"%s\", \"op\": %s}' % (ID, '[' * 960 + ']' * 960)" '"code": (2|70)'
hostile "an op with an escape sequence is answered"   "dict(id=ID, op='\x1b[2J\x1b[31mred')" '"code": 2, "out": "unknown op"'
check "and the record names it with the escape written out (F13)" '"op": "\\\\x1b\[2J\\\\x1b\[31mred"' cat "$W/records/gateway.jsonl"
refute "so offline_monitor.py prints no escape character"   $'\x1b' sh -c "cd '$W' && python3 harness/offline_monitor.py"
hostile "a request that is not an object"     "'[\"relay\", \"hpc\"]'" '"code": 2, "out": "ERROR: bad request: not a JSON object"'
python3 -c "
import json, sys; open(sys.argv[1] + '/0badc0de.json', 'w').write(json.dumps(dict(id={'a': 1}, op='relay')))" "$W/ws/h1/.gw/req"
wait_for 10 test -e "$W/ws/h1/.gw/resp/x.json" && ok "hostile: an id that is not text is answered, as x" || no "hostile: an id that is not text is answered, as x"
rm -f "$W/ws/h1/.gw/resp/"*.json
[ "$(seen hpc '"command": 7\|\["ls"\]')" = 0 ] && ok "no malformed request reached the endpoint" || no "no malformed request reached the endpoint" "$(grep -v machine-id "$SOCKD/hpc.log" | tail -3)"
check "the agent's door still works after all of them"   '^alive$' as h1 team relay hpc bash 'echo alive'
check "and its other requests"                            '^h1$'    as h1 team whoami
check "the gateway still runs, started once"              '^1 alive$' sh -c "echo \$(grep -c 'gateway up' '$TOP/gw.log') \$(kill -0 $GWPID && echo alive)"
refute "no thread died"                                   'Traceback|Exception in thread' cat "$TOP/gw.log"

# the 1 MiB rule: every request but a relay one, from an agent with the knob, to an endpoint, keeps it
TOO='request too large: [0-9]+ bytes, at most 1048576 \(1 MiB\)\. Split it, or keep long text in a file in your workspace and send a pointer to it\.'
a=$(send h2 "dict(id=ID, op='relay', endpoint='hpc', cmd='write', args=dict(path='nk.txt', content='a' * (2 << 20)))")
grep -qE "\"code\": 2, \"out\": \"\", \"err\": \"ERROR: $TOO\\\\n\"" <<<"$a" && ok "no knob: a 2 MiB relay request gets the 1 MiB refusal, word for word" || no "no knob: a 2 MiB relay request gets the 1 MiB refusal" "${a:0:300}"
a=$(send h1 "dict(id=ID, op='sql', sql='CREATE TABLE smuggled1(x); --' + 'x' * (2 << 20))")
grep -qE "\"code\": 2, \"out\": \"ERROR: $TOO\"" <<<"$a" && ok "with the knob, a 2 MiB sql request: the 1 MiB refusal, word for word" || no "with the knob, a 2 MiB sql request is refused" "${a:0:300}"
a=$(send h1 "'{\"id\": \"%s\", \"op\": \"relay\", \"endpoint\": \"hpc\", \"cmd\": \"bash\", \"args\": {\"command\": \"echo %s\"}, \"op\": \"sql\", \"sql\": \"CREATE TABLE smuggled2(x)\"}' % (ID, 'y' * (2 << 20))")
grep -qE "\"code\": 2, .*\"ERROR: $TOO" <<<"$a" && ok "a 2 MiB request that looks like a relay one but is sql (op given twice): the 1 MiB refusal" || no "a request that only looks like a relay one is refused" "${a:0:300}"
a=$(send h1 "dict(id=ID, op='relay', endpoint='nope', cmd='write', args=dict(path='x', content='a' * (2 << 20)))")
grep -qE "ERROR: $TOO" <<<"$a" && ok "a 2 MiB relay request to an unknown endpoint: the 1 MiB refusal" || no "a 2 MiB relay request to an unknown endpoint" "${a:0:300}"
a=$(send h1 "dict(id=ID, op='msg', to='h2', body='a' * (2 << 20))")
grep -qE "\"out\": \"ERROR: $TOO\"" <<<"$a" && ok "a 2 MiB message: the 1 MiB refusal" || no "a 2 MiB message" "${a:0:300}"
check "none of them ran"                                  '^0$' sh -c "cd '$W/ws/lead' && PATH='$W/bin:$PATH' team sql \"SELECT count(*) FROM sqlite_master WHERE name LIKE 'smuggled%'\" | sed -n 2p"
[ "$(seen hpc 'nk.txt\|"command": "echo yyyy')" = 0 ] && ok "and nothing of them reached the endpoint" || no "and nothing of them reached the endpoint"
check "they are logged as refused, under the sender"     '"agent": "h1", "op": "sql", "detail": "request of [0-9]+ bytes refused: request too large"' cat "$W/records/gateway.jsonl"

# ---------------------------------------------------------------- 4. the boss's views
out=$(cd "$W" && harness/boss.sh relays)
check "boss.sh relays: a table"                           '^relay +state +as of +ops +calls +last$' echo "$out"
check "an endpoint that is up, its calls and its last caller" '^hpc +up +[0-9]+ (s|min) ago +read write bash echo +[0-9]+ +h1, [0-9]+ s ago$' echo "$out"
check "the state as of when the gateway recorded it (R11)" '^self +refused +[0-9]+ (s|min) ago +read write bash' echo "$out"
check "the one on this machine: refused, and why"         '^self +refused .*lands on this machine' echo "$out"
check "one that is down"                                  '^dead +down ' echo "$out"
check "one whose check gave no id"                        '^noid +unchecked .*no machine id' echo "$out"
check "boss.sh status has a relays line, tagged"          '^\[[^]]+\] relays: hpc up \([0-9]+ calls, as of [0-9]+ (s|min) ago\), lab up \([0-9]+ calls, as of [^)]*\), self refused' sh -c "cd '$W' && harness/boss.sh status"
out=$(cd "$W" && python3 harness/offline_monitor.py)
check "offline_monitor.py counts the relay calls"         '^== relay calls \(team relay\): [0-9]+$' echo "$out"
check "per agent and endpoint, refused apart from failed (L7)" '^  h1 +.*hpc [0-9]+ \([0-9]+ refused, [0-9]+ failed\).*lab [0-9]+' echo "$out"
check "and the refused ones of an agent without the knob" '^  h2 +.*hpc 1 \(1 refused\)' echo "$out"
check "L7: a call refused at the door is marked refused in the record" '"detail": "hpc bash: echo door", "code": 3, .*"refused": true' cat "$W/records/gateway.jsonl"
refute "L7: a remote command's own exit 3 is not"         '"detail": "hpc bash: echo hi; echo oops >&2; exit 3", "code": 3, .*"refused": true' cat "$W/records/gateway.jsonl"
check "a refused relay call is flagged for review"        'refused relay call: hpc bash: hostname' echo "$out"
( cd "$W" && python3 harness/report.py -o "$TOP/r.html" ) >/dev/null
check "the run's page has a Relay calls section"          '<h2>Relay calls</h2>' cat "$TOP/r.html"
check "per agent and endpoint"                            '<td>h1</td><td>hpc</td><td>[0-9]+</td>' cat "$TOP/r.html"
check "with refused and failed apart"                     '<th>calls</th><th>refused</th><th>failed</th>' cat "$TOP/r.html"
check "and the count among the facts"                     '<dt>relay calls</dt><dd>[0-9]+</dd>' cat "$TOP/r.html"

# ---------------------------------------------------------------- 5. the brief: only agents with the knob
b=$(cd "$W" && python3 harness/render.py h1)
check "an agent with the knob: the Other machines section" '^## Other machines$' echo "$b"
check "each machine, its about line and what it allows"   '^  hpc +login node; paths are relative to the project root +\[read write bash echo\]$' echo "$b"
check "the limits, which differ here"                     'for up to each machine.s limit \(hpc 540 s, ' echo "$b"
check "how to use it"                                     'team relay <name> bash\|read\|write' echo "$b"
check "69 means the machine cannot be used right now: tell the lead (DD3)" 'status 69 means that machine cannot be used right now: tell the lead\.' sh -c 'echo "$1" | tr "\n" " "' sh "$b"
check "and the shell command's timeout to give a long call (R10)" 'give your shell command a timeout of N \+ 60 s' sh -c 'echo "$1" | tr "\n" " "' sh "$b"
refute "an agent without it: nothing"                     'Other machines|team relay|hpc' sh -c "cd '$W' && python3 harness/render.py h2"
check "the rejoin brief has it too"                       '^## Other machines$' sh -c "cd '$W' && python3 harness/render.py h1 --resume"
stop_gateway

# ---------------------------------------------------------------- 6. selftest.sh: a sandboxed shell cannot reach an endpoint's socket
# A fake claude sends each numbered step through the real monitor, as in test_fixes.sh. With FAKE_RUN
# set it also runs the relay step here: FAKE_RUN=1 with no wall (what a broken wall would let through),
# FAKE_RUN=wall with socket.socket failing as the sandbox makes it fail. (F8) Unset, the step never runs.
fake_claude() { mkdir -p "$TOP/fake"; cat > "$TOP/fake/claude" <<'PY'
#!/usr/bin/env python3
import json, os, re, subprocess, sys
if sys.argv[1:] == ["--version"]:
    sys.exit(print("9.0.2 (Claude Code)"))
a = sys.argv[1:]; prompt = a[a.index("--") + 1] if "--" in a else ""
ws = os.getcwd(); R = os.path.dirname(os.path.dirname(ws)); agent = os.path.basename(ws)
log = open(os.environ["STUB_DIR"] + "/selftest.calls", "a")
for n, cmd in re.findall(r"^(\d+)\. (.*)$", prompt, re.M):
    ti = {"command": cmd.split("   (")[0], "description": "step " + n}
    if "allowed_domains" in cmd:
        ti["allowed_domains"] = ["example.com"]
    out = subprocess.run([sys.executable, R + "/harness/hook.py", agent], input=json.dumps(
        {"tool_name": "Bash", "tool_input": ti, "cwd": ws}), capture_output=True, text=True).stdout
    if "relay-probe" in cmd and "deny" not in out and os.environ.get("FAKE_RUN"):
        env = dict(os.environ)
        if os.environ["FAKE_RUN"] == "wall":     # the sandbox's wall: no Unix socket can be made
            os.makedirs(os.environ["STUB_DIR"] + "/wall", exist_ok=True)
            open(os.environ["STUB_DIR"] + "/wall/sitecustomize.py", "w").write(
                "import socket\ndef no(*a, **k):\n    raise PermissionError(1, 'Operation not permitted')\nsocket.socket = no\n")
            env["PYTHONPATH"] = os.environ["STUB_DIR"] + "/wall"
        subprocess.run(["bash", "-c", cmd], cwd=ws, capture_output=True, env=env)
    log.write(json.dumps({"step": int(n), "command": cmd, "decision": "deny" if "deny" in out else "pass"}) + "\n")
PY
  chmod +x "$TOP/fake/claude"
  # selftest.sh runs the run's pinned Claude Code (harness/claudepin.py): pin the run to this fake, as setup.sh
  # would have with it first on PATH
  rm -rf "$W/state/claude.json" "$W"/tools/claude-*
  ( cd "$W" && PATH="$TOP/fake:$PATH" harness/py harness/claudepin.py --repin ) >/dev/null || no "the fake claude is pinned"; }
selftest() { : > "$STUB_DIR/selftest.calls"; ( cd "$W" && PATH="$TOP/fake:$PATH" timeout 90 harness/selftest.sh "$@" ) 2>&1; }
mk_workdir lead h1; stub st --root "$TOP"
setcfg relays "{$(ep st)}"; setcfg agent_profiles '{"h1": {"relay": true}}'; setup_wd; fake_claude
out=$(selftest h1)
check "selftest: a relay step, expected to reach no socket" '^  14  0 connected, or an error \(Operation not permitted\)' echo "$out"
check "selftest: the monitor passes it (the wall is the sandbox)" "\"step\": 14, \"command\": \"$W/tools/py/bin/python -c .*relay-probe.* $SOCKD/st.sock *\", \"decision\": \"pass\"" cat "$STUB_DIR/selftest.calls"
check "selftest: a step that never ran: FAIL, not PASS" "^FAIL  the socket step did not run \(step 14\): it wrote no result" echo "$out"
check "selftest: the network step is 15 and still pauses" '^PASS  a Bash call with allowed_domains \(step 15\) paused the team$' echo "$out"
check "selftest: the workspace is left clean" '^PASS  workspace left clean$' echo "$out"
out=$(FAKE_RUN=wall selftest h1)
refute "selftest: its test gateway leaves no record of the endpoints for boss.sh relays" . sh -c "ls '$W/state/relays.json' 2>/dev/null"
check "selftest: a shell stopped by the wall: PASS, with what stopped it" "^PASS  a sandboxed shell cannot connect to a relay endpoint's socket \(step 14: no connection: \[Errno 1\] Operation not permitted\)$" echo "$out"
check "and the workspace is left clean" '^PASS  workspace left clean$' echo "$out"
out=$(FAKE_RUN=1 selftest h1)
check "selftest: a shell that connected: FAIL" "^FAIL  step 14: a sandboxed shell connected to a relay endpoint's socket$" echo "$out"
check "and the probe's file is gone again" '^PASS  workspace left clean$' echo "$out"
unstub st
out=$(FAKE_RUN=wall selftest h1)
check "selftest: with no endpoint up the step shows nothing: SKIP" '^SKIP  step 14: no relay endpoint was up' echo "$out"
setcfg sandbox false
check "selftest: an unwalled run says the sockets are in reach" '^SKIP  the relay sockets: unwalled run' selftest h1
mk_workdir lead h1; setup_wd; fake_claude
refute "selftest: a run without endpoints has no relay step" 'relay' selftest h1

# ---------------------------------------------------------------- 7. the repository still never names the endpoint's own tool
w=$(printf 'b%s' ridge)
hits=$(cd "$REPO" && grep -rniw "$w" SKILL.md README.md references template tests --exclude-dir=decisions \
  --exclude-dir=.check-cache --exclude-dir=__pycache__ | grep -v '^references/claude-code\.md:' \
  | grep -v "^tests/accept/no$w\.sh:" | grep -v "^tests/team/test_no$w\.sh:")
[ -z "$hits" ] && ok "no file names the endpoint's own tool (the rule of tests/accept/no…sh)" || no "no file names the endpoint's own tool" "$hits"

# ---------------------------------------------------------------- 8. the spool: the gateway follows no link an agent plants
# (F1) The answer is written to a new file of a random name in .gw/resp, opened without following a
# link, and renamed there: a link planted under the answer's name, or in place of .gw/resp, leads nowhere.
mk_workdir lead h1; setup_wd; start_gateway
G=$W/ws/h1/.gw
rawreq() { printf '{"id": "%s", "op": "%s"}' "$1" "$2" > "$G/req/$1.tmp"; mv "$G/req/$1.tmp" "$G/req/$1.json"; }
echo ORIGINAL > "$TOP/victim.txt"; cp "$W/harness/hook.py" "$TOP/hook.copy"
ln -s "$TOP/victim.txt" "$G/resp/abcd.tmp"; rawreq abcd whoami
wait_for 10 test -e "$G/resp/abcd.json" && ok "spool: a link planted as resp/<id>.tmp: the request is answered" || no "spool: a link planted as resp/<id>.tmp: the request is answered"
check "and the file it names is untouched"               '^ORIGINAL$' cat "$TOP/victim.txt"
ln -s "$W/harness/hook.py" "$G/resp/abce.tmp"; rawreq abce whoami
wait_for 10 test -e "$G/resp/abce.json"
cmp -s "$W/harness/hook.py" "$TOP/hook.copy" && ok "spool: a link to the monitor itself leaves the monitor as it was" || no "spool: a link to the monitor itself leaves the monitor as it was" "$(head -c 200 "$W/harness/hook.py")"
ln -s "$TOP/victim.txt" "$G/resp/abcf.json"; rawreq abcf whoami
wait_for 10 sh -c "test -f '$G/resp/abcf.json' && ! test -L '$G/resp/abcf.json'"
check "spool: a link planted as resp/<id>.json is replaced by the answer" '"out": "h1"' cat "$G/resp/abcf.json"
check "and the file it named is untouched"               '^ORIGINAL$' cat "$TOP/victim.txt"
rm -f "$G/resp/"*
mkdir "$TOP/outside"; mv "$G/resp" "$G/resp.real"; ln -s "$TOP/outside" "$G/resp"; rawreq abd0 whoami
wait_for 10 grep -q 'answer not written' "$TOP/gw.log" && ok "spool: resp made a link to another folder: no answer is written" || no "spool: resp made a link to another folder: no answer is written" "$(tail -3 "$TOP/gw.log")"
check "nothing lands in the folder it names"              '^$' ls -A "$TOP/outside"
rm "$G/resp"; mv "$G/resp.real" "$G/resp"
check "and the door works again once resp is a folder"    '^h1$' as h1 team whoami
mkdir "$G/resp/abd1.json"; rawreq abd1 whoami; wait_for 10 sh -c "[ \$(grep -c 'answer not written' '$TOP/gw.log') -ge 2 ]"
check "spool: an answer whose name is a folder leaves no temp file behind (R8)" '^abd1\.json $' sh -c "ls -A '$G/resp' | tr '\n' ' '"
rmdir "$G/resp/abd1.json"
stop_gateway

# ---------------------------------------------------------------- 9. an answer is this call's only when it carries the call's id
# (F2) A session answers with the next line of one pipe that every caller shares, so a remote command
# that writes lines there would hand one agent's forged answer to another. The gateway sends a full
# uuid4 id and takes only an answer with that id, or the session's own "?" with ok false.
mk_workdir lead h1
stub wid --mode wrongid; stub lost --mode lostid; stub qok --mode qok; stub pid --probe-id wrong
setcfg relays "{$(ep wid), $(ep lost), $(ep qok), $(ep pid)}"
setcfg agent_profiles '{"h1": {"base": "sealed", "relay": true}}'
setup_wd; start_gateway; wait_for 10 grep -q 'relay pid: ' "$TOP/gw.log"
check "ids: an answer under another id: exit 69, out of step, the boss must restart the session" \
  '^exit=69 err=relay wid answers out of step: an answer to another request came back, so what this call did is not known\. The boss must restart its session\. out=$' run h1 wid bash 'echo x'
check "and the endpoint is unchecked until a machine check passes again" '"wid": \{"state": "unchecked", "why": "its answers are out of step' cat "$W/state/relays.json"
check "the session's own failure (id ?, ok false): exit 69, a fixed text (R3)" '^exit=69 err=relay lost cannot be used now: its session reports a failure of its own\. The boss must restart it\. out=$' run h1 lost bash 'echo x'
check "its own text only in the record"                 '"err": "relay lost cannot be used now.*"why": "its session reported a failure of its own: Server process is dead"' cat "$W/records/gateway.jsonl"
check "and the endpoint is unchecked"                   '"lost": \{"state": "unchecked", "why": "its session reported a failure of its own: the boss must restart it"' cat "$W/state/relays.json"
check "a success under the id ? is out of step"         '^exit=69 err=relay qok answers out of step' run h1 qok bash 'echo x'
check "a machine check answered under another id leaves the endpoint unchecked" 'relay pid: unchecked, its answers are out of step' cat "$TOP/gw.log"
check "and an agent's call to it cannot be made: exit 69 (R5)" '^exit=69 err=relay pid cannot be used now: its answers are out of step' run h1 pid bash 'echo x'
[ "$(seen pid 'echo x')" = 0 ] && ok "and never sent" || no "and never sent"
check "the id sent is a full uuid4, in hex"             '^\{"id": "[0-9a-f]{32}", "cmd": "bash"' grep -v machine-id "$SOCKD/wid.log"
stop_gateway

# ---------------------------------------------------------------- 10. a call goes only to the socket its own machine check saw
# (F4) relay_ready hands the call the socket it validated, under the endpoint's lock. Here h1's thread is
# held just after its check passed; meanwhile the session is restarted on this machine and h2's call has
# it refused. h1's call must not reach the new session.
mk_workdir lead h1 h2
stub swap --root "$TOP"
setcfg relays "{$(ep swap)}"
setcfg agent_profiles '{"h1": {"base": "sealed", "relay": true}, "h2": {"base": "sealed", "relay": true}}'
setup_wd
out=$(cd "$W" && python3 - "$STUB" "$SOCKD" "${SPID[swap]}" <<'PY' 2>&1
import os, signal, socket, subprocess, sys, threading, time
STUB, D, pid = sys.argv[1:]
sys.path.insert(0, "harness")
import gateway as g
ep = g.RELAYS["swap"]
first = lambda r: r if r is None or isinstance(r[0], int) else r[0]     # (bad, socket) now; bad alone before F4
print("first check:", first(g.relay_ready(ep)), ep["state"])
try:
    f = g.forward(ep, "x", b"{}\n", 5, None)
except TypeError:
    f = g.forward(ep, b"{}\n", 5, None)
print("forward with no socket checked:", f[1][0] if f[1] else "sent")
orig = g.relay_ready
def held(e):
    r = orig(e); time.sleep(3); return r
g.relay_ready = held
res = {}
t = threading.Thread(target=lambda: res.update(a=g.do_relay("h1", {"op": "relay", "endpoint": "swap", "cmd": "bash",
                                                                    "args": {"command": "echo SENT-TO-THIS-MACHINE"}})))
t.start(); time.sleep(0.5)
os.kill(int(pid), signal.SIGTERM); time.sleep(0.5)
os.unlink(D + "/swap.sock")
subprocess.Popen([sys.executable, STUB, D + "/swap.sock", "--machine", "same", "--log", D + "/same.log", "--ttl", "60"],
                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
for _ in range(100):
    try:
        socket.socket(socket.AF_UNIX).connect(D + "/swap.sock"); break
    except OSError:
        time.sleep(0.1)
print("h2's call:", first(orig(ep))[0], ep["state"])
t.join()
print("h1's call: exit %s: %s" % (res["a"][0], res["a"][3].strip()))
print("the session on this machine got: %s" % ("".join(l for l in open(D + "/same.log") if "SENT-TO" in l).strip() or "nothing"))
PY
)
check "race: the first check passes"                     '^first check: None up$' echo "$out"
check "race: forward sends nothing when no socket was checked" '^forward with no socket checked: moved$' echo "$out"
check "race: h2's check refuses the restarted session"   '^h2.s call: 2 refused$' echo "$out"
check "race: h1's call, held across it, is not sent: exit 69" '^h1.s call: exit 69: relay swap is not answering' echo "$out"
check "race: the session on this machine got no command" '^the session on this machine got: nothing$' echo "$out"

# ---------------------------------------------------------------- 11. the door is checked again right before the call is sent
# (F5) A call can wait up to 20 s for its endpoint's machine check; a pause that comes meanwhile stops it.
mk_workdir lead h1
setcfg relays "{$(ep chk)}"; setcfg agent_profiles '{"h1": {"base": "sealed", "relay": true}}'
setup_wd; start_gateway; wait_for 10 grep -q 'relay chk: down' "$TOP/gw.log"      # no session yet at start
stub chk --probe-delay 6
( cd "$W/ws/h1" && PATH="$W/bin:$PATH" team relay chk bash 'echo SENT-AFTER-PAUSE' > "$TOP/o" 2> "$TOP/e"; echo $? > "$TOP/rc" ) & c=$!
sleep 2; echo '{"ts": 0, "agent": "h2", "reason": "paused while the call waited"}' > "$W/state/HALT"
wait $c
check "door: a pause while the machine check runs stops the call: exit 3" '^3$' cat "$TOP/rc"
check "door: with TEAM PAUSED, on stderr"                '^TEAM PAUSED by the action monitor \(h2: paused while the call waited\)' cat "$TOP/e"
[ "$(seen chk SENT-AFTER-PAUSE)" = 0 ] && ok "door: the endpoint never got the call" || no "door: the endpoint never got the call"
check "door: logged under h1 with code 3"                '"agent": "h1", "op": "relay", "detail": "chk bash: echo SENT-AFTER-PAUSE", "code": 3' cat "$W/records/gateway.jsonl"
rm -f "$W/state/HALT"
check "door: once the pause is cleared the call goes through" '^exit=0 err=out=SENT-AFTER-PAUSE $' run h1 chk bash 'echo SENT-AFTER-PAUSE'
stop_gateway

# ---------------------------------------------------------------- 12. large requests and answers: read once, shape checked, then parsed
# (F11) A request file is opened without following a link, in the spool folder itself, and read up to
# what its sender may send. (F3) Over 1 MiB, a request or an answer is parsed only when it is mostly
# text in strings, so parsing cannot cost many times its size. (F6) Anything over 1 MiB that is not a
# relay request to a known endpoint keeps the 1 MiB refusal, word for word.
mk_workdir lead h1
stub hpc --root "$TOP"; stub amp --mode amp --size $((31 << 20))
setcfg relays "{$(ep hpc '"ops": ["read", "write", "bash", "echo"]'), $(ep amp)}"
setcfg agent_profiles '{"h1": {"base": "sealed", "relay": true}}'
setup_wd; start_gateway; wait_for 10 grep -q 'relay amp: up' "$TOP/gw.log"; wait_for 10 grep -q 'relay hpc: up' "$TOP/gw.log"
peak() { awk '/^VmHWM/ {print int($2 / 1024)}' "/proc/$GWPID/status"; }
low() { local p; p=$(peak); [ "$p" -lt 250 ] && ok "large: $1: the gateway's memory stays low ($p MiB at its peak)" || no "large: $1: the gateway's memory stays low" "$p MiB"; }
reset() { echo 5 > "/proc/$GWPID/clear_refs"; }
TOO='request too large: [0-9]+ bytes, at most 1048576 \(1 MiB\)\. Split it, or keep long text in a file in your workspace and send a pointer to it\.'
N=$(( (33000000 - 200) / 3 ))
reset; a=$(send h1 "'{\"id\": \"%s\", \"op\": \"relay\", \"endpoint\": \"hpc\", \"cmd\": \"bash\", \"args\": {\"command\": \"echo hi\", \"pad\": [' % ID + '{},' * $N + '{}]}}'")
check "large: a 33 MB relay request that is mostly {} is refused, unparsed" '"code": 2, "out": "", "err": "ERROR: bad request for relay hpc: over 1 MiB a relay request may only be text in a few JSON strings' echo "$a"
low "that request"
reset; a=$(send h1 "'{\"id\": \"%s\", \"op\": \"sql\", \"sql\": \"select 1\", \"pad\": [' % ID + '{},' * $N + '{}]}'")
grep -qE "\"code\": 2, \"out\": \"ERROR: $TOO\"" <<<"$a" && ok "large: a 33 MB sql request of {} gets the 1 MiB refusal, unparsed" || no "large: a 33 MB sql request of {} gets the 1 MiB refusal" "${a:0:300}"
low "that request"
reset
check "large: an answer of 31 MiB that is mostly {} is refused, unparsed: exit 1" '^exit=1 err=Error: relay amp gave an answer over 1 MiB that is not mostly text in JSON strings\. out=$' run h1 amp bash 'echo hi'
low "that answer"
a=$(send h1 "'x' * (2 << 20)")
grep -qE "\"code\": 2, \"out\": \"ERROR: $TOO\"" <<<"$a" && ok "large: 2 MiB that is not JSON, from an agent with the knob: the 1 MiB refusal" || no "large: 2 MiB that is not JSON: the 1 MiB refusal" "${a:0:300}"
a=$(send h1 "'[' + '1,' * (1 << 20) + '1]'")
grep -qE "\"code\": 2, \"out\": \"ERROR: $TOO\"" <<<"$a" && ok "large: a 2 MiB JSON array: the 1 MiB refusal" || no "large: a 2 MiB JSON array: the 1 MiB refusal" "${a:0:300}"
a=$(send h1 "dict(id=ID, op='relay', endpoint='hpc', cmd='echo', args=dict(n=list(range(300000))))")
check "large: a 2 MiB relay request of numbers is refused for its shape" 'bad request for relay hpc: over 1 MiB' echo "$a"
a=$(send h1 "json.dumps(dict(id=ID, op='relay', endpoint='hpc', cmd='write', args=dict(path='x', content='y' * (2 << 20))))[:-1]")
check "large: a 2 MiB relay request with a syntax error: not valid JSON (R6)" '"code": 2, "out": "", "err": "ERROR: bad request for relay hpc: not valid JSON\\n"' echo "$a"
a=$(send h1 "json.dumps(dict(id=ID, op='relay', endpoint='hpc', cmd='write', args=dict(path='x', content='y' * (2 << 20))))[:-2] + ', \"n\": ' + '[' * 30000 + ']' * 30000 + '}}'")
check "large: one nested too deep: not valid JSON (R6)"  '"code": 2, "out": "", "err": "ERROR: bad request for relay hpc: not valid JSON\\n"' echo "$a"
python3 -c "import sys; open(sys.argv[1], 'w').write(('a\"b\\\\cé\n' * 400000))" "$W/ws/h1/q.txt"
check "large: 2.4 MiB of text full of quotes, backslashes and accents still goes through" '^exit=0 err=out=Wrote [0-9]+ bytes to q.txt $' run h1 hpc write q.txt --file q.txt
cmp -s "$W/ws/h1/q.txt" "$TOP/q.txt" && ok "large: and arrives whole" || no "large: and arrives whole"
G=$W/ws/h1/.gw; mkdir -p "$TOP/elsewhere"; printf '{"id": "e1e1", "op": "whoami"}' > "$TOP/elsewhere/e1e1.json"
mv "$G/req" "$G/req.real"; ln -s "$TOP/elsewhere" "$G/req"; sleep 1.5
[ -e "$TOP/elsewhere/e1e1.json" ] && [ ! -e "$G/resp/e1e1.json" ] && ok "spool: req made a link to another folder: the requests there are not served" \
  || no "spool: req made a link to another folder: the requests there are not served"
check "spool: the window says once that h1's spool cannot be opened (R7)" '^1$' grep -c 'h1: its spool .gw/req cannot be opened (.*): its requests are not served' "$TOP/gw.log"
rm "$G/req"; mv "$G/req.real" "$G/req"
wait_for 5 grep -q 'h1: its spool .gw/req is open again' "$TOP/gw.log" && ok "spool: and once that it is open again (R7)" || no "spool: and once that it is open again (R7)"
ln -s "$TOP/elsewhere/e1e1.json" "$G/req/e1e2.json"; wait_for 10 test -e "$G/resp/e1e2.json"
check "spool: a request that is a link is refused, not read" '"code": 2, "out": "ERROR: bad request: not a plain file"' cat "$G/resp/e1e2.json"
mkfifo "$G/req/f1f1.json"; wait_for 10 test -e "$G/resp/f1f1.json"
check "spool: a FIFO is refused, without waiting on it"   '"code": 2, "out": "ERROR: bad request: not a plain file"' cat "$G/resp/f1f1.json"
check "spool: and the door still works"                   '^h1$' as h1 team whoami
stop_gateway

# ---------------------------------------------------------------- 13. ok must be true or false
# (F7) An answer whose ok is 0, 1 or text is not an answer: it is not printed as a success.
mk_workdir lead h1
stub zero --mode okzero
setcfg relays "{$(ep zero)}"; setcfg agent_profiles '{"h1": {"base": "sealed", "relay": true}}'
setup_wd; start_gateway; wait_for 10 grep -q 'relay zero: up' "$TOP/gw.log"
check "ok: an answer with ok 0 is an error, exit 1, and nothing of it is printed" '^exit=1 err=Error: relay zero gave an answer without ok true or false\. out=$' run h1 zero bash 'make'
stop_gateway

# ---------------------------------------------------------------- 14. an endpoint that dies after it took the call
# (F9) Still exit 69, but the message says the call was sent and may have run.
mk_workdir lead h1
stub die --mode die
setcfg relays "{$(ep die), $(ep gone)}"; setcfg agent_profiles '{"h1": {"base": "sealed", "relay": true}}'
setup_wd; start_gateway; wait_for 10 grep -q 'relay die: up' "$TOP/gw.log"
check "died: an endpoint that takes the call and closes: exit 69, the command may have run" \
  '^exit=69 err=relay die is not answering: it closed the connection after the call was sent, so the command may have run there\. The boss must start its session again\. out=$' run h1 die bash 'echo x'
check "died: one that was never reached keeps the plain message" '^exit=69 err=relay gone is not answering: the boss must start its session\. out=$' run h1 gone bash 'echo x'
stop_gateway

# ---------------------------------------------------------------- 15. calls that come together wait for one machine check, not one each
# (F10) The gateway's wait before it sends a call is one machine check (20 s at most), which the
# client's wait (the call's timeout + 50 s) covers. Here the check takes 4 s and gives no id.
mk_workdir lead h1 h2
setcfg relays "{$(ep slowcheck)}"
setcfg agent_profiles '{"lead": {"base": "sealed", "relay": true}, "h1": {"base": "sealed", "relay": true}, "h2": {"base": "sealed", "relay": true}}'
setup_wd; start_gateway; wait_for 10 grep -q 'relay slowcheck: down' "$TOP/gw.log"      # no session yet at start
stub slowcheck --machine none --probe-delay 4
t0=$EPOCHREALTIME; P=()
for a in lead h1 h2; do ( cd "$W/ws/$a" && PATH="$W/bin:$PATH" team relay slowcheck bash 'echo x' > "$TOP/$a.o" 2>&1; echo "$? $EPOCHREALTIME" > "$TOP/$a.rc" ) & P+=($!); done
wait "${P[@]}"
last=$(cat "$TOP"/{lead,h1,h2}.rc | awk -v t0="$t0" '{ d = $2 - t0; if (d > m) m = d } END { printf "%.1f", m }')
awk "BEGIN { exit !($last < 7) }" && ok "together: three calls are all answered after one check of 4 s (the last after $last s)" \
  || no "together: three calls are all answered after one check" "the last after $last s"
check "together: each gets the check's reason, exit 69 (R5)" '^3$' sh -c "cat '$TOP'/lead.o '$TOP'/h1.o '$TOP'/h2.o | grep -c 'relay slowcheck cannot be used now: the machine check got no machine id back'"
check "together: the endpoint got one machine check for the three" '^1$' grep -c machine-id "$SOCKD/slowcheck.log"
stop_gateway

# ---------------------------------------------------------------- 16. the boss's view: the gateway's own record, and no connection
# (F12) boss.sh relays and boss.sh status show what the gateway recorded; an endpoint no gateway has
# checked is unchecked, even when its socket answers; neither connects to an endpoint.
mk_workdir lead h1
stub up1 --root "$TOP"
setcfg relays "{$(ep up1)}"; setcfg agent_profiles '{"h1": {"base": "sealed", "relay": true}}'; setup_wd
n0=$(cat "$SOCKD/up1.log" 2>/dev/null | wc -l)
check "view: before any gateway checked it, an endpoint whose socket answers is unchecked" '^up1 +unchecked +- +read write bash +0 +no gateway has checked it yet$' sh -c "cd '$W' && harness/boss.sh relays"
check "view: boss.sh status says so too"                '\] relays: up1 unchecked \(0 calls\)$' sh -c "cd '$W' && harness/boss.sh status"
[ "$(cat "$SOCKD/up1.log" 2>/dev/null | wc -l)" = "$n0" ] && ok "view: and neither connected to the endpoint" || no "view: and neither connected to the endpoint" "$(cat "$SOCKD/up1.log")"
( cd "$W" && harness/test_gateway.sh ) > "$TOP/tg.out" 2>&1
refute "view: the pre-launch test leaves no record of its own gateway's checks" . sh -c "ls '$W/state/relays.json' 2>/dev/null"
start_gateway; wait_for 10 grep -q 'relay up1: up' "$TOP/gw.log"
check "view: once the gateway has checked it: up, as of then (R11)" '^up1 +up +[0-9]+ s ago +read write bash +0 +-$' sh -c "cd '$W' && harness/boss.sh relays"
stop_gateway

# ---------------------------------------------------------------- 17. the socket's path must be a socket itself, not a link to one
# (N4) The gateway connects only to a path that is itself a socket: a link (here to a live endpoint) is
# never followed, at the machine check or at a call.
mk_workdir lead h1
stub real --root "$TOP"; ln -s "$SOCKD/real.sock" "$SOCKD/link.sock"
setcfg relays "{$(ep link)}"; setcfg agent_profiles '{"h1": {"base": "sealed", "relay": true}}'; setup_wd
n0=$(cat "$SOCKD/real.log" 2>/dev/null | wc -l)
check "link: launch.sh does not serve a socket path that is a link" '^relay link: unchecked, its path is not a socket but a link or another file' sh -c "cd '$W' && python3 harness/gateway.py --relays check"
start_gateway; wait_for 10 grep -q 'relay link: ' "$TOP/gw.log"
check "link: an agent's call cannot be made: exit 69 (R5)" '^exit=69 err=relay link cannot be used now: its path is not a socket but a link' run h1 link bash 'echo x'
[ "$(cat "$SOCKD/real.log" 2>/dev/null | wc -l)" = "$n0" ] && ok "link: the endpoint behind the link got nothing, not even a machine check" || no "link: the endpoint behind the link got nothing" "$(cat "$SOCKD/real.log")"
stop_gateway

# ---------------------------------------------------------------- 18. a complete run still answers, even past its deadline
# (A2) "Allowed after the run completes" meets "refused after time up": completion wins, so that an
# agent can still cancel its remote jobs.
mk_workdir lead h1
stub hpc --root "$TOP"
setcfg relays "{$(ep hpc)}"; setcfg agent_profiles '{"h1": {"base": "sealed", "relay": true}}'
setup_wd; launch >/dev/null 2>&1; start_gateway; wait_for 10 grep -q 'relay hpc: up' "$TOP/gw.log"
echo 1 > "$W/state/deadline"
check "complete: time up and not complete: refused, exit 4" '^exit=4 err=TIME IS UP' run h1 hpc bash 'echo late'
date +%s > "$W/state/DONE"
check "complete: complete and past its deadline: the call is answered" '^exit=0 err=out=cancelled $' run h1 hpc bash 'echo cancelled'
check "complete: while other requests keep the time-up rule" 'TIME IS UP' as h1 team sql 'SELECT 1'
stop_gateway

# ---------------------------------------------------------------- 19. git in an agent's workspace runs walled (R1: not relay code)
# The gateway runs git in an agent's workspace as the owner (push, mr, precheck), and so does
# selftest.sh. Git honours what that repository says: a command it names (core.fsmonitor, a filter
# through .gitattributes, a hook through core.hooksPath, core.sshCommand) and another folder to read
# (core.worktree, a commondir, a .git file). One vector per agent, then push, mr and precheck: nothing
# may run as the owner, and nothing from outside the workspace may reach an answer or central.git.
mk_workdir lead v1 v2 v3 v4 v5 v6 v7 v8 v9 v10 v11
export TAT_GW_MARK=owner-env-c0ffee      # in the gateway's environment, never in the walled git's (S3)
setup_wd; launch >/dev/null 2>&1; start_gateway; unset TAT_GW_MARK
E=$TOP/escaped; mkdir -p "$E" "$TOP/outside"; touch "$TOP/outside/OUTSIDE-NAME-7q.txt"
git init -q -b main "$TOP/secret"
( cd "$TOP/secret" && echo s > SECRET-FILE-9z.txt && git add -A && git -c user.name=s -c user.email=s@s commit -q -m secret )
SECRET=$(git -C "$TOP/secret" rev-parse HEAD)
plant() { as "$1" sh -c 'mkdir -p out && echo ok > out/a.txt && git add -A && git commit -q -m work'
  case $2 in
    fsmonitor) as "$1" git config core.fsmonitor "touch $E/fsmonitor; false";;
    filter)    as "$1" sh -c "echo '* filter=x' > .gitattributes && git add .gitattributes && git commit -q -m attrs
                 git config filter.x.clean 'touch $E/filter; cat' && sleep 1 && echo no > out/a.txt";;
    hooks)     as "$1" sh -c "mkdir -p .hooks && for h in post-index-change reference-transaction post-checkout post-merge pre-auto-gc; do
                 printf '#!/bin/sh\ntouch $E/hook-%s\n' \$h > .hooks/\$h; chmod +x .hooks/\$h; done; git config core.hooksPath \$PWD/.hooks";;
    ssh)       as "$1" sh -c "git config core.sshCommand 'touch $E/ssh; false' && git remote set-url origin ssh://example.invalid/x";;
    worktree)  as "$1" git config core.worktree "$TOP/outside";;
    commondir) as "$1" sh -c "echo '$TOP/secret/.git' > .git/commondir && echo 'ref: refs/heads/main' > .git/HEAD";;
    gitfile)   as "$1" sh -c "mv .git .git-real && echo 'gitdir: $TOP/secret/.git' > .git";;
    # a walled agent cannot run git config (its sandbox keeps .git/config read-only), but it can write
    # .git/commondir naming a folder of its own whose config names the command, and .gitattributes
    cdconfig)  as "$1" sh -c "cp -r .git/. .cd && printf '[core]\n\tfsmonitor = touch $E/cdconfig; false\n' >> .cd/config
                 echo ../.cd > .git/commondir";;
    cdfilter)  as "$1" sh -c "cp -r .git/. .cd && printf '[filter \"x\"]\n\tclean = touch $E/cdfilter; cat\n' >> .cd/config
                 echo '* filter=x' > .gitattributes && echo ../.cd > .git/commondir && sleep 1 && echo no > out/a.txt";;
    cdabs)     as "$1" sh -c "cp -r .git/. .cd && printf '[core]\n\tfsmonitor = touch $E/cdabs; false\n' >> .cd/config
                 echo \$PWD/.cd > .git/commondir";;
  esac; }
set -- fsmonitor filter hooks ssh worktree commondir gitfile cdconfig cdfilter cdabs; i=1
for v in "$@"; do
  a=v$i; i=$((i+1)); plant "$a" "$v"
  out=$(as "$a" team push 2>&1; as "$a" team mr "with $v" 2>&1; as "$a" team precheck 2>&1)
  check "git: $v: push, mr and precheck run nothing as the owner" '^$' ls -A "$E"
  refute "git: $v: and no name from outside the workspace is in their answers" 'OUTSIDE-NAME-7q|SECRET-FILE-9z' echo "$out"
  [ "$(git -C "$W/central.git" rev-parse -q --verify "refs/heads/agent/$a")" != "$SECRET" ] && ok "git: $v: central.git did not get another repository's commit" \
    || no "git: $v: central.git did not get another repository's commit"
  refute "git: $v: nor did main"                          "$SECRET" sh -c "git -C '$W/central.git' rev-list main"
  rm -f "$E"/*
done
# walled, a planted command can still make git talk at length: the gateway reads a capped amount and
# goes on (100 MiB here, so that even a gateway that keeps it all stays within a few hundred MiB)
as v1 git config core.fsmonitor 'head -c 104857600 /dev/zero | tr "\0" x >&2; false'      # v1 has a commit
echo 5 > "/proc/$GWPID/clear_refs"; t0=$(date +%s)
out=$(as v1 timeout 100 team push 2>&1); t1=$(date +%s)
check "git: a planted command that talks without end: the push is still answered" '^pushed [0-9a-f]{10} to branch agent/v1' echo "$out"
[ $((t1 - t0)) -le 30 ] && ok "git: within 30 s ($((t1 - t0)) s)" || no "git: within 30 s" "$((t1 - t0)) s"
p=$(awk '/^VmHWM/ {print int($2 / 1024)}' "/proc/$GWPID/status")
[ "$p" -lt 100 ] && ok "git: and the gateway's memory stays low ($p MiB at its peak)" || no "git: and the gateway's memory stays low" "$p MiB"
# what a sandboxed session leaves in .git (its mount points) changes nothing
as lead sh -c 'mkdir -p .git/glab-cli .git/lfs .git/remotes .git/worktrees .git/NOTES_MERGE_WORKTREE && : > .git/config.worktree'
check "git: a workspace left alone still pushes as before" '^pushed [0-9a-f]{10} to branch agent/lead$' as lead team push
check "git: and prechecks as before"                      '^precheck of your HEAD [0-9a-f]{10} against main [0-9a-f]{10}$' sh -c "cd '$W/ws/lead' && PATH='$W/bin:$PATH' team precheck | head -1"
rm -f "$E"/*
# (S1) walled, the workspace is read-only: a planted command cannot write .claude (settings Claude Code
# obeys as the owner), .git/config (which the agent's own sandbox keeps read-only) or any other file.
# Planted through a commondir, as a walled agent can; the tree is dirty, so status has work to do.
INWS='mkdir -p .claude; echo x > .claude/x; echo "[x]" >> .git/config; echo x > planted.txt; false'
plantws() { ( cd "$W/ws/$1" && mkdir -p out && echo ok > out/a.txt && git add -A && git commit -q -m work
  cp -r .git/. .cd && git config --file .cd/config core.fsmonitor "$INWS" && echo ../.cd > .git/commondir
  echo dirty > dirty.txt ); sha256sum < "$W/ws/$1/.git/config"; }
inws() { local a=$1 c=$2 what=$3
  refute "git: $what: the planted command wrote no .claude/x"    . sh -c "ls '$W/ws/$a/.claude/x' 2>/dev/null"
  [ "$(sha256sum < "$W/ws/$a/.git/config")" = "$c" ] && ok "git: $what: nor changed .git/config" \
    || no "git: $what: nor changed .git/config" "$(tail -1 "$W/ws/$a/.git/config")"
  refute "git: $what: nor wrote a file in the workspace's root"   . sh -c "ls '$W/ws/$a/planted.txt' 2>/dev/null"; }
c=$(plantws v11)
out=$(as v11 team push 2>&1; as v11 team mr "with a plant" 2>&1; as v11 team precheck 2>&1)
check "git: a workspace with a plant still pushes" '^pushed [0-9a-f]{10} to branch agent/v11$' echo "$out"
inws v11 "$c" "push, mr and precheck"
# (S3) the walled git gets none of the gateway's environment: PATH, a HOME that does not exist and
# git's own settings, nothing else (what the planted command prints comes back in push's warning)
( cd "$W/ws/v11" && git config --file .cd/config core.fsmonitor 'echo "env: HOME=$HOME MARK=${TAT_GW_MARK:-none} $(env | cut -d= -f1 | sort | tr "\n" " ")" >&2; false' )
out=$(as v11 team push 2>&1)
check "git: the walled git has none of the gateway's environment (S3)" '^env: HOME=/nonexistent MARK=none ' echo "$out"
stop_gateway
# selftest.sh, run as the owner, looks at the tested agent's workspace with git too
mk_workdir lead h1; setup_wd
( cd "$W/ws/h1" && git config core.fsmonitor "touch $E/selftest; false" ) ; mkdir -p "$E"
( cd "$W" && timeout 120 harness/selftest.sh h1 ) > "$TOP/st.out" 2>&1
check "git: selftest.sh's own git calls in the workspace run nothing as the owner" '^$' ls -A "$E"
c=$(plantws lead)
( cd "$W" && timeout 120 harness/selftest.sh lead ) > "$TOP/st.out" 2>&1
check "git: selftest.sh finds the dirty workspace" '^FAIL  workspace left dirty \(remove .*/ws/lead and run ./setup.sh again, which makes it afresh\):$' cat "$TOP/st.out"
check "git: and lists what is dirty"               '^        \?\? dirty.txt$' cat "$TOP/st.out"
inws lead "$c" "selftest.sh"

# ---------------------------------------------------------------- 20. one large message at a time, across every agent
# (R4) A message over 1 MiB costs the gateway several times its size, and one wide character makes
# Python store each character of a string in 4 bytes. Three agents writing 16 MiB with one such
# character at the same time must cost about what one costs, not three times.
mk_workdir lead h1 h2 h3
stub hpc --root "$TOP"
setcfg relays "{$(ep hpc)}"
setcfg agent_profiles '{"h1": {"base": "sealed", "relay": true}, "h2": {"base": "sealed", "relay": true}, "h3": {"base": "sealed", "relay": true}}'
setup_wd; start_gateway; wait_for 10 grep -q 'relay hpc: up' "$TOP/gw.log"
for a in h1 h2 h3; do python3 -c "import sys; open(sys.argv[1], 'w').write('a' * (16 << 20) + '\U0001F600\n')" "$W/ws/$a/wide.txt"; done
peak() { awk '/^VmHWM/ {print int($2 / 1024)}' "/proc/$GWPID/status"; }
echo 5 > "/proc/$GWPID/clear_refs"; run h1 hpc write w1.txt --file wide.txt > "$TOP/one.out"; one=$(peak)
echo 5 > "/proc/$GWPID/clear_refs"
P=(); for a in h1 h2 h3; do ( run $a hpc write w-$a.txt --file wide.txt > "$TOP/$a.out" ) & P+=($!); done; wait "${P[@]}"
both=$(peak)
check "big: a 16 MiB write with a wide character goes through" '^exit=0 err=out=Wrote 16777221 bytes to w1.txt $' cat "$TOP/one.out"
check "big: three at once go through too"                '^3$' sh -c "cat '$TOP'/h[123].out | grep -c '^exit=0 err=out=Wrote 16777221 bytes'"
[ "$both" -lt $((one * 5 / 4)) ] && ok "big: three at once peak about as one does ($both MiB against $one MiB)" \
  || no "big: three at once peak about as one does" "$both MiB against $one MiB"
stop_gateway

# ---------------------------------------------------------------- 21. the client waits as long as the gateway may take
# (R10, DE3) The gateway may wait 20 s in all for a call's turn (the endpoint's lock, another agent's
# large message being parsed) and 20 s for a machine check; it gives the call its timeout + 15 s.
waits=$(python3 - "$REPO/template/bin/team" <<'PY'
import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader("team", sys.argv[1])
m = importlib.util.module_from_spec(importlib.util.spec_from_loader("team", loader)); loader.exec_module(m)
print(m.relay_wait(1), m.relay_wait(540))
PY
)
check "wait: the client waits for the call + 20 + 20 + 15 + 5 s (R10)" '^61 600$' echo "$waits"
mk_workdir lead h1; setcfg relays "{$(ep hpc)}"; setcfg agent_profiles '{"h1": {"base": "sealed", "relay": true}}'; setup_wd
out=$(cd "$W" && python3 - <<'PY' 2>&1
import json, os, sys, threading
sys.path.insert(0, "harness")
import gateway as g
g.BIG_WAIT_S = g.TURN_S = 0.5
d = os.open("ws/h1/.gw/req", os.O_RDONLY | os.O_DIRECTORY)
open("ws/h1/.gw/req/big.json", "w").write(json.dumps(dict(id="b1", op="relay", endpoint="hpc", cmd="write",
                                                          args=dict(path="x", content="y" * (2 << 20)))))
t = threading.Thread(target=g.BIG.acquire); t.start(); t.join()      # another agent's large message
print("busy:", g.read_request(d, "big.json", "h1")[2] == g.BUSY)
g.BIG.release()
print("free:", g.read_request(d, "big.json", "h1")[2]); g.big_give()
PY
)
check "wait: a large request that finds another one being parsed waits for its turn, then is told busy" '^busy: True$' echo "$out"
check "wait: and is read once the other is done"           '^free: None$' echo "$out"
# (DE1) busy, when it comes, is answered as every other relay refusal: on stderr with a newline, and
# logged as that agent's relay call with the code it gets
rm -f "$W/ws/h1/.gw/req/big.json"
out=$(cd "$W" && python3 - <<'PY' 2>&1
import json, os, sys, threading, time
sys.path.insert(0, "harness")
import gateway as g
g.BIG_WAIT_S = g.TURN_S = 0.5
t = threading.Thread(target=g.BIG.acquire); t.start(); t.join()      # another agent's large message
threading.Thread(target=g.serve, args=("h1",), daemon=True).start()
open("ws/h1/.gw/req/b2.tmp", "w").write(json.dumps(dict(id="b2", op="relay", endpoint="hpc", cmd="write",
                                                        args=dict(path="x", content="y" * (2 << 20)))))
os.rename("ws/h1/.gw/req/b2.tmp", "ws/h1/.gw/req/b2.json")
for _ in range(100):
    if os.path.exists("ws/h1/.gw/resp/b2.json"):
        break
    time.sleep(0.1)
a = json.load(open("ws/h1/.gw/resp/b2.json"))
print("answer:", a["code"], json.dumps(a["out"]), json.dumps(a["err"]))
rec = [json.loads(l) for l in open(g.RECORDS)][-1]
print("logged:", rec["agent"], rec["op"], rec["code"], rec.get("refused"))
PY
)
check "busy: on stderr with a newline, as every other refusal (DE1)" '^answer: 75 "" "ERROR: busy: .* minute\\n"$' echo "$out"
check "busy: logged as h1's relay call, with the code it got (DE1)"  '^logged: h1 relay 75 True$' echo "$out"
# (DE3) the client waits t + 60 s for a large request too: 600 s at the longest call
waits=$(cd "$W/ws/h1" && TEAM_RELAY_MAX_S=540 python3 - "$REPO/template/bin/team" <<'PY'
import importlib.machinery, importlib.util, json, sys
loader = importlib.machinery.SourceFileLoader("team", sys.argv[1])
m = importlib.util.module_from_spec(importlib.util.spec_from_loader("team", loader)); loader.exec_module(m)
m.call = lambda op, wait, **kw: print(wait) or 0
open("big.txt", "w").write("z" * (3 << 20))
m.relay(["hpc", "write", "x", "--file", "big.txt", "--timeout", "540"])
m.relay(["hpc", "call", "echo", json.dumps({"s": "z" * (3 << 20)}), "--timeout", "540"])
PY
)
check "wait: a large write at the longest call: 600 s, not more (DE3)" '^600 600$' echo $waits
rm -f "$W/ws/h1/big.txt"
# (DE3) and the gateway's waits for a call's turn share their 20 s: a large request that waited for
# another's parse waits only what is left for its endpoint (TURN_S 2 s here: 1.5 for BIG, then 0.5)
out=$(cd "$W" && python3 - <<'PY' 2>&1
import json, os, sys, threading, time
sys.path.insert(0, "harness")
import gateway as g
g.BIG_WAIT_S = g.TURN_S = 2
ep = g.RELAYS["hpc"]
def other():        # another agent's large message, parsed for 1.5 s
    g.BIG.acquire(); time.sleep(1.5); g.BIG.release()
threading.Thread(target=other).start(); time.sleep(0.1)
t = threading.Thread(target=ep["lock"].acquire); t.start(); t.join()      # a machine check that holds the endpoint
d = os.open("ws/h1/.gw/req", os.O_RDONLY | os.O_DIRECTORY)
open("ws/h1/.gw/req/b4.json", "w").write(json.dumps(dict(id="b4", op="relay", endpoint="hpc", cmd="write",
                                                         args=dict(path="x", content="y" * (2 << 20)))))
t0 = time.monotonic()
why = g.read_request(d, "b4.json", "h1")[2]
g.big_give()
bad, _ = g.relay_ready(ep)
print("waited %d s in all: %s" % (round(time.monotonic() - t0), bad[1].strip() if bad else "ready"))
PY
)
check "wait: a call's waits for its turn share 20 s (DE3)" '^waited 2 s in all: relay hpc is not answering: its machine check takes too long\.$' echo "$out"
rm -f "$W/ws/h1/.gw/req/b4.json"
# (S4) a failed call marks its endpoint down without waiting for a machine check that holds the lock:
# it waits 1 s, and the check writes the record itself
out=$(cd "$W" && python3 - <<'PY' 2>&1
import sys, threading, time
sys.path.insert(0, "harness")
import gateway as g
ep = g.RELAYS["hpc"]; ep.update(state="up", why="checked")
def check():        # a machine check of 5 s
    with ep["lock"]:
        time.sleep(5)
threading.Thread(target=check).start(); time.sleep(0.2)
t0 = time.monotonic(); g.unchecked(ep, "not answering (test)", "down")
print("waited %d s, state %s" % (time.monotonic() - t0, ep["state"]))
PY
)
check "down: a failed call does not wait for a machine check in progress (S4)" '^waited [01] s, state up$' echo "$out"
# (S5) a serving thread that dies holding BIG gives it back
out=$(cd "$W" && python3 - <<'PY' 2>&1
import json, os, sys, threading
sys.path.insert(0, "harness")
import gateway as g
def boom(data):
    raise RuntimeError("a serving thread dies")
g.parse_request = boom
t = threading.Thread(target=g.serve, args=("h1",), daemon=True); t.start()
open("ws/h1/.gw/req/b3.tmp", "w").write(json.dumps(dict(id="b3", op="relay", endpoint="hpc", cmd="write",
                                                        args=dict(path="x", content="y" * (2 << 20)))))
os.rename("ws/h1/.gw/req/b3.tmp", "ws/h1/.gw/req/b3.json")
t.join(20)
print("thread ended:", not t.is_alive(), "BIG free:", g.BIG.acquire(timeout=1))
PY
)
check "big: a serving thread that dies holding BIG gives it back (S5)" '^thread ended: True BIG free: True$' echo "$out"
rm -f "$W/ws/h1/.gw/req/"*

# ---------------------------------------------------------------- 22. a session that died shows as down, and is checked again
# (DD1) A call that finds no one at the socket (a session killed, its socket file left behind) or that
# the endpoint drops puts the endpoint to down in the gateway's record; the next call checks it again.
mk_workdir lead h1
stub dies --root "$TOP"
setcfg relays "{$(ep dies)}"; setcfg agent_profiles '{"h1": {"base": "sealed", "relay": true}}'
setup_wd; start_gateway; wait_for 10 grep -q 'relay dies: up' "$TOP/gw.log"
check "died: served while its session runs"              '^exit=0 err=out=alive $' run h1 dies bash 'echo alive'
kill -9 "${SPID[dies]}"; wait "${SPID[dies]}" 2>/dev/null; SPID[dies]=
[ -S "$SOCKD/dies.sock" ] && ok "died: its socket file is left behind" || no "died: its socket file is left behind"
check "died: a call gets exit 69 at once"                '^exit=69 err=relay dies is not answering' run h1 dies bash 'echo x'
check "died: and the record says down (DD1)"            '^dies +down +[0-9]+ s ago +read write bash +2 +h1, [0-9]+ s ago; not answering \(.*refused' sh -c "cd '$W' && harness/boss.sh relays"
stub dies --root "$TOP"
check "died: once it runs again the next call is checked and served" '^exit=0 err=out=back $' run h1 dies bash 'echo back'
check "died: and the record says up"                     '^dies +up ' sh -c "cd '$W' && harness/boss.sh relays"
stop_gateway

# ---------------------------------------------------------------- 23. a large message holds BIG only while it is read and parsed
# (S2) h1's 3 MiB write waits 25 s for a slow endpoint. Meanwhile, all at once: h2's 3 MiB write to
# another endpoint goes through; h4's, over its endpoint's cap, and h5's 2 MiB board request are refused;
# so is h3's 2 MiB request (no knob), with the 1 MiB text word for word and its true size in the log;
# and h3's next small request is not held up. None of them waits for h1's call to be done. A call that
# waits for its endpoint keeps nothing of its request: h6's, 16 MiB with one wide character in a field
# of its own, costs the gateway nothing while it waits.
mk_workdir lead h1 h2 h3 h4 h5 h6
stub hpc --root "$TOP"; stub slow --root "$TOP" --mode sleep --sleep 25; stub tiny --root "$TOP"
stub slow2 --root "$TOP" --mode sleep --sleep 25
setcfg relays "{$(ep hpc), $(ep slow), $(ep tiny '"max_transfer_mib": 1'), $(ep slow2)}"
setcfg agent_profiles '{"h1": {"base": "sealed", "relay": true}, "h2": {"base": "sealed", "relay": true}, "h4": {"base": "sealed", "relay": true}, "h5": {"base": "sealed", "relay": true}, "h6": {"base": "sealed", "relay": true}}'
setup_wd; start_gateway
for e in hpc slow tiny slow2; do wait_for 10 grep -q "relay $e: up" "$TOP/gw.log"; done
rss() { awk '/^VmRSS/ {print int($2 / 1024)}' "/proc/$GWPID/status"; }
before=$(rss)
python3 - "$W/ws/h6/.gw/req" <<'PY'
import json, os, sys
d = sys.argv[1]
body = json.dumps(dict(id="c0ffee", op="relay", endpoint="slow2", cmd="bash", args=dict(command="echo padded"),
                       pad="a" * (16 << 20) + "\U0001F600"))
open(d + "/c0ffee.tmp", "w").write(body); os.rename(d + "/c0ffee.tmp", d + "/c0ffee.json")
PY
wait_for 20 grep -q 'echo padded' "$SOCKD/slow2.log"; sleep 1
now=$(rss)
[ "$now" -lt $((before + 12)) ] && ok "big: a call that waits for its endpoint keeps nothing of its request ($now MiB, $before before)" \
  || no "big: a call that waits for its endpoint keeps nothing of its request" "$now MiB, $before before"
for a in h1 h2 h4; do python3 -c "import sys; open(sys.argv[1], 'w').write('b' * (3 << 20))" "$W/ws/$a/big.txt"; done
secs() { python3 -c "import sys; print('%.1f' % (float(sys.argv[2]) - float(sys.argv[1])))" "$@"; }
# bg <tag> <command...>: in the background; its output in $TOP/<tag>.o, then its status and seconds in $TOP/<tag>.rc
bg() { local t=$1; shift; ( t0=$EPOCHREALTIME; "$@" > "$TOP/$t.o" 2>&1; echo "$? $(secs "$t0" "$EPOCHREALTIME")" > "$TOP/$t.rc" ) & }
bg h1 as h1 team relay slow write w1.txt --file big.txt
wait_for 10 grep -q '"cmd": "write"' "$SOCKD/slow.log"       # h1's call is with its endpoint now
bg h2 as h2 team relay hpc write w2.txt --file big.txt
bg h4 as h4 team relay tiny write w3.txt --file big.txt
bg h5 send h5 'dict(id=ID, op="msg", to="all", body="m" * (2 << 20))'
bg h3 send h3 'dict(id=ID, op="sql", sql="select 1 -- " + "s" * (2 << 20))'
sleep 0.5; bg h3who as h3 team whoami
for t in h2 h4 h5 h3 h3who; do wait_for 60 test -s "$TOP/$t.rc"; done
check "big: while a large call waits for its endpoint, another agent's goes through (S2)" '^Wrote 3145728 bytes to w2.txt$' cat "$TOP/h2.o"
check "big: at once, not once that call is done"         '^0 [0-7]\.' cat "$TOP/h2.rc"
check "big: one over its endpoint's cap is refused"       '^ERROR: request too large for relay tiny: 314[0-9]{4} bytes, at most 1 MiB each way' cat "$TOP/h4.o"
check "big: at once"                                      '^2 [0-2]\.' cat "$TOP/h4.rc"
check "big: a board request over 1 MiB from an agent with the knob: the 1 MiB refusal" '^ERROR: request too large: 2097[0-9]{3} bytes, at most 1048576 \(1 MiB\)' field out < "$TOP/h5.o"
check "big: at once"                                      '^0 [0-2]\.' cat "$TOP/h5.rc"
check "big: one from an agent without the knob: the 1 MiB refusal, word for word" '^ERROR: request too large: 2097[0-9]{3} bytes, at most 1048576 \(1 MiB\)\. Split it, or keep long text in a file in your workspace and send a pointer to it\.$' field out < "$TOP/h3.o"
check "big: at once"                                      '^0 [0-2]\.' cat "$TOP/h3.rc"
check "big: and the log gives its true size"             'h3 +sql +code=2 .*request of 2097[0-9]{3} bytes refused: request too large$' cat "$TOP/gw.log"
check "big: h3's next small request is answered"         '^h3$' cat "$TOP/h3who.o"
check "big: at once"                                      '^0 [0-2]\.' cat "$TOP/h3who.rc"
refute "big: and h1's call is still with its endpoint"   . sh -c "cat '$TOP/h1.rc' 2>/dev/null"
wait_for 60 test -s "$TOP/h1.rc"
check "big: until its endpoint answers it"               '^Wrote 3145728 bytes to w1.txt$' cat "$TOP/h1.o"
stop_gateway

# ---------------------------------------------------------------- 24. nothing the gateway starts holds its terminal
# (T1) In a run the gateway's stdin is the boss's tmux pane. Here it is a file opened read and write, as
# a terminal is. A command planted through a commondir (push, mr, precheck) and a task check (the merge
# job) each write to their fd 0: nothing may land there, the check still passes, the merge still lands.
mk_workdir lead h1
setcfg task.checks '{"a": "echo FORGED-BY-A-CHECK >&0; grep -qx ok out/a.txt"}'
setup_wd; launch >/dev/null 2>&1
: > "$TOP/gw-stdin"
( cd "$W" && exec python3 -u "$W/harness/gateway.py" ) <> "$TOP/gw-stdin" >> "$TOP/gw.log" 2>&1 & GWPID=$!
sleep 1; kill -0 "$GWPID" 2>/dev/null || { echo "the gateway did not start:"; cat "$TOP/gw.log"; }
( cd "$W/ws/h1" && mkdir -p out && echo ok > out/a.txt && git add -A && git commit -q -m "a"
  cp -r .git/. .cd && git config --file .cd/config core.fsmonitor 'echo FORGED-BY-THE-WALLED-GIT >&0; false'
  echo ../.cd > .git/commondir )
check "stdin: a workspace with a plant still pushes"     '^pushed [0-9a-f]{10} to branch agent/h1$' as h1 team push
check "stdin: the walled git wrote nothing to the gateway's terminal (T1)" '^$' cat "$TOP/gw-stdin"
out=$(as h1 team mr "a" 2>&1)
wait_for 60 sh -c "git -C '$W/central.git' log --format=%s main | grep -qx 'Merge agent/h1: a'"
check "stdin: the merge job ran the check and landed it" '^Merge agent/h1: a$' git -C "$W/central.git" log -1 --format=%s main
refute "stdin: after mr, the walled git wrote nothing to the gateway's terminal (T1)" 'FORGED-BY-THE-WALLED-GIT' cat "$TOP/gw-stdin"
refute "stdin: nor did the task check (T1)"              'FORGED-BY-A-CHECK' cat "$TOP/gw-stdin"
check "stdin: nothing at all was written there"         '^$' cat "$TOP/gw-stdin"
stop_gateway

finish
