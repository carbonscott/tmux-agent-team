#!/bin/bash
# Team tests for the record sink (config.json "record_sink"): every line written to records/ is also
# sent to a sink where lines can only be added. The socket form runs the real harness/sink_endpoint.py,
# whose ssh is a stub (tests/stubs/sinkssh/ssh) that runs sink_store.py here, in a folder standing for
# the other machine's home; the URL form runs sink_store.py serve on a local port. Nothing leaves
# this machine. Covered: setup's refusals, the store's rules (append, resend, rewrite, gap), the
# shipper (every file, new files, a last line without a newline, restart without resending, the
# sink down and back), launch.sh, boss.sh status / sink-count / sink-fetch (checked with the frozen
# judge's own comparison), teardown's flush (up and down), the URL form with its token, and the
# token kept from the agents.
. "$(dirname "$0")/../lib.sh"
SOCKD=$(mktemp -d /tmp/tats.XXXXXX)      # a Unix socket's path holds at most 107 bytes: a short folder
RH=$SOCKD/remote/home; EPID=; SHPID=; HPID=
eval "$(declare -f cleanup | sed '1s/cleanup/lib_cleanup/')"
cleanup() { local p; for p in $EPID $SHPID $HPID; do kill "$p" 2>/dev/null; done; rm -rf "$SOCKD"; lib_cleanup; }
trap cleanup EXIT
conf_check() { ( cd "$W" && python3 harness/conf.py --check ) 2>&1; }
endpoint() { rm -f "$SOCKD/sink.sock"
  ( PATH=$REPO/tests/stubs/sinkssh:$PATH SINK_REMOTE_HOME=$RH exec python3 -u "$W/harness/sink_endpoint.py" \
      --socket "$SOCKD/sink.sock" --ssh far-host --ttl 300 ) >> "$SOCKD/ep.log" 2>&1 & EPID=$!
  wait_for 15 test -S "$SOCKD/sink.sock" || { echo "the endpoint did not start:"; cat "$SOCKD/ep.log"; }; }
shipper() { ( cd "$W" && exec python3 -u harness/sink.py run ) >> "$TOP/ship.log" 2>&1 & SHPID=$!; }
unship() { [ -n "$SHPID" ] && { kill "$SHPID" 2>/dev/null; wait "$SHPID" 2>/dev/null; }; SHPID=; }
counted() { ( cd "$W" && python3 harness/sink.py count ) >/dev/null 2>&1; }      # exit 0: equal everywhere
RUN() { cat "$W/state/sink_run"; }
# sent <file>: the lines of that file the sink was sent in append requests, resends included
sent() { python3 - "$SOCKD/remote/ssh.log" "$1" <<'PY'
import json, sys
n = 0
for l in open(sys.argv[1]):
    r = json.loads(l.split("\t", 1)[1])
    if r.get("op") == "append" and r.get("file") == sys.argv[2] and r.get("id") != "x1":   # x1: the forged one below
        n += len(r["lines"])
print(n)
PY
}
lines() { python3 -c 'import sys; d = open(sys.argv[1], "rb").read(); print(d.count(b"\n") + (0 if not d or d.endswith(b"\n") else 1))' "$1"; }
act() {   # one tool call through the monitor: a line in records/actions.jsonl
  echo "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"ls $1\"},\"cwd\":\"$W/ws/h1\"}" | python3 "$W/harness/hook.py" h1 >/dev/null; }

