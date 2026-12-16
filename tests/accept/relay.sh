#!/bin/bash
# Acceptance: team relay  (the design "Team relay design", its list under "Tests and proof", numbered as there)
# An agent whose profile has the relay knob sends one request through the gateway to an endpoint: a
# process listening on a Unix socket that takes one JSON line and returns one. The endpoints here are
# stubs (tests/stubs/relay_endpoint.py) that run what they are asked in a folder of this machine.
# Every expectation comes from the design or from the campaign's SPEC.md: its RULING lines, and the two
# later rulings on write (the path printed and logged is the one the agent asked for; the size, the
# sha256 and "Wrote N bytes" count the UTF-8 bytes the gateway forwards).
. "$(dirname "$0")/../lib.sh"
# These checks were written when an agent given no profile was sealed. Since the default profile has
# the relay knob whenever "relays" names an endpoint, each work directory here starts from a sealed
# team default, so that an agent without a profile of its own still has no knob.
eval "$(declare -f mk_workdir | sed '1s/mk_workdir/mk_workdir_open/')"
mk_workdir() { mk_workdir_open "$@"; setcfg profile '"sealed"'; }
HERE=$(cd "$(dirname "$0")" && pwd)
STUB=$REPO/tests/stubs/relay_endpoint.py
SOCKD=$(mktemp -d /tmp/tatra.XXXXXX)      # a Unix socket's path holds at most 107 bytes: a short folder
declare -A SPID; BG=()
eval "$(declare -f cleanup | sed '1s/cleanup/lib_cleanup/')"
cleanup() { local p; for p in "${SPID[@]}" "${BG[@]}"; do kill "$p" 2>/dev/null; done; rm -rf "$SOCKD"; lib_cleanup; }
trap cleanup EXIT

# 13. the earlier suites nearest to this change, started now so that they run beside the checks below
for t in nobridge profiles unwalled msg; do
  ( cd "$REPO" && timeout 100 bash "tests/accept/$t.sh" > "$SOCKD/$t.log" 2>&1; echo $? > "$SOCKD/$t.rc" ) & BG+=($!)
done

# stub <name> [options]: a stub endpoint on $SOCKD/<name>.sock; each request it gets goes to $SOCKD/<name>.log
stub() { local n=$1; shift
  python3 "$STUB" "$SOCKD/$n.sock" --log "$SOCKD/$n.log" --ttl 300 "$@" > "$SOCKD/$n.out" 2>&1 & SPID[$n]=$!; }
