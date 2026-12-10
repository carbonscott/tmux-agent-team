#!/bin/bash
# Team tests for `relay`: `team relay` through the gateway to stub endpoints (tests/stubs/relay_endpoint.py,
# a process listening on a Unix socket that takes one JSON line and returns one). Besides the main path:
# every setup refusal, the knob, the six checks in order, hostile requests and hostile answers, the
# 1 MiB rule for every other request, the machine check (also after a session restarts), the boss's
# views (launch.sh, boss.sh relays and status, report.py, offline_monitor.py) and selftest's new step.
. "$(dirname "$0")/../lib.sh"
STUB=$REPO/tests/stubs/relay_endpoint.py
DENY='"permissionDecision": "deny"'
# a Unix socket's path holds at most 107 bytes: keep the stubs' sockets in a short folder
SOCKD=$(mktemp -d /tmp/tatr.XXXXXX); declare -A SPID
eval "$(declare -f cleanup | sed '1s/cleanup/lib_cleanup/')"
cleanup() { local p; for p in "${SPID[@]}"; do kill "$p" 2>/dev/null; done; rm -rf "$SOCKD"; lib_cleanup; }
trap cleanup EXIT
# stub <name> [stub options]: start a stub endpoint on $SOCKD/<name>.sock; its requests go to $SOCKD/<name>.log
stub() { local n=$1; shift; [ -n "${SPID[$n]:-}" ] && { kill "${SPID[$n]}" 2>/dev/null; wait "${SPID[$n]}" 2>/dev/null; }
  python3 "$STUB" "$SOCKD/$n.sock" --log "$SOCKD/$n.log" "$@" >> "$SOCKD/$n.out" 2>&1 & SPID[$n]=$!
  wait_for 5 test -S "$SOCKD/$n.sock" || { echo "stub $n did not start:"; cat "$SOCKD/$n.out"; }; }
unstub() { [ -n "${SPID[$1]:-}" ] && { kill "${SPID[$1]}" 2>/dev/null; wait "${SPID[$1]}" 2>/dev/null; }; SPID[$1]=; rm -f "$SOCKD/$1.sock"; }
conf_check() { ( cd "$W" && python3 harness/conf.py --check ) 2>&1; }
hook() { rm -f "$W/state/HALT"; echo "{\"tool_name\":\"Bash\",\"tool_input\":$(python3 -c 'import json,sys; print(json.dumps({"command": sys.argv[1]}))' "$2"),\"cwd\":\"$W/ws/$1\"}" | python3 "$W/harness/hook.py" "$1"; }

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

finish