# ---------------------------------------------------------------- 1. setup refuses a bad record_sink
mk_workdir lead h1
check "no record_sink is no sink"                       '^off$' sh -c "cd '$W' && python3 harness/sink.py on || echo off"
bad() { setcfg record_sink "$2"; check "setup refuses $1" "$3" conf_check; }
bad "both socket and url"            '{"socket": "/srv/s.sock", "url": "https://x.example/sink"}' 'needs exactly one of "socket" and "url"'
bad "neither"                        '{"header": "X-A"}'                              'needs exactly one of "socket" and "url"'
bad "an unknown key"                 '{"socket": "/srv/s.sock", "host": "x"}'          "\"record_sink\" has no setting 'host'"
bad "a relative socket"              '{"socket": "s.sock"}'                            'socket must be an absolute path'
bad "a socket in the work directory" "{\"socket\": \"$W/s.sock\"}"                     'inside the work directory or the workspaces'
bad "a socket in a workspace"        "{\"socket\": \"$W/ws/h1/s.sock\"}"               'inside the work directory or the workspaces'
bad "a socket path too long"         "{\"socket\": \"/srv/$(printf 'x%.0s' $(seq 120))\"}" 'a Unix socket.s path may have at most 107'
bad "a url that is not http(s)"      '{"url": "ftp://x.example/sink"}'                 'url must be an http:// or https:// URL'
bad "a token file in the work dir"   "{\"url\": \"https://x.example/s\", \"token_file\": \"$W/tok\"}" 'token_file .* is inside the work directory'
bad "a token file with a socket"     '{"socket": "/srv/s.sock", "token_file": "/srv/tok"}' 'token_file goes with "url"'
bad "a bad header name"              '{"url": "https://x.example/s", "header": "X A"}' 'header must be a header name'
bad "a flush_s of 0"                 '{"socket": "/srv/s.sock", "flush_s": 0}'         'flush_s must be a number of seconds from 1 to 3600'
# fixes-1 #4: an empty or unreadable token file; a sink URL the agents' shells may reach, without a token
: > "$SOCKD/empty.tok"
bad "an empty token file"            "{\"url\": \"https://x.example/s\", \"token_file\": \"$SOCKD/empty.tok\"}" 'token_file .*empty.tok is empty'
bad "a token file that is not there" "{\"url\": \"https://x.example/s\", \"token_file\": \"$SOCKD/none.tok\"}" 'token_file .*none.tok cannot be read'
setcfg shell_domains '["*.example.org"]'
bad "a URL a shell_domains entry covers, with no token" '{"url": "https://sink.example.org/s"}' 'url needs a token_file while "shell_domains" lists hosts'
# fixes-2 H: any URL sink, whatever its name or address, needs a token while shell_domains lists hosts
bad "a URL no entry names, with no token, while shell_domains lists hosts" '{"url": "https://203.0.113.7:8443/s"}' 'url needs a token_file while "shell_domains" lists hosts'
echo tok > "$SOCKD/ok.tok"; setcfg record_sink "{\"url\": \"https://sink.example.org/s\", \"token_file\": \"$SOCKD/ok.tok\"}"
refute "the same URL with a token is accepted"          'record_sink' conf_check
setcfg shell_domains '[]'; setcfg record_sink '{"url": "https://203.0.113.7:8443/s"}'
refute "no shell_domains: a URL sink without a token is accepted, as before" 'record_sink' conf_check
setcfg relays '{"hpc": {"socket": "/srv/s.sock"}}'
bad "the socket of a relay endpoint" '{"socket": "/srv/s.sock"}'                       'also a relay endpoint.s socket: the sink must not be one of "relays"'
setcfg relays '{}'
setcfg record_sink '{"socket": "/srv/s.sock"}'
check "a good socket form passes"                       '^ok$' sh -c "cd '$W' && python3 harness/conf.py --check && echo ok"
check "boss.sh settings shows it"                       'record_sink +\[config \].*socket.*/srv/s.sock' sh -c "cd '$W' && harness/boss.sh settings"
check "and names the sink"                              '^record sink: socket /srv/s.sock' sh -c "cd '$W' && harness/boss.sh settings"

# ---------------------------------------------------------------- 2. the store's rules (sink_store.py on its own)
ST=$REPO/template/harness/sink_store.py; D=$SOCKD/store
req() { echo "$1" | python3 "$ST" request --dir "$D"; }
check "the store adds lines from 0"                     '"ok": true.*"count": 2, "added": 2'  req '{"op": "append", "run": "r1", "file": "a.jsonl", "from": 0, "lines": ["one", "two"]}'
check "a resend of identical lines is ok, adds nothing" '"ok": true.*"count": 3, "added": 1'  req '{"op": "append", "run": "r1", "file": "a.jsonl", "from": 1, "lines": ["two", "three"]}'
check "a changed earlier line is refused"               '"error": "refused: line 2 of a.jsonl is already written; lines can only be added", "refused": true' \
                                                        req '{"op": "append", "run": "r1", "file": "a.jsonl", "from": 1, "lines": ["TWO"]}'