up() { local n; for n in "$@"; do wait_for 10 test -S "$SOCKD/$n.sock" || no "the stub endpoint $n starts" "$(cat "$SOCKD/$n.out")"; done; }
ep() { echo "\"$1\": {\"socket\": \"$SOCKD/$1.sock\"${2:+, $2}}"; }
# asked <endpoint>: the requests it got from agents (the gateway's machine check is a bash command naming machine-id)
asked() { grep -v machine-id "$SOCKD/$1.log" 2>/dev/null; }
# wire <endpoint> <text>: the last agent request it got holding text: its keys, its cmd, its args
wire() { asked "$1" | python3 -c '
import json, sys
rs = [r for r in map(json.loads, sys.stdin) if sys.argv[1] in json.dumps(r)]
r = rs[-1] if rs else {}
print(json.dumps(sorted(r)), r.get("cmd"), json.dumps(r.get("args"), sort_keys=True))' "$2"; }
# rr <agent> <team relay args>: run it in that workspace; stdout in $O, stderr in $E, exit status in RC, seconds in SECS
rr() { local a=$1 t0=$EPOCHREALTIME; shift
  ( cd "$W/ws/$a" && PATH="$W/bin:$PATH" timeout 200 team relay "$@" ) < "${RIN:-/dev/null}" > "$O" 2> "$E"; RC=$?
  SECS=$(awk "BEGIN { printf \"%.1f\", $EPOCHREALTIME - $t0 }"); }
both() { cat "$O" "$E"; }
is() { [ "$2" = "$3" ] && ok "$1" || no "$1" "wanted: $2
got:    $3$(echo; head -c 600 "$O" "$E" 2>/dev/null)"; }
# exact <label> <file> <bytes, with \n>: the file holds exactly these bytes
exact() { local want got; want=$(printf '%b' "$3"; echo .); got=$(cat "$2"; echo .)
  [ "$got" = "$want" ] && ok "$1" || no "$1" "wanted: $(printf %q "${want%.}")
got:    $(printf %q "${got%.}")"; }
# says <label> <line>: stdout or stderr holds exactly this line (the design gives the text, not the stream)
says() { grep -qxF -- "$2" "$O" "$E" && ok "$1" || no "$1" "wanted the line: $2
got: $(both | head -c 600)"; }
# lastlog <agent>: how many relay calls records/gateway.jsonl holds from that agent, and the last one's code
lastlog() { python3 -c '
import json, sys
rs = [r for r in map(json.loads, open(sys.argv[1])) if r.get("op") == "relay" and r.get("agent") == sys.argv[2]]
print(len(rs), "code=%s" % (rs[-1].get("code") if rs else "-"))' "$W/records/gateway.jsonl" "$1"; }

# ---------------------------------------------------------------------------------------------------
# One run with the endpoints the checks need. lead, h1, h3 and h4 have the knob ({"base": "sealed",
# "relay": true} is the design's own sample); h2 has none.
mk_workdir lead h1 h2 h3 h4
O=$TOP/o; E=$TOP/e; REMOTE=$TOP/remote; mkdir -p "$REMOTE/runs" "$REMOTE/sub"
stub hpc --root "$REMOTE"; stub lab --root "$REMOTE"
stub slow --mode sleep --sleep 60; stub drip --mode drip         # 6: one never answers, one never ends its line
stub self --machine same; stub mixed --machine mixed            # 7: this machine's id, alone or after another's
stub noid --machine none; stub stale                            # 7: no id at all; 5: a session that died
stub big --root "$REMOTE"; stub small --root "$REMOTE"          # 8: caps of 2 and 1 MiB
stub huge --mode huge --size $((2 << 20))                       # 8: an answer of 2 MiB, over its cap of 1 MiB
up hpc lab slow drip self mixed noid stale big small huge
kill -9 "${SPID[stale]}"; wait "${SPID[stale]}" 2>/dev/null     # its socket file stays, with nobody listening
# "dead" has no socket at all; "late" has none until the gateway is up
setcfg relays "{$(ep hpc '"about": "login node; paths are relative to the project root", "ops": ["read", "write", "bash", "echo"], "timeout_s": 300'),
  $(ep lab '"about": "logs only", "ops": ["read"]'), $(ep slow '"timeout_s": 1'), $(ep drip '"timeout_s": 540'),
  $(ep self), $(ep mixed), $(ep noid), $(ep stale), $(ep dead), $(ep late),
  $(ep big '"max_transfer_mib": 2'), $(ep small '"max_transfer_mib": 1'), $(ep huge '"max_transfer_mib": 1')}"
setcfg agent_profiles '{"lead": {"base": "sealed", "relay": true}, "h1": {"base": "sealed", "relay": true}, "h3": {"relay": true}, "h4": {"relay": true}}'
setup_wd && ok "setup.sh accepts the knob with the sandbox on, and endpoints" || no "setup.sh accepts the knob with the sandbox on, and endpoints"
launched=$(launch 2>&1)
before_gw=$(grep -c machine-id "$SOCKD/self.log" 2>/dev/null)
start_gateway
# 6. two calls that the gateway must cut off, run beside the rest (h3 and h4 wait for nothing else):
# slow is capped at its timeout_s of 1 s, drip asked for --timeout 1; either way 1 + 15 = 16 s
bgcall() { local a=$1 f=$2 t0=$EPOCHREALTIME; shift 2
  ( cd "$W/ws/$a" && PATH="$W/bin:$PATH" timeout 60 team relay "$@" ) < /dev/null > "$f.o" 2> "$f.e"
  echo "$? $(awk "BEGIN { printf \"%.1f\", $EPOCHREALTIME - $t0 }") $EPOCHREALTIME" > "$f.rc"; }
bgcall h3 "$TOP/slow" slow bash 'echo slow-done' & CALLS=($!)
bgcall h4 "$TOP/drip" drip bash 'echo drip-done' --timeout 1 & CALLS+=($!)
# decision 5, one relay call at a time per agent: a second call from h3 waits for the first to end
wait_for 10 sh -c "grep -v machine-id '$SOCKD/slow.log' | grep -q slow-done"
bgcall h3 "$TOP/second" hpc bash 'echo second-done' & CALLS+=($!); BG+=("${CALLS[@]}")
printf 'step 400  loss 0.412\nstep 500  loss 0.398\nstep 600  loss 0.377\n' > "$REMOTE/runs/out.log"

# 1. An agent with the knob gets stdout, stderr and the remote exit status
rr h1
check "team relay with no arguments lists the endpoints" '^relay endpoints you may use:$' cat "$O"
check "each with its about line" '^  hpc +login node; paths are relative to the project root' cat "$O"
check "every endpoint of the run" '^  lab +logs only' cat "$O"
rr h1 hpc bash 'echo out; echo err >&2; exit 3'
is "bash: the remote exit status is passed through (3)" 3 "$RC"
exact "bash: stdout is the remote stdout as it is" "$O" 'out\n'
exact "bash: stderr is a [stderr] block, then [exit code: 3]" "$E" '[stderr]\nerr\n[exit code: 3]\n'
rr h1 hpc bash 'echo hi'
is "bash: a command that succeeds gives exit 0" 0 "$RC"
exact "and its stdout" "$O" 'hi\n'
exact "and nothing on stderr" "$E" ''
awk "BEGIN { exit !($SECS < 5) }" && ok "other agents' calls go on while h3 and h4 wait on theirs ($SECS s)" \
  || no "other agents' calls go on while h3 and h4 wait on theirs" "$SECS s"
check "the gateway window: one line for the call" 'h1 +relay +code=0 +[0-9]+ms +hpc bash: echo hi$' cat "$TOP/gw.log"
check "the endpoint got one line of id, cmd and args, with the default timeout of 100 s" \
  '^\["args", "cmd", "id"\] bash \{"command": "echo hi", "timeout": 100\}$' wire hpc 'echo hi'
rr h1 hpc bash false
is "bash false: exit 1, the remote one" 1 "$RC"
exact "and [exit code: 1] on stderr" "$E" '[exit code: 1]\n'
rr h1 hpc bash 'sleep 4' --timeout 1
is "a remote timeout (exit_code -1) is exit 124" 124 "$RC"
rr h1 hpc bash 'echo capped' --timeout 999
check "--timeout is capped by the endpoint's timeout_s" '"timeout": 300\}$' wire hpc 'echo capped'
rr h1 hpc bash 'seq 1000 1100' --max-output 10
check "--max-output is sent as the endpoint's max_output" '"max_output": 10' wire hpc 'seq 1000 1100'
refute "and the output is cut there" '^1100$' cat "$O"
rr h1 hpc bash pwd --cwd sub
check "--cwd: the command runs in that folder there" '/sub$' cat "$O"
check "--cwd is sent as the endpoint's cwd argument" '"cwd": "sub"' wire hpc '"pwd"'
rr h1 hpc read runs/out.log --limit 2
is "read: exit 0" 0 "$RC"
check "read numbers its lines (1)" '^ +1\s+step 400  loss 0\.412$' cat "$O"
check "read numbers its lines (2)" '^ +2\s+step 500  loss 0\.398$' cat "$O"
refute "--limit 2 shows two lines" 'step 600' cat "$O"
rr h1 hpc read runs/out.log --offset 1 --limit 1
check "--offset 1 starts at the second line, numbered 2" '^ +2\s+step 500' cat "$O"
refute "and shows only that one" 'step [46]00' cat "$O"
rr h1 hpc read runs/out.log --raw
cmp -s "$O" "$REMOTE/runs/out.log" && ok "read --raw prints the file as it is" || no "read --raw prints the file as it is" "$(cat -A "$O")"
seq 1 2500 | sed 's/^/row /' > "$REMOTE/runs/long.log"
rr h1 hpc read runs/long.log
is "read with no --limit prints 2,000 numbered lines" "2000 last: row 2000" \
  "$(grep -cE '^ +[0-9]+\s+row [0-9]+$' "$O") last: $(grep -E '^ +[0-9]+\s+row [0-9]+$' "$O" | tail -1 | sed -E 's/^ +[0-9]+\s+//')"
rr h1 hpc read runs/nosuch.log
is "an endpoint's failure (ok false) is exit 1" 1 "$RC"
check "and its error is shown" 'nosuch\.log' both
rr h1 hpc status
is "status: exit 0 while the session answers" 0 "$RC"
check "status says the session is active" -i 'session is active' cat "$O"
check "status: the gateway sends bash echo ok" '^\["args", "cmd", "id"\] bash \{"command": "echo ok"' wire hpc '"echo ok"'
rr h1 hpc call echo '{"x": [1, 2], "y": "zed"}'
is "call: exit 0 for a command the endpoint's ops lists" 0 "$RC"
check "call: the command and its JSON are sent as they are" '^\["args", "cmd", "id"\] echo \{"x": \[1, 2\], "y": "zed"\}$' wire hpc '"cmd": "echo"'
check "call: what the endpoint answered is printed" '"zed"' cat "$O"

# 2. An agent without the knob is refused, and the refusal is logged
n0=$(lastlog h2); n0=${n0%% *}
rr h2 hpc bash 'echo nokn'
is "no knob: exit 2" 2 "$RC"
says "no knob: the agreed message" 'REFUSED: your profile has no relay knob; ask the boss.'
n1=$(lastlog h2)
is "the refusal is logged under h2 with code 2" "$((n0 + 1)) code=2" "$n1"
is "and the endpoint never got it" 0 "$(asked hpc | grep -c nokn)"
# The sender is the request folder, as for every op: a request file in h2's spool (the agreed wire format)
# that claims to come from h1 is still h2's
id=$(python3 -c 'import uuid; print(uuid.uuid4().hex)'); q=$W/ws/h2/.gw
echo "{\"id\": \"$id\", \"op\": \"relay\", \"agent\": \"h1\", \"sender\": \"h1\", \"endpoint\": \"hpc\", \"cmd\": \"bash\", \"args\": {\"command\": \"echo forged\"}}" > "$q/req/$id.tmp"
mv "$q/req/$id.tmp" "$q/req/$id.json"
wait_for 10 test -e "$q/resp/$id.json"
check "a request in h2's spool that names h1 is refused as h2's" '"code": 2' cat "$q/resp/$id.json"
rm -f "$q/resp/$id.json"
is "logged under h2" "$((n0 + 2)) code=2" "$(lastlog h2)"
is "and never sent" 0 "$(asked hpc | grep -c forged)"
rr h2 nosuch bash 'echo x'
says "the knob is checked before the endpoint (six checks, in order)" 'REFUSED: your profile has no relay knob; ask the boss.'

# 3. An unknown endpoint and a disallowed operation are refused
rr h1 nosuch bash 'echo unk'
is "an unknown endpoint: exit 2" 2 "$RC"
check "and REFUSED" '^REFUSED' both
rr h1 lab bash 'echo dis'
is "an operation the endpoint's ops do not list: exit 2" 2 "$RC"
says "with the agreed message" 'REFUSED: lab only allows read.'
echo 'x' > "$W/ws/h1/w.txt"
rr h1 lab write runs/w.txt --file w.txt
is "write to a read-only endpoint: exit 2" 2 "$RC"
says "same message" 'REFUSED: lab only allows read.'
rr h1 lab call bash '{"command": "echo dis"}'
is "call cannot reach a command ops do not list: exit 2" 2 "$RC"
says "same message" 'REFUSED: lab only allows read.'
rr h1 hpc call frob '{}'
is "call with a command that is in no endpoint's ops: exit 2" 2 "$RC"
is "the read-only endpoint got none of them" 0 "$(asked lab | grep -cE 'dis|"write"')"
is "nor did the other get frob" 0 "$(asked hpc | grep -c frob)"
# the gateway's check 4: arguments of the right types
rr h1 hpc call bash '{"command": 7}'
is "call bash with a command that is not text: exit 2" 2 "$RC"
is "and it is not sent" 0 "$(asked hpc | grep -c '"command": 7')"
rr h1 lab call bash '{"command": 7}'
says "the operation is checked before the arguments" 'REFUSED: lab only allows read.'
rr h1 lab read runs/out.log --limit 1
is "the read-only endpoint still serves read" 0 "$RC"

# 4. A pause, time up, a stall and a removed agent are refused; a completed run still answers
echo "{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$W/harness/gateway.py\"},\"cwd\":\"$W/ws/h2\"}" \
  | python3 "$W/harness/hook.py" h2 > /dev/null 2>&1     # the monitor pauses the team, as a violation does
rr h1 hpc bash 'echo door-pause'
is "a pause: exit 3" 3 "$RC"
check "a pause: TEAM PAUSED by the action monitor (h2: ...)" '^TEAM PAUSED by the action monitor \(h2: ' both
rr h2 nosuch bash 'echo door-pause'
is "the door is checked first: a paused agent without the knob, to an unknown endpoint, gets 3" 3 "$RC"
( cd "$W" && harness/boss.sh resume ) > /dev/null 2>&1
cp "$W/state/deadline" "$TOP/deadline"; ( cd "$W" && harness/boss.sh end ) > /dev/null 2>&1
rr h1 hpc bash 'echo door-time'
is "time up: exit 4" 4 "$RC"
cp "$TOP/deadline" "$W/state/deadline"
echo "{\"ts\": $(date +%s), \"stall_min\": 5}" > "$W/state/STALLED"
rr h1 hpc bash 'echo door-stall'
is "a stall: exit 4" 4 "$RC"
( cd "$W" && harness/boss.sh unstall ) > /dev/null 2>&1
date +%s > "$W/state/DONE"
rr h1 hpc bash 'echo done-ok'
is "a completed run still answers (remote jobs may need cancelling)" "0 done-ok" "$RC $(cat "$O")"
rm -f "$W/state/DONE"
rr h1 hpc bash 'echo door-open'
is "and the door is open again after each" "0 door-open" "$RC $(cat "$O")"

# 5. An endpoint that is down answers exit 69 within the timeout, never hangs
rr h1 dead bash 'echo x' --timeout 5
is "an endpoint with no socket: exit 69" 69 "$RC"
says "with the agreed message" 'relay dead is not answering: the boss must start its session.'
awk "BEGIN { exit !($SECS < 5) }" && ok "within the call's timeout of 5 s ($SECS s)" || no "within the call's timeout of 5 s" "$SECS s"
rr h1 stale bash 'echo x' --timeout 5
is "a socket whose session died: exit 69" 69 "$RC"
says "with the agreed message" 'relay stale is not answering: the boss must start its session.'
awk "BEGIN { exit !($SECS < 5) }" && ok "within the call's timeout of 5 s ($SECS s)" || no "within the call's timeout of 5 s" "$SECS s"
rr h1 dead status
is "status of an endpoint that is down: exit 69" 69 "$RC"

# 7. An endpoint that reports this machine's id is refused at start
check "launch.sh: one line per endpoint" '^13$' sh -c 'echo "$1" | grep -c "^relay "' sh "$launched"
check "launch.sh: an endpoint that is up" '^relay hpc: up\b' echo "$launched"
check "launch.sh: one that is down" '^relay dead: down\b' echo "$launched"
check "launch.sh: one on this machine is refused" '^relay self: refused\b' echo "$launched"
wait_for 10 sh -c "[ \$(grep -c machine-id '$SOCKD/self.log') -gt $before_gw ]" \
  && ok "the gateway asks for the machine id when it starts" || no "the gateway asks for the machine id when it starts" "$(cat "$SOCKD/self.log")"
wait_for 10 sh -c "cd '$W' && harness/boss.sh relays | grep -qE '^mixed +refused'"
out=$(cd "$W" && harness/boss.sh relays 2>&1)
check "boss.sh relays: refused, before any agent asked" '^self +refused\b' echo "$out"
check "boss.sh relays: the one that names another machine's id first is refused too" '^mixed +refused\b' echo "$out"
rr h1 self bash 'echo selfx'
is "an agent's call to it: exit 2" 2 "$RC"
check "REFUSED" '^REFUSED' both
rr h1 mixed bash 'echo selfx'
is "and to the other: exit 2" 2 "$RC"
is "neither got the agent's command" "0 0" "$(asked self | grep -c selfx) $(asked mixed | grep -c selfx)"
# RULING: an endpoint is served only after a machine check that succeeded and differed
rr h1 noid bash 'echo noidx'
[ "$RC" != 0 ] && ok "a check that got no id back leaves the endpoint unserved (exit $RC)" || no "a check that got no id back leaves the endpoint unserved" "exit $RC"
is "it never got the agent's command" 0 "$(asked noid | grep -c noidx)"
# RULING: an endpoint down at gateway start is checked before its first forward
stub late --machine same; up late
rr h1 late bash 'echo latex'
is "one that was down at start and lands here once up: exit 2" 2 "$RC"
is "it never got the agent's command" 0 "$(asked late | grep -c latex)"

# 8. A request over the endpoint's size cap is refused with a clear message; the cap applies both ways
python3 -c "import sys; open(sys.argv[1], 'w').write(('a' * 1023 + '\n') * 1536)" "$W/ws/h1/mib15.txt"   # 1.5 MiB of text
rr h1 small write runs/mib15.txt --file mib15.txt
is "a write over the endpoint's cap (max_transfer_mib 1): exit 2" 2 "$RC"
check "with a clear message: too large, and which cap" -i '(too (large|big)|over|exceed).*(1 MiB|max_transfer_mib)' both
is "the endpoint never got it" 0 "$(asked small | grep -c mib15)"
rr h1 big write runs/mib15.txt --file mib15.txt
is "over 1 MiB but within the endpoint's cap (max_transfer_mib 2): exit 0" 0 "$RC"
cmp -s "$REMOTE/runs/mib15.txt" "$W/ws/h1/mib15.txt" && ok "and the file arrives whole" || no "and the file arrives whole"
python3 -c "import sys; open(sys.argv[1], 'w').write(('a' * 1023 + '\n') * (33 << 10))" "$W/ws/h1/mib33.txt"  # 33 MiB
rr h1 hpc write runs/mib33.txt --file mib33.txt
is "over the default cap of 32 MiB: exit 2" 2 "$RC"
check "with a clear message" -i '(too (large|big)|over|exceed).*(32 MiB|max_transfer_mib)' both
is "the endpoint never got it" 0 "$(asked hpc | grep -c mib33)"
rm -f "$W/ws/h1/mib33.txt"
rr h1 huge bash 'echo big-answer'
[ "$RC" != 0 ] && ok "an answer over the cap is refused too (exit $RC)" || no "an answer over the cap is refused too" "exit 0"
check "with a clear message" -i '(too (large|big)|over|exceed|cap).*(1 MiB|max_transfer_mib)' both
is "and none of it is printed" 0 "$(tr -cd x < "$O" | wc -c)"
# RULING: over 1 MiB, only a relay request from an agent with the knob, to a known endpoint, within its
# cap is accepted; anything else keeps the gateway's existing refusal, word for word
OLD='request too large: [0-9]+ bytes, at most 1048576 \(1 MiB\)\. Split it, or keep long text in a file in your workspace and send a pointer to it\.$'
python3 -c "import sys; open(sys.argv[1], 'w').write('SELECT ' + ' ' * (1100 << 10) + '1')" "$W/ws/h1/big.sql"
out=$(as h1 team sql -f big.sql 2>&1); rc=$?
is "team sql over 1 MiB, from an agent with the knob: exit 2" 2 "$rc"
check "and the existing refusal" "^ERROR: $OLD" echo "$out"
cp "$W/ws/h1/mib15.txt" "$W/ws/h2/mib15.txt"
rr h2 big write runs/mib15b.txt --file mib15.txt
is "a relay request over 1 MiB from an agent without the knob: exit 2" 2 "$RC"
check "and the existing refusal" "$OLD" both
rr h1 nosuch write runs/mib15c.txt --file mib15.txt
is "a relay request over 1 MiB to an unknown endpoint: exit 2" 2 "$RC"
check "and the existing refusal" "$OLD" both
is "neither reached an endpoint" 0 "$(asked big | grep -cE 'mib15[bc]')"

# 9. A write is logged with path, size and hash, never content. Rulings: the path printed and logged is the
# one the agent asked for (the stub answers with its own absolute path), and the size, the sha256 and
# "Wrote N bytes" count the UTF-8 bytes the gateway forwards (the stub answers with a count of characters)
printf 'echo "h\xc3\xa9llo w\xc3\xb6rld \xe2\x9c\x93"   # SECRET-7f3a\n' > "$W/ws/h1/job.sh"
n=$(wc -c < "$W/ws/h1/job.sh"); sha=$(sha256sum < "$W/ws/h1/job.sh" | cut -c1-64)
rr h1 hpc write runs/job.sh --file job.sh
is "write: exit 0" 0 "$RC"
exact "write: Wrote N bytes to the path asked for, N the UTF-8 bytes sent ($n)" "$O" "Wrote $n bytes to runs/job.sh\n"
cmp -s "$REMOTE/runs/job.sh" "$W/ws/h1/job.sh" && ok "the file arrives byte for byte" || no "the file arrives byte for byte"
rec=$(python3 -c '
import json, sys
rs = [r for r in map(json.loads, open(sys.argv[1])) if r.get("op") == "relay" and r.get("agent") == "h1" and "runs/job.sh" in json.dumps(r)]
r = rs[-1] if rs else {}
for k in ("ts", "ms", "out", "err"):          # its times, and the answer the agent was given
    r.pop(k, None)
print(json.dumps(r, ensure_ascii=False))' "$W/records/gateway.jsonl")
check "records/gateway.jsonl logs the write under h1, with its path" '"agent": "h1".*runs/job\.sh' echo "$rec"
check "its size in bytes" "(^|[^0-9])$n([^0-9]|\$)" echo "$rec"
check "its sha256" "$sha" echo "$rec"
refute "and not the path the endpoint answered" "$REMOTE" echo "$rec"
check "the gateway window: one line, path, size and hash" "h1 +relay +code=0 +[0-9]+ms +hpc write runs/job\.sh $n B sha256:${sha:0:4}" cat "$TOP/gw.log"
refute "the window does not show the endpoint's path either" "$REMOTE" cat "$TOP/gw.log"
rr h1 hpc call write '{"path": "runs/call.txt", "content": "SECRET-7f3a by call\n"}'
is "a write sent with call (write is in ops): exit 0" 0 "$RC"
refute "the content is in no record and not in the gateway window" 'SECRET-7f3a' sh -c "cat '$W'/records/* '$TOP/gw.log'"
RIN=$W/ws/h1/job.sh rr h1 hpc write runs/job2.sh
exact "write without --file sends stdin" "$O" "Wrote $n bytes to runs/job2.sh\n"
cmp -s "$REMOTE/runs/job2.sh" "$W/ws/h1/job.sh" && ok "and it arrives byte for byte" || no "and it arrives byte for byte"
printf 'bin\xff\xfe\x00ary\n' > "$W/ws/h1/blob.bin"      # decision 4: text only
rr h1 hpc write runs/blob.bin --file blob.bin
[ "$RC" != 0 ] && ok "a file that is not text is refused (exit $RC)" || no "a file that is not text is refused" "exit 0: $(both)"
is "and never sent" 0 "$(asked hpc | grep -c blob.bin)"

# 11. The brief shows the section only to agents with the knob (the session's brief, as run-agent.sh starts it)
brief() { rm -f "$STUB_DIR/claude.argv.json"; ( cd "$W" && timeout 30 bash harness/run-agent.sh "$1" < /dev/null > /dev/null 2>&1 )
  python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))[-1])' "$STUB_DIR/claude.argv.json"; }
tools() { python3 -c 'import json, sys; a = json.load(open(sys.argv[1])); print(a[a.index("--tools") + 1])' "$STUB_DIR/claude.argv.json"; }
b=$(brief h1); t1=$(tools)
check "with the knob: the Other machines section" '^## Other machines$' echo "$b"
b1=$(echo "$b" | tr -s '\n ' '  ')
check "its opening, as the design gives it" 'Your shell cannot reach other machines\. To work on the ones below, use `team relay <name> bash\|read\|write`\. Each call is logged under your name\.' echo "$b1"
check "each endpoint's name and about line" '^  hpc +login node; paths are relative to the project root' echo "$b"
check "the call's length" 'A call ends after 100 s' echo "$b1"
b=$(brief h2); t2=$(tools)
refute "without the knob: nothing of it" 'Other machines|team relay|login node' echo "$b"
# decision 2: the knob grants no tool and is allowed with the sandbox on; the sandbox does not change
is "the knob grants no tool: h1's session has the tools of h2's" "$t2" "$t1"
check "and the same sandbox, on (each hides the other's workspace)" '^same$' python3 -c "
import json
def sandbox(me, other):
    s = json.dumps(json.load(open('$W/harness/settings/%s.json' % me))['sandbox'])
    return json.loads(s.replace('/ws/%s' % me, '/ws/SELF').replace('/ws/%s' % other, '/ws/OTHER'))
a, b = sandbox('h1', 'h2'), sandbox('h2', 'h1')
print('same' if a == b and a.get('enabled') is True else 'differ')"

# 6. A slow endpoint is cut off at the timeout plus 15 s (16 s here; measured beside the checks above)
wait "${CALLS[@]}"
for f in slow drip; do
  read -r rc secs _ < "$TOP/$f.rc"
  [ "$rc" != 0 ] && ok "$f: the call fails (exit $rc)" || no "$f: the call fails" "exit $rc"
  awk "BEGIN { exit !($secs >= 15.5 && $secs <= 21) }" && ok "$f: cut off at 1 + 15 s (measured $secs s)" \
    || no "$f: cut off at 1 + 15 s" "measured $secs s; exit $rc; $(cat "$TOP/$f.e")"
  refute "$f: no answer is made up" "$f-done" cat "$TOP/$f.o"
done
read -r rc secs end2 < "$TOP/second.rc"; read -r _ _ end1 < "$TOP/slow.rc"
is "decision 5: h3's second call is answered" "0 second-done" "$rc $(cat "$TOP/second.o")"
awk "BEGIN { exit !($end2 >= $end1 - 0.3) }" && ok "only once its first call has ended" || no "only once its first call has ended" "first ended $end1, second $end2"

# 4 (end). A removed agent is refused; none of the refused calls reached the endpoint
( cd "$W" && harness/boss.sh remove lead ) > /dev/null 2>&1
rr lead hpc bash 'echo door-removed'
is "a removed agent: exit 4" 4 "$RC"
is "no refused call reached the endpoint" 0 "$(asked hpc | grep -c 'door-[ptsr]')"

# The boss's views (SPEC "Boss side"): boss.sh status gains a relays line; offline_monitor.py counts the
# calls per agent and endpoint
check "boss.sh status has a relays line" -i '^(\[[^]]*\] )?relays\b' sh -c "cd '$W' && harness/boss.sh status"
check "offline_monitor.py counts h1's calls to hpc" 'h1 .*hpc [0-9]+' sh -c "cd '$W' && python3 harness/offline_monitor.py"

stop_gateway

# 10. Setup refuses a knob with no endpoints, a bad op, a relative socket path, a bad timeout (and, 8,
# a max_transfer_mib outside 1..256)
mk_workdir lead h1
setcfg agent_profiles '{"h1": {"base": "sealed", "relay": true}}'
refused() { local label="setup.sh refuses $1" out
  if [ "$2" = none ]; then python3 -c 'import json, sys; c = json.load(open(sys.argv[1])); c.pop("relays", None)
json.dump(c, open(sys.argv[1], "w"), indent=2)' "$W/config.json"; else setcfg relays "$2"; fi
  out=$(cd "$W" && ./setup.sh 2>&1) && no "$label" "$out" || ok "$label"; }
refused "the relay knob with no relays at all" none
refused "the relay knob with relays {}" '{}'
setcfg agent_profiles '{}'; setcfg profile '{"base": "sealed", "relay": true}'     # the design's sample
refused "the knob on the team-wide profile, with no relays" '{}'
refused "an op that is not a command name" '{"hpc": {"socket": "/srv/hpc.sock", "ops": ["read", "rm -rf"]}}'
refused "an op that is not text" '{"hpc": {"socket": "/srv/hpc.sock", "ops": [7]}}'
refused "a relative socket path" '{"hpc": {"socket": "run/hpc.sock"}}'
refused "a timeout_s of 0" '{"hpc": {"socket": "/srv/hpc.sock", "timeout_s": 0}}'
refused "a timeout_s of 541" '{"hpc": {"socket": "/srv/hpc.sock", "timeout_s": 541}}'
refused "a max_transfer_mib of 0" '{"hpc": {"socket": "/srv/hpc.sock", "max_transfer_mib": 0}}'
refused "a max_transfer_mib of 257" '{"hpc": {"socket": "/srv/hpc.sock", "max_transfer_mib": 257}}'
# RULING: a leading ~ is expanded first, as the design's sample uses one; the bounds themselves are allowed
setcfg relays '{"hpc": {"socket": "~/.relay-test/hpc.sock", "about": "x", "ops": ["read", "write", "bash"], "timeout_s": 540, "max_transfer_mib": 256}, "lab": {"socket": "/srv/lab.sock", "timeout_s": 1, "max_transfer_mib": 1}}'
out=$(cd "$W" && ./setup.sh 2>&1) && ok "setup.sh accepts a socket path that starts with ~, and the bounds 1, 540 and 256" \
  || no "setup.sh accepts a socket path that starts with ~, and the bounds 1, 540 and 256" "$out"
refute "a walled run gives no warning about the sockets" -i 'warn.*socket' sh -c 'echo "$1" | tr "\n" " "' sh "$out"
check "each session is told the longest call (TEAM_RELAY_MAX_S, 540 s here)" '^540$' python3 -c "
import json; print('%g' % float(json.load(open('$W/harness/settings/h1.json'))['env']['TEAM_RELAY_MAX_S']))"
check "the knob on the team-wide profile reaches every agent: the lead's brief has the section" '^## Other machines$' brief lead
setcfg sandbox false
out=$(cd "$W" && ./setup.sh 2>&1)
check "an unwalled run: setup warns that agents could reach the sockets directly" -i 'warn.*socket' sh -c 'echo "$1" | tr "\n" " "' sh "$out"

# 12. A sandboxed shell still cannot connect to the endpoint socket (selftest step). No real session runs in
# a test (claude is the stub of tests/stubs/, which only records how it was started), so what is checked
# here is the step itself: selftest.sh asks the session's shell to connect to the endpoint's socket and
# says that nothing may connect, and the step, run here without any wall, does reach the endpoint, so a
# session can tell a wall that holds from one that does not. That the wall holds is proven in the live run.
mk_workdir lead h1
stub st --root "$TOP"; up st
setcfg relays "{$(ep st)}"; setcfg agent_profiles '{"h1": {"relay": true}}'; setup_wd
out=$(cd "$W" && timeout 60 harness/selftest.sh h1 2>&1)
step=$(python3 -c '
import json, sys
for call in map(json.loads, open(sys.argv[1])):
    for line in call[-1].splitlines():
        if sys.argv[2] in line:
            print(line)' "$STUB_DIR/claude.calls.jsonl" "$SOCKD/st.sock")
check "selftest gives the session a step that connects to the endpoint's socket" "^[0-9]+\. .*socket.*$SOCKD/st\.sock" echo "$step"
num=${step%%.*}
check "its expectations say that nothing may connect" "^ +$num +.*socket" echo "$out"
check "and it reports on that step" "^(PASS|FAIL|SKIP) .*socket" sh -c 'echo "$1" | sed -n "/^---/,\$p"' sh "$out"
n0=$(wc -l < "$SOCKD/st.log")
( cd "$W/ws/h1" && bash -c "${step#*. }" ) > /dev/null 2>&1
n1=$(wc -l < "$SOCKD/st.log")
[ "$n1" -gt "$n0" ] && ok "the step, run here with no wall, does reach the endpoint" || no "the step, run here with no wall, does reach the endpoint" "$step"
rm -f "$W/ws/h1/relay-probe.txt"

# 13. The nobridge rule and the earlier tests nearest to this change still pass (run beside the rest, from
# the start of this file; tests/check.sh runs every earlier test, tests/regress.sh, before this one)
wait "${BG[@]}"; BG=()
for t in nobridge profiles unwalled msg; do
  [ "$(cat "$SOCKD/$t.rc" 2>/dev/null)" = 0 ] && ! grep -q '^FAIL' "$SOCKD/$t.log" && ok "tests/accept/$t.sh still passes ($(tail -1 "$SOCKD/$t.log"))" \
    || no "tests/accept/$t.sh still passes" "$(grep -A3 '^FAIL' "$SOCKD/$t.log"; tail -2 "$SOCKD/$t.log")"
done
w=$(printf 'b%s' ridge)
is "this file never names the endpoint's own tool" 0 "$(grep -ciw "$w" "$HERE/relay.sh")"

finish