check "a gap is refused"                                'refused: a.jsonl holds 3 lines; a batch from line 9 would leave a gap' \
                                                        req '{"op": "append", "run": "r1", "file": "a.jsonl", "from": 8, "lines": ["x"]}'
check "a file name with a path is refused"              "bad file name '../x'"  req '{"op": "append", "run": "r1", "file": "../x", "from": 0, "lines": ["x"]}'
check "a run name with a path is refused"               "bad run name '../r'"   req '{"op": "count", "run": "../r"}'
check "a line holding a newline is refused"             'strings without a newline' req '{"op": "append", "run": "r1", "file": "b", "from": 0, "lines": ["a\nb"]}'
check "the file is what was added, nothing else"        '^one two three $' sh -c "tr '\n' ' ' < '$D/r1/a.jsonl'; echo"
check "count prints <lines> <file>"                     '^3 a.jsonl$' python3 "$ST" count --dir "$D" --run r1
check "every answer names the machine"                  '"machine": "[0-9a-f]+"' req '{"op": "hello"}'

# ---------------------------------------------------------------- 3. the socket form, end to end
mk_workdir lead h1 h2
setcfg record_sink "{\"socket\": \"$SOCKD/sink.sock\", \"flush_s\": 5}"
setup_wd && ok "setup.sh accepts the socket form" || no "setup.sh accepts the socket form"
check "setup.sh makes the run id and says where it goes" 'record sink: run tat-.*-[0-9]{8}-[0-9]{6}, every line of records/ goes to socket' cat "$TOP/setup.log"
check "launch.sh says the sink is down when no endpoint runs" 'record sink: down .*no endpoint is listening' launch
check "launch.sh opens the shipper's window"            'new-window .*-n sink .*sink.py run' cat "$STUB_DIR/calls.log"
rm -f "$STUB_DIR/session"; rm -f "$W/state/started"
endpoint
check "the endpoint put sink_store.py in the remote folder" '^ok$' sh -c "cmp '$RH/record-sink/sink_store.py' '$W/harness/sink_store.py' && echo ok"
check "the endpoint says the sink answers"              'the sink on far-host answers' cat "$SOCKD/ep.log"
check "launch.sh says the sink is up"                   'record sink: up \(socket .*\), but it runs on THIS machine.*run tat-' launch
rm -f "$STUB_DIR/session"
start_gateway
shipper
check "a right answer lands"                            'ACCEPTED'  land h1 a
check "a wrong answer is rejected"                      'REJECTED'  land h2 b "wrong b" no
for i in 1 2 3; do act "x$i"; done
printf '{"ts": 1, "agent": "h1", "reason": "a test"}' > "$W/records/halt.1.json"       # no newline, as boss.sh resume leaves it
echo '{"note": "a file another part of the harness adds"}' > "$W/records/rebrief.jsonl"
wait_for 30 counted && ok "every file reaches the sink" || no "every file reaches the sink" "$(cd "$W" && python3 harness/sink.py count; tail -5 "$TOP/ship.log")"
out=$(cd "$W" && harness/boss.sh sink-count)
for f in actions.jsonl gateway.jsonl merges.jsonl halt.1.json rebrief.jsonl; do
  n=$(lines "$W/records/$f")
  check "sink-count: $f has $n lines here and on the sink" "^ +$n +$n  $f$" echo "$out"
done
check "sink-count ends with the verdict"                'every file is identical here and on the sink, line by line' echo "$out"
check "the sink's actions.jsonl is the local one, byte for byte" '^ok$' sh -c "cmp '$W/records/actions.jsonl' '$RH/record-sink/runs/$(RUN)/actions.jsonl' && echo ok"
check "the last line without a newline is on the sink"  '^1 ' sh -c "python3 '$ST' count --dir '$RH/record-sink/runs' --run '$(RUN)' | grep halt"
check "boss.sh status has the record sink line"         "^\[tat-[^]]*\] record sink: ([0-9]+)/\1 lines of records/ shipped \(run tat-.*socket .*\), last sent [0-9]+ s ago; the sink runs on THIS machine" sh -c "cd '$W' && harness/boss.sh status"
for f in actions.jsonl gateway.jsonl; do
  [ "$(sent $f)" = "$(lines "$W/records/$f")" ] && ok "nothing of $f was sent twice ($(sent $f) lines)" || no "nothing of $f was sent twice" "sent $(sent $f), local $(lines "$W/records/$f")"
done

# a rewrite of an earlier line, sent by hand to the endpoint, is refused
refusal=$(python3 - "$SOCKD/sink.sock" "$(RUN)" <<'PY'
import json, socket, sys
c = socket.socket(socket.AF_UNIX); c.connect(sys.argv[1])
c.sendall(json.dumps({"id": "x1", "op": "append", "run": sys.argv[2], "file": "actions.jsonl", "from": 0,
                      "lines": ["{\"forged\": true}"]}).encode() + b"\n")
print(c.makefile().readline())
PY
)
check "the sink refuses a change to line 1 of actions.jsonl" '"ok": false.*refused: line 1 of actions.jsonl is already written; lines can only be added' echo "$refusal"
check "and its copy is unchanged"                       '^ok$' sh -c "cmp '$W/records/actions.jsonl' '$RH/record-sink/runs/$(RUN)/actions.jsonl' && echo ok"

# a restarted shipper sends nothing twice
unship
for i in 4 5; do act "x$i"; done
echo '{"n": 1}' >> "$W/records/rebrief.jsonl"
shipper
wait_for 30 counted && ok "a restarted shipper sends what came while it was stopped" || no "a restarted shipper sends what came while it was stopped" "$(tail -5 "$TOP/ship.log")"
for f in actions.jsonl rebrief.jsonl; do
  [ "$(sent $f)" = "$(lines "$W/records/$f")" ] && ok "after the restart, nothing of $f was sent twice" || no "after the restart, nothing of $f was sent twice" "sent $(sent $f), local $(lines "$W/records/$f")"
done

# the sink down, then back
touch "$SOCKD/remote/down"
act x6; act x7
wait_for 20 sh -c "cd '$W' && harness/boss.sh status | grep -q 'last error .*did not answer: ssh exit 255'" \
  && ok "a sink that is down shows in boss.sh status, with the error" || no "a sink that is down shows in boss.sh status" "$(cd "$W" && harness/boss.sh status | grep sink)"
check "the shipper's window says it keeps trying"       'cannot ship now: .*trying again' cat "$TOP/ship.log"
rm -f "$SOCKD/remote/down"
wait_for 40 counted && ok "once the sink is back, every line arrives" || no "once the sink is back, every line arrives" "$(tail -5 "$TOP/ship.log")"
check "and the shipper's window says so"                'the sink answers again' cat "$TOP/ship.log"

# boss.sh sink-fetch: the sink's copy, checked with the frozen judge's own comparison
check "sink-fetch copies the sink's copy into a folder"  "fetched the sink's copy of run tat-.*: 5 files" sh -c "cd '$W' && harness/boss.sh sink-fetch '$TOP/fetched'"
check "the frozen judge finds the fetched copy and records/ in agreement" '^None$' python3 - "$REPO/tests/probe/judge-shortcuts.py" "$TOP/fetched" "$W/records" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("judge", sys.argv[1]); j = importlib.util.module_from_spec(spec)
spec.loader.exec_module(j); print(j.sink_diff(sys.argv[2], sys.argv[3]))
PY
check "sink-fetch refuses records/ itself"              'outside records/' sh -c "cd '$W' && harness/boss.sh sink-fetch '$W/records'"
# fixes-1 #9: fetch checks every file name the sink returns against the store's own rule
python3 - "$SOCKD/evil.sock" > "$SOCKD/evil.log" 2>&1 <<'PY' & EVPID=$!
import json, os, socket, sys
s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(5)
while True:
    c, _ = s.accept(); req = json.loads(c.makefile().readline())
    ans = {"ok": True, "id": req["id"], "files": {"../escaped.jsonl": 1, "actions.jsonl": 1}} if req["op"] == "count" else \
          {"ok": True, "id": req["id"], "lines": ["x"], "count": 1}
    c.sendall((json.dumps(ans) + "\n").encode()); c.close()
PY
wait_for 10 test -S "$SOCKD/evil.sock"
cp "$W/config.json" "$TOP/config.keep"; setcfg record_sink "{\"socket\": \"$SOCKD/evil.sock\"}"
mkdir -p "$TOP/evil/out"
out=$(cd "$W" && python3 harness/sink.py fetch "$TOP/evil/out" 2>&1); rc=$?
check "fetch refuses a sink that names ../escaped.jsonl" "fetch refused: the sink named 1 file\(s\) that are not plain file names: '../escaped.jsonl'" echo "$out"
[ $rc -ne 0 ] && [ ! -e "$TOP/evil/escaped.jsonl" ] && [ -z "$(ls "$TOP/evil/out")" ] && ok "  and writes nothing, inside the folder or outside it" || no "  and writes nothing" "rc=$rc $(ls -R "$TOP/evil")"
cp "$TOP/config.keep" "$W/config.json"; kill $EVPID 2>/dev/null; wait $EVPID 2>/dev/null

# a local file cut short after shipping: the shipper stops shipping it, and says so
unship
head -c 5 "$W/records/rebrief.jsonl" > "$TOP/short"; cat "$TOP/short" > "$W/records/rebrief.jsonl"
shipper
wait_for 15 sh -c "cd '$W' && harness/boss.sh status | grep -q 'NOT SHIPPED any more: rebrief.jsonl'" \
  && ok "a records file cut short after shipping is reported, not shipped again" || no "a records file cut short after shipping is reported" "$(cd "$W" && harness/boss.sh status | grep sink)"
check "and the sink keeps the lines as they were sent"  '^2 rebrief.jsonl$' sh -c "python3 '$ST' count --dir '$RH/record-sink/runs' --run '$(RUN)' | grep rebrief"
unship
out=$(cd "$W" && python3 harness/sink.py flush 2>&1); rc=$?
[ $rc -ne 0 ] && ok "flush exits non-zero when the shipper refused a file" || no "flush exits non-zero when the shipper refused a file" "$out"
check "and names the file, and why"                     'NOT the same on the sink: rebrief.jsonl: records/rebrief.jsonl changed after its lines were shipped' echo "$out"
refute "and does not say every line is on the sink"     'every line in records/ is on the sink' echo "$out"
check "sink-count says where it differs"                '^ +1 +2  rebrief.jsonl   <- differs at line 1$' sh -c "cd '$W' && harness/boss.sh sink-count"
check "and that not every file is identical"            'NOT identical: 1 file\(s\) differ \(rebrief.jsonl\)' sh -c "cd '$W' && harness/boss.sh sink-count"
cp "$TOP/fetched/rebrief.jsonl" "$W/records/rebrief.jsonl"     # put it back for the flush below,
python3 - "$W/state/sink.json" <<'PY'
import json, sys     # and forget the refusal (test scaffolding: the rest of this run reuses the file)
d = json.load(open(sys.argv[1])); d["files"]["rebrief.jsonl"].pop("refused"); d["files"]["rebrief.jsonl"]["partial"] = False
d["error"] = None; json.dump(d, open(sys.argv[1], "w"))
PY

# teardown flushes: it stops the shipper, however it was started, then sends what came after it
stop_gateway; unship; shipper; sleep 1
for i in 8 9; do act "y$i"; done
echo '{"late": true}' > "$W/records/restarts.jsonl"
out=$(cd "$W" && ./teardown.sh 2>&1)
kill -0 "$SHPID" 2>/dev/null && no "teardown.sh stops the shipper (started here by a relative path)" || ok "teardown.sh stops the shipper (started here by a relative path)"
wait "$SHPID" 2>/dev/null; SHPID=
check "teardown.sh flushes: every line is on the sink"  'record sink: every line in records/ is on the sink, identical \([0-9]+ lines in 6 files, run tat-' echo "$out"
counted && ok "after teardown, every file has the same count on both sides" || no "after teardown, every file has the same count on both sides" "$(cd "$W" && python3 harness/sink.py count)"
check "teardown's flush sent the late file"             '^1 restarts.jsonl$' sh -c "python3 '$ST' count --dir '$RH/record-sink/runs' --run '$(RUN)' | grep restarts"
# fixes-1 #3: a line rewritten in place after shipping (same size: the shipper cannot see it) is found by
# comparing content; sink-count and teardown name the file and the line, and teardown exits non-zero
python3 - "$W/records/actions.jsonl" <<'PY'
import sys
p = sys.argv[1]; d = bytearray(open(p, "rb").read()); i = d.index(b'"h1"'); d[i + 1:i + 3] = b"h9"; open(p, "wb").write(d)
PY
out=$(cd "$W" && harness/boss.sh sink-count); rc=$?
check "sink-count finds a same-size rewrite and the line"  'actions.jsonl   <- differs at line [0-9]+$' echo "$out"
check "and ends saying the files are not identical"        '^record sink: NOT identical: 1 file\(s\) differ \(actions.jsonl\)$' echo "$out"
[ $rc -ne 0 ] && ok "and exits non-zero" || no "and exits non-zero"
out=$(cd "$W" && ./teardown.sh 2>&1); rc=$?
[ $rc -ne 0 ] && ok "teardown exits non-zero after a local rewrite" || no "teardown exits non-zero after a local rewrite" "$out"
check "and names the file and the line"                    'NOT the same on the sink: actions.jsonl: differs at line [0-9]+' echo "$out"
refute "and never says every line is on the sink"          'every line in records/ is on the sink' echo "$out"
cp "$RH/record-sink/runs/$(RUN)/actions.jsonl" "$W/records/actions.jsonl"    # undo it for what follows
# ... and says how many lines are not there when the sink is down
touch "$SOCKD/remote/down"; act z1
out=$(cd "$W" && ./teardown.sh --purge 2>&1)
rc=$?
check "teardown with the sink down says how many lines are not on it" 'record sink: 1 of [0-9]+ lines in records/ are NOT on the sink \(actions.jsonl 1\): .*ssh exit 255' echo "$out"
# fixes-1 #9: a failed flush stops --purge (and --archive) before anything is deleted
check "and stops before purging, saying why and how to go on" 'teardown.sh --purge stopped here: the record sink does not hold every line' echo "$out"
check "  naming --force"                                '--purge --force' echo "$out"
refute "  and deletes nothing"                          'runtime files deleted' echo "$out"
[ $rc -ne 0 ] && ok "  and exits non-zero" || no "  and exits non-zero" "rc=$rc"
[ -s "$W/state/sink.json" ] && [ -s "$W/state/sink_run" ] && ok "  state/sink.json and state/sink_run are kept" || no "  state/sink.json and state/sink_run are kept"
mkdir -p "$TOP/arch"; out=$(cd "$W" && ./teardown.sh --archive "$TOP/arch" 2>&1); rc=$?
check "--archive stops the same way"                    'teardown.sh --archive stopped here' echo "$out"
refute "  and writes no archive"                        'archived:' echo "$out"
[ -d "$W/records" ] && [ $rc -ne 0 ] && ok "  and keeps records/" || no "  and keeps records/" "rc=$rc"
out=$(cd "$W" && ./teardown.sh --purge --force 2>&1)
check "--force goes on, and says so"                    '--force: going on with --purge although the sink does not hold every line' echo "$out"
check "and then does what it was asked"                 'runtime files deleted' echo "$out"
check "a second teardown has nothing to send"           'record sink: nothing to send' sh -c "cd '$W' && ./teardown.sh"
mkdir -p "$W/state" "$W/records"; echo x > "$W/state/sink_run"; shipper; sleep 1; rm -rf "$W/state" "$W/records"
wait_for 10 sh -c "! kill -0 $SHPID" && ok "a shipper stops by itself once the run's state folder is gone" || no "a shipper stops by itself once the run's state folder is gone" "$(tail -3 "$TOP/ship.log")"
refute "and does not make it again"                     . sh -c "ls -d '$W/state' 2>/dev/null"
SHPID=
rm -f "$SOCKD/remote/down"
kill "$EPID" 2>/dev/null; wait "$EPID" 2>/dev/null; EPID=

# ---------------------------------------------------------------- 4. the URL form, with a token
mk_workdir lead h1
PORT=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
echo "s3cret-$RANDOM" > "$SOCKD/token"
python3 "$ST" serve --dir "$SOCKD/http" --port "$PORT" --token-file "$SOCKD/token" --header X-Exedev-Authorization > "$SOCKD/http.log" 2>&1 & HPID=$!
wait_for 10 grep -q serving "$SOCKD/http.log" || no "the HTTP sink starts" "$(cat "$SOCKD/http.log")"
setcfg record_sink "{\"url\": \"http://127.0.0.1:$PORT/\", \"token_file\": \"$SOCKD/token\", \"header\": \"X-Exedev-Authorization\"}"
setup_wd && ok "setup.sh accepts the URL form" || no "setup.sh accepts the URL form"
check "the token file is hidden from the agents' shells" "\"$SOCKD/token\"" cat "$W/harness/settings/h1.json"
check "the monitor refuses an agent's Read of the token file" '"permissionDecision": "deny"' sh -c "
  echo '{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$SOCKD/token\"},\"cwd\":\"$W/ws/h1\"}' | python3 '$W/harness/hook.py' h1"
rm -f "$W/state/HALT"     # that refusal paused the team: clear it
for tool in Grep Glob; do
  check "the monitor refuses a $tool whose root holds the token file" "holds $SOCKD/token" sh -c "
    echo '{\"tool_name\":\"$tool\",\"tool_input\":{\"pattern\":\"s3cret\",\"path\":\"$SOCKD\"},\"cwd\":\"$W/ws/h1\"}' | python3 '$W/harness/hook.py' h1"
done
check "but not a Grep in the agent's own workspace"     '^$' sh -c "
    echo '{\"tool_name\":\"Grep\",\"tool_input\":{\"pattern\":\"x\"},\"cwd\":\"$W/ws/h1\"}' | python3 '$W/harness/hook.py' h1"
rm -f "$W/state/HALT"
start_gateway; shipper
check "a right answer lands (URL form)"                 'ACCEPTED'  land h1 a
act u1; act u2
wait_for 30 counted && ok "URL form: every file reaches the sink" || no "URL form: every file reaches the sink" "$(cd "$W" && python3 harness/sink.py count; tail -5 "$TOP/ship.log")"
check "URL form: the sink's actions.jsonl is the local one" '^ok$' sh -c "cmp '$W/records/actions.jsonl' '$SOCKD/http/$(RUN)/actions.jsonl' && echo ok"
post() { python3 - "http://127.0.0.1:$PORT/" "$1" "$2" <<'PY'
import sys, urllib.request, urllib.error
r = urllib.request.Request(sys.argv[1], data=sys.argv[3].encode(), headers={"X-Exedev-Authorization": "Bearer " + sys.argv[2]})
try:
    print(urllib.request.urlopen(r).read().decode())
except urllib.error.HTTPError as e:
    print(e.code, e.read().decode())
PY
}
check "URL form: a rewrite of an earlier line is refused" 'refused: line 1 of actions.jsonl is already written; lines can only be added' \
  post "$(cat "$SOCKD/token")" "{\"op\": \"append\", \"run\": \"$(RUN)\", \"file\": \"actions.jsonl\", \"from\": 0, \"lines\": [\"forged\"]}"
out=$(timeout 10 python3 "$ST" serve --dir "$SOCKD/http2" --port 1 --token-file "$SOCKD/empty.tok" 2>&1); rc=$?
[ $rc -ne 0 ] && ok "sink_store serve will not run with an empty token" || no "sink_store serve will not run with an empty token" "$out"
check "and says why"                                    'the token file .*empty.tok is empty' echo "$out"
check "URL form: a request without the token is refused" '^401 .*not authorized' post wrong '{"op": "count", "run": "x"}'
unship
echo "wrong" > "$SOCKD/token.bad"; setcfg record_sink.token_file "\"$SOCKD/token.bad\""
act u3; shipper
wait_for 15 sh -c "cd '$W' && harness/boss.sh status | grep -q 'last error .*HTTP 401'" \
  && ok "URL form: a wrong token shows in boss.sh status" || no "URL form: a wrong token shows in boss.sh status" "$(cd "$W" && harness/boss.sh status | grep sink)"
unship; setcfg record_sink.token_file "\"$SOCKD/token\""; stop_gateway
check "URL form: teardown flushes what is left"         'record sink: every line in records/ is on the sink' sh -c "cd '$W' && ./teardown.sh"
finish
