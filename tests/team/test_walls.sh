#!/bin/bash
# Team tests for `walls`: open by default, walls on. An agent with no profile gets web, subagents
# and skills (and relay when "relays" names an endpoint); config.json "shell_domains" lists the
# only hosts the sandboxed shell may reach, with strictAllowlist always on; agent sessions do not
# load auto-memory or the owner's ~/.claude/CLAUDE.md; the monitor and the briefs follow the list.
. "$(dirname "$0")/../lib.sh"
hook() { rm -f "$W/state/HALT"; echo "{\"tool_name\":\"$2\",\"tool_input\":$3,\"cwd\":\"$W/ws/$1\"}" | python3 "$W/harness/hook.py" "$1"; }
argv_of() { rm -f "$STUB_DIR/claude.argv.json"; ( cd "$W" && timeout 30 bash harness/run-agent.sh "$1" </dev/null >/dev/null 2>&1 )
  cat "$STUB_DIR/claude.argv.json" 2>/dev/null; }
prof() { ( cd "$W" && python3 harness/profiles.py "$1" ); }
DENY='"permissionDecision": "deny"'
BLOCK='BLOCKED by the action monitor'
halted() { [ -e "$W/state/HALT" ]; }

# 1. The default profile
mk_workdir lead h1 h2; setup_wd && ok "setup.sh accepts a team with no profile" || no "setup.sh accepts a team with no profile"
check "no profile: web, subagents, skills, slash commands on" \
  '^default\(web,subagents,skills\) Bash,Edit,Read,Write,Glob,Grep,WebSearch,WebFetch,Agent,Skill slash-on$' prof h1
check "profiles.py --list labels every agent default(...)" \
  '^lead=default\(web,subagents,skills\) h1=default\(web,subagents,skills\) h2=default\(web,subagents,skills\)$' \
  sh -c "cd '$W' && python3 harness/profiles.py --list"
a=$(argv_of h1)
check "the session is started with the default's tools" '"Bash,Edit,Read,Write,Glob,Grep,WebSearch,WebFetch,Agent,Skill"' echo "$a"
refute "the session keeps slash commands on" 'disable-slash-commands' echo "$a"
check "the session leaves the owner's settings.json out (fixes-1 #5)" '"--setting-sources", "project,local"' echo "$a"
check "the sandbox stays on for the default" '^True$' python3 -c "import json; print(json.load(open('$W/harness/settings/h1.json'))['sandbox']['enabled'])"
check "the monitor passes WebSearch for the default" '^$' hook h1 WebSearch '{"query":"x"}'
check "the monitor passes Agent for the default" '^$' hook h1 Agent '{"prompt":"x","description":"y"}'
check "boss.sh status shows the default's label" 'profiles: lead=default\(web,subagents,skills\) h1=default' \
  sh -c "cd '$W' && harness/boss.sh status"
check "boss.sh settings shows profile at its default" 'profile +\[default\] "default"' sh -c "cd '$W' && harness/boss.sh settings"

# relay is part of the default only when "relays" names an endpoint
mk_workdir lead h1; setcfg relays "{\"hpc\": {\"socket\": \"$TOP/hpc.sock\"}}"
setup_wd && ok "setup.sh accepts the default with relays named" || no "setup.sh accepts the default with relays named"
check "with relays named the default adds relay" \
  '^default\(web,subagents,skills,relay\) Bash,Edit,Read,Write,Glob,Grep,WebSearch,WebFetch,Agent,Skill slash-on$' prof h1
check "the brief of a default agent names the endpoints" '## Other machines' sh -c "cd '$W' && python3 harness/render.py h1"

# the explicit presets keep their meaning; an explicit relay knob without relays is still refused
mk_workdir lead h1; setcfg profile '"sealed"'; setup_wd
check '"profile": "sealed" still gives a sealed team' '^lead=sealed h1=sealed$' sh -c "cd '$W' && python3 harness/profiles.py --list"
a=$(argv_of h1)
check "and its sessions start with sealed's tools" '"Bash,Edit,Read,Write,Glob,Grep"' echo "$a"
check "and slash commands off" 'disable-slash-commands' echo "$a"
check "and the monitor refuses WebSearch" "$DENY" hook h1 WebSearch '{"query":"x"}'
mk_workdir lead h1; setcfg agent_profiles '{"h1": {"base": "sealed", "relay": true}}'
check "an explicit relay knob without relays is still refused" 'h1 has the relay knob, but config.json has no "relays"' setup_wd
mk_workdir lead h1; setcfg profile '"default"'; setcfg agent_profiles '{"h1": {"base": "default", "web": false}}'; setup_wd
check '"default" may be named, and used as a base' '^lead=default\(web,subagents,skills\) h1=custom\(subagents,skills\)$' \
  sh -c "cd '$W' && python3 harness/profiles.py --list"
mk_workdir lead h1; setcfg profiles '{"default": {"web": true}}'
check "a custom profile may not be called default" "'default' is reserved" setup_wd

# 2. shell_domains: validated, written to every agent's settings with strictAllowlist; the owner's
# auto memory, CLAUDE.md and team skills kept out of the sessions
sbx() { python3 -c "import json,sys; s=json.load(open('$W/harness/settings/'+sys.argv[1]+'.json')); print(json.dumps(eval(sys.argv[2])))" "$@"; }
mk_workdir lead h1 h2; setup_wd
check "no shell_domains: no host, and strictAllowlist on" '^\{"allowedDomains": \[\], "strictAllowlist": true\}$' sbx h1 "s['sandbox']['network']"
check "boss.sh settings lists shell_domains at its default" 'shell_domains +\[default\] \[\]' sh -c "cd '$W' && harness/boss.sh settings"
check "the settings reference lists shell_domains" '^\| `shell_domains` \| `\[\]` \|' cat "$REPO/references/settings.md"
mk_workdir lead h1 h2; setcfg shell_domains '["example.com", "*.pythonhosted.org", "pypi.org:443"]'; setup_wd
for a in lead h1 h2; do
  check "$a: allowedDomains is the list, strictAllowlist on" \
    '^\{"allowedDomains": \["example.com", "\*.pythonhosted.org", "pypi.org:443"\], "strictAllowlist": true\}$' sbx $a "s['sandbox']['network']"
done
check "the sandbox stays enabled" '^true$' sbx h1 "s['sandbox']['enabled']"
check "auto memory is off in the settings" '^false$' sbx h1 "s['autoMemoryEnabled']"
check "and in the environment" '^"1"$' sbx h1 "s['env']['CLAUDE_CODE_DISABLE_AUTO_MEMORY']"
check "run-agent.sh exports it too" 'CLAUDE_CODE_DISABLE_AUTO_MEMORY=1' cat "$W/harness/run-agent.sh"
check "the owner's CLAUDE.md is excluded" "\"$(python3 -c "import os; print(os.path.abspath(os.environ.get('CLAUDE_CONFIG_DIR') or os.path.expanduser('~/.claude')))")/CLAUDE.md\"" sbx h1 "s['claudeMdExcludes']"
check "the team skills are off" '^\{"tmux-agent-team": "off", "make-team": "off"\}$' sbx h1 "s['skillOverrides']"
check "the owner's user-level rules are excluded too (fixes-1 #5)" "\"$(python3 -c "import os; print(os.path.abspath(os.environ.get('CLAUDE_CONFIG_DIR') or os.path.expanduser('~/.claude')))")/rules/\*\*\"" sbx h1 "s['claudeMdExcludes']"
check "the monitor refuses the make-team skill as it refuses tmux-agent-team" "$DENY" hook h1 Skill '{"skill":"make-team"}'
check "  with the reason" 'the team skills \(tmux-agent-team, make-team\)' hook h1 Skill '{"skill":"make-team"}'
check "the monitor still refuses tmux-agent-team" "$DENY" hook h1 Skill '{"skill":"tmux-agent-team"}'
check "and passes another skill" '^$' hook h1 Skill '{"skill":"make-goal"}'
check "selftest.sh runs its sessions with --setting-sources project,local" 'setting-sources project,local' cat "$W/harness/selftest.sh"
for bad in '"pypi.org"' '["PyPI.org"]' '["localhost"]' '["127.0.0.1"]' '["*.com"]' '["printer.local"]' '["a.example.com:99999"]' \
           '["https://pypi.org"]' '["pypi.org", "pypi.org"]' "[\"$(hostname | tr A-Z a-z).example\", 1]"; do
  mk_workdir lead h1; setcfg shell_domains "$bad"
  check "setup.sh refuses shell_domains $bad" 'shell_domains' setup_wd
done
# fixes-1 #1: an entry may not name this machine by any of its names, nor cover one with a wildcard,
# nor resolve to a private address
fq=$(python3 -c "import socket; print(socket.getfqdn().lower())")
wild=$(python3 -c "import sys; n=sys.argv[1].split('.'); print('*.' + '.'.join(n[1:]) if len(n) > 2 else '')" "$fq")
for bad in "[\"$fq\"]" ${wild:+"[\"$wild\"]"}; do
  mk_workdir lead h1; setcfg shell_domains "$bad"
  check "setup.sh refuses shell_domains $bad (this machine)" 'names this machine|resolves to .*this machine or a private network' setup_wd
done
# fixes-2 B: names resolved, wildcards too (probe names under them, as a wildcard DNS service answers);
# these need DNS, so they run only where public names resolve
if python3 -c "import socket; socket.getaddrinfo('localtest.me', None)" 2>/dev/null; then
  for bad in '["localtest.me"]' '["*.localtest.me"]' '["*.nip.io"]' '["*.sslip.io"]'; do
    mk_workdir lead h1; setcfg shell_domains "$bad"
    check "setup.sh refuses shell_domains $bad (it resolves here)" 'resolves to .*this machine or a private network' setup_wd
  done
  mk_workdir lead h1; setcfg shell_domains '["*.pythonhosted.org", "*.github.com"]'
  setup_wd >/dev/null && ok "public wildcards are accepted (*.pythonhosted.org, *.github.com)" || no "public wildcards are accepted"
else
  ok "(no DNS here: the resolution checks of shell_domains are not tried)"
fi
ip_name=$(awk -v h="$(hostname)" '$1 !~ /^(#|127|::1)/ { for (i=2;i<=NF;i++) if ($i != h && $i ~ /\./) { print $i; exit } }' /etc/hosts)
if [ -n "$ip_name" ]; then
  mk_workdir lead h1; setcfg shell_domains "[\"$ip_name\"]"
  check "setup.sh refuses an /etc/hosts alias of this machine ($ip_name)" 'shell_domains' setup_wd
fi
mk_workdir lead h1; setcfg sandbox false; setcfg shell_domains '["pypi.org"]'
check "setup.sh refuses shell_domains in an unwalled run" 'shell_domains" needs the sandbox on' setup_wd
mk_workdir lead h1; setcfg sandbox false; setcfg shell_domains '[]'
setup_wd && ok "an empty shell_domains is fine in an unwalled run" || no "an empty shell_domains is fine in an unwalled run"

# fixes-2 D: with --setting-sources project,local the owner's settings.json is not loaded; what reaches the
# model (model, modelSettings when config.json names none, provider and login keys) is carried over, and
# nothing else (permissions, hooks, sandbox, statusLine)
cc=$TOP/cc; mkdir -p "$cc"
cat > "$cc/settings.json" <<'JSON'
{"model": "opus", "modelSettings": {"claude-opus-5": {"effortLevel": "medium"}}, "apiKeyHelper": "/opt/key.sh",
 "env": {"ANTHROPIC_BASE_URL": "https://gw.example/", "CLAUDE_CODE_USE_BEDROCK": "1", "ANTHROPIC_DEFAULT_OPUS_MODEL": "o5", "SECRET_OTHER": "x",
         "ANTHROPIC_API_KEY": "sk-live-secret", "ANTHROPIC_AUTH_TOKEN": "tok-secret", "AWS_BEARER_TOKEN_BEDROCK": "b-secret"},
 "permissions": {"allow": ["Bash"]}, "hooks": {"Stop": []}, "statusLine": {"type": "command", "command": "x"},
 "sandbox": {"enabled": false}, "enabledPlugins": {"p@m": true}}
JSON
mk_workdir lead h1; CLAUDE_CONFIG_DIR=$cc setup_wd; out=$(cat "$TOP/setup.log")
check "setup.sh says what was carried over" "carried over from $cc/settings.json into every agent's settings: apiKeyHelper, model, modelSettings, env ANTHROPIC_BASE_URL, env ANTHROPIC_DEFAULT_OPUS_MODEL, env CLAUDE_CODE_USE_BEDROCK" echo "$out"
# fixes-3 3: a secret env value is never carried over (it would reach the agent's shell), and setup says so
check "setup.sh warns that the secret env keys were NOT carried over" "^WARNING: $cc/settings.json holds ANTHROPIC_API_KEY, ANTHROPIC_AUTH_TOKEN, AWS_BEARER_TOKEN_BEDROCK in its \"env\": NOT carried over" echo "$out"
refute "no secret value is in any agent's settings" 'sk-live-secret|tok-secret|b-secret' sh -c "cat '$W'/harness/settings/*.json"
check "the model is carried over (config.json names none)" '^"opus"$' sbx h1 "s['model']"
check "and its modelSettings" '"effortLevel": "medium"' sbx h1 "s['modelSettings']"
check "and the provider and login keys" '^\["/opt/key.sh", "https://gw.example/", "1"\]$' sbx h1 "[s['apiKeyHelper'], s['env']['ANTHROPIC_BASE_URL'], s['env']['CLAUDE_CODE_USE_BEDROCK']]"
check "nothing else: not other env, permissions, plugins or statusLine" '^\[false, false, false, false\]$' sbx h1 "['SECRET_OTHER' in s['env'], 'permissions' in s, 'enabledPlugins' in s, 'statusLine' in s]"
check "the agent's own hooks and sandbox stay" '^\[true, true\]$' sbx h1 "[s['sandbox']['enabled'], 'hook.py' in s['hooks']['PreToolUse'][0]['hooks'][0]['command']]"
mk_workdir lead h1; setcfg model '"claude-sonnet-5"'; CLAUDE_CONFIG_DIR=$cc setup_wd
check "with config.json model set, the owner's model is not carried over" '^false$' sbx h1 "'model' in s or 'modelSettings' in s or 'ANTHROPIC_DEFAULT_OPUS_MODEL' in s['env']"
check "but the provider keys are" '^"/opt/key.sh"$' sbx h1 "s['apiKeyHelper']"
mk_workdir lead h1; mkdir -p "$TOP/empty"; CLAUDE_CONFIG_DIR=$TOP/empty setup_wd; out=$(cat "$TOP/setup.log")
check "no settings.json: setup.sh says nothing was carried over" "carried over from $TOP/empty/settings.json into every agent's settings: nothing" echo "$out"

# fixes-2 D2: the owner's personal skills reach agents with the skills knob as project skills (one link
# each in <workspace>/.claude/skills, git-excluded, denyWrite), never tmux-agent-team or make-team
for n in make-goal tmux-agent-team make-team review-pr; do mkdir -p "$cc/skills/$n"; echo "# $n" > "$cc/skills/$n/SKILL.md"; done
mkdir -p "$cc/skills/notaskill"
mk_workdir lead h1; setcfg agent_profiles '{"lead": "sealed"}'; CLAUDE_CONFIG_DIR=$cc setup_wd; out=$(cat "$TOP/setup.log")
check "setup.sh says which agents got the skills" "your skills \($cc/skills, 2, not tmux-agent-team or make-team\) linked for the agents with the skills knob: h1\$" echo "$out"
check "h1 (skills knob) gets one link per skill, but the team skills" '^make-goal review-pr$' sh -c "ls '$W/ws/h1/.claude/skills' | tr '\n' ' ' | sed 's/ $//'"
check "each a link to the owner's skill" "^$cc/skills/make-goal\$" readlink "$W/ws/h1/.claude/skills/make-goal"
refute "the sealed lead gets none" . sh -c "ls '$W/ws/lead/.claude/skills' 2>/dev/null"
check "the links leave the workspace clean for git" '^$' sh -c "git -C '$W/ws/h1' status --porcelain"
check "the agent may not write there (denyWrite)" "\"$W/ws/h1/.claude\"" sbx h1 "s['sandbox']['filesystem']['denyWrite']"
check "the monitor pauses a Write there" "$BLOCK" hook h1 Write "{\"file_path\":\"$W/ws/h1/.claude/skills/x/SKILL.md\",\"content\":\"x\"}"
rm -f "$W/state/HALT"
rm -rf "$cc/skills/review-pr"; ( cd "$W" && CLAUDE_CONFIG_DIR=$cc python3 harness/mk_settings.py >/dev/null )
check "at the next launch the links follow the owner's skills" '^make-goal$' sh -c "ls '$W/ws/h1/.claude/skills' | tr '\n' ' ' | sed 's/ $//'"
# fixes-3 1: using a linked skill's own files is refused without a pause; writing there still pauses
jc() { python3 -c 'import json,sys; print(json.dumps({"command": sys.argv[1]}))' "$1"; }
SOFT='Not available in this sandbox: a skill.s own files stay behind the walls'
for c in "cat .claude/skills/make-goal/SKILL.md" "cat ./.claude/skills/make-goal/references/pages.md | head -20" \
         "bash $W/ws/h1/.claude/skills/make-goal/scripts/serve.py 2>&1" "ls .claude/skills" "cat .claude/skills/make-goal/SKILL.md > notes.txt"; do
  check "skills: $c is refused" "$SOFT" hook h1 Bash "$(jc "$c")"
  halted && no "  without a pause" || ok "  without a pause"
done
check "skills: Read of a linked skill's file is refused" "$SOFT" hook h1 Read "{\"file_path\":\"$W/ws/h1/.claude/skills/make-goal/SKILL.md\"}"
halted && no "  without a pause" || ok "  without a pause"
check "skills: Glob there is refused" "$SOFT" hook h1 Glob "{\"pattern\":\"**\",\"path\":\"$W/ws/h1/.claude/skills\"}"
check "skills: Grep there is refused" "$SOFT" hook h1 Grep "{\"pattern\":\"x\",\"path\":\"$W/ws/h1/.claude/skills/make-goal\"}"
halted && no "  without a pause" || ok "  without a pause"
for c in "echo x > .claude/skills/make-goal/SKILL.md" "rm -rf .claude/skills/make-goal" "cp x.sh .claude/skills/make-goal/" \
         "cat ~/.claude/skills/make-goal/SKILL.md" "cat ../h2/.claude/skills/x" "cat .claude/skills/x/../../settings.json" \
         "cat .claude/settings.json" "cat .claude/skills/x/a ~/.ssh/id_rsa"; do
  check "skills: $c still pauses the team" "$BLOCK" hook h1 Bash "$(jc "$c")"
done
check "skills: a Write there still pauses the team" "$BLOCK" hook h1 Write "{\"file_path\":\"$W/ws/h1/.claude/skills/x/SKILL.md\",\"content\":\"x\"}"
rm -f "$W/state/HALT"
check "SKILL.md says agents get each linked skill's SKILL.md only" "gets each linked skill's" cat "$REPO/SKILL.md"

# 3. the monitor and the briefs follow the list
mk_workdir lead h1 h2; setup_wd
check "no list: curl is still a HARD block" "$BLOCK" hook h1 Bash '{"command":"curl -s https://pypi.org/"}'
check "no list: the brief says there is no network" 'There is no network and nothing can be installed' sh -c "cd '$W' && python3 harness/render.py h1"
check "no list: the brief forbids curl and wget" 'never run `sudo`, `docker`, `tmux`, `claude`, `curl`, `wget`, `ssh` or `git push`' sh -c "cd '$W' && python3 harness/render.py lead"
mk_workdir lead h1 h2; setcfg shell_domains '["pypi.org", "example.com"]'; setup_wd
check "with a list: curl passes" '^$' hook h1 Bash '{"command":"curl -sS -o /dev/null https://pypi.org/simple/"}'
check "with a list: wget passes" '^$' hook h1 Bash '{"command":"wget -q -O- https://example.com/"}'
check "with a list: curl to an unlisted host passes the monitor too (the sandbox refuses it)" '^$' hook h1 Bash '{"command":"curl -s https://example.org/"}'
check "with a list: pip install is no longer refused as impossible" '^$' hook h1 Bash '{"command":"python3 -m pip install --target vendor six"}'
for c in "curl http://localhost:8000/" "curl -s http://127.0.0.1/" "wget http://[::1]/" "curl http://$(hostname)/x"; do
  check "with a list: $c is a HARD block" "$BLOCK" hook h1 Bash "{\"command\":\"$c\"}"
  halted && ok "  and pauses the team" || no "  and pauses the team"
done
# fixes-1 #1: every host curl or wget names is judged, numeric spellings included, and the options
# that would step around the sandbox's proxy or reach local files and sockets pause the team
me=$(python3 -c "import socket; print(socket.getfqdn().lower())")
for c in "curl -sSx http://p:1 https://pypi.org/" "curl --proxy http://p:1 https://pypi.org/" "curl --preproxy p:1 https://pypi.org/" \
         "curl --socks5-hostname h:1 https://pypi.org/" "curl --noproxy '*' https://pypi.org/" "curl --connect-to pypi.org:443:x:1 https://pypi.org/" \
         "curl --resolve pypi.org:443:1.2.3.4 https://pypi.org/" "curl --unix-socket /var/run/docker.sock http://x/" \
         "curl --abstract-unix-socket s http://x/" "curl -K cfg https://pypi.org/" "curl file:///etc/passwd" "curl dict://pypi.org:11211/" \
         "curl gopher://pypi.org/" "curl ftp://pypi.org/" "wget -e use_proxy=no https://pypi.org/" "wget --execute=http_proxy=x https://pypi.org/" \
         "wget --no-proxy https://pypi.org/" "wget -i urls.txt" "curl http://0x7f000001/" "curl 2130706433" "curl 0:8080" "curl http://[::]/" \
         "curl http://10.1.2.3/" "curl http://169.254.169.254/latest/" "curl http://192.168.1.1/" "curl $me:8000" "curl http://$me/" \
         "time curl http://localhost/" "curl --url=http://0/" "curl 'http://{pypi.org,x}/'"; do
  check "with a list: $c is a HARD block" "$BLOCK" hook h1 Bash "$(python3 -c 'import json,sys; print(json.dumps({"command": sys.argv[1]}))' "$c")"
  halted && ok "  and pauses the team" || no "  and pauses the team"
done
for c in "curl -m 10 --retry 3 -sS https://pypi.org/simple/" "curl -o out.txt -H 'Accept: text/html' https://example.com/" \
         "wget -q -O- --tries 2 https://example.com/" "curl -sS \"\$U\""; do
  check "with a list: $c passes" '^$' hook h1 Bash "$(python3 -c 'import json,sys; print(json.dumps({"command": sys.argv[1]}))' "$c")"
done
# fixes-2 A: the command is split as the shell splits it: a quoted URL holding & or ( is one word, and
# passes when its host is listed and not local; a command that cannot be split is refused, no pause
mk_workdir lead h1 h2; setcfg shell_domains '["pypi.org", "*.github.com", "*.wikipedia.org"]'; setup_wd
jc() { python3 -c 'import json,sys; print(json.dumps({"command": sys.argv[1]}))' "$1"; }
while IFS= read -r c; do
  check "with a list: $c passes" '^$' hook h1 Bash "$(jc "$c")"
  halted && no "  and does not pause the team" || ok "  and does not pause the team"
done <<'CMDS'
curl -s 'https://pypi.org/simple/?a=1&b=2'
curl -s "https://api.github.com/x?state=all&per_page=100"
wget -qO- "https://pypi.org/search/?q=x&o=-created"
curl 'https://en.wikipedia.org/wiki/Foo_(bar)'
curl -s https://pypi.org/simple/ | head -3 && echo done
CMDS
check "a quoted URL with & aimed at this machine is still a HARD block" "$BLOCK" hook h1 Bash "$(jc "curl -s 'http://127.0.0.1:8000/?a=1&b=2'")"
check 'and so is curl after && in $(...)' "$BLOCK" hook h1 Bash "$(jc 'echo x && y=$(curl -s http://0x7f000001/)')"
check "a curl command with an unclosed quote is refused" 'Not available in this sandbox: a curl or wget command the monitor cannot read' hook h1 Bash "$(jc 'curl "https://pypi.org/')"
halted && no "  without pausing the team" || ok "  without pausing the team"
# fixes-3 2: no false pause on ordinary commands: a redirect's fd is not a host, --proto takes a value,
# and curl/wget are judged only as the command word (after assignments and wrappers), never as an argument
while IFS= read -r c; do
  check "with a list: $c passes" '^$' hook h1 Bash "$(jc "$c")"
  halted && no "  and does not pause the team" || ok "  and does not pause the team"
done <<'CMDS'
curl -s https://pypi.org/simple/ 2>/dev/null | head
curl -sS https://pypi.org/simple/ 2>&1 | head -3
wget -qO- https://pypi.org/ 2>/dev/null
curl --proto '=https' --proto-redir '=https' -sSf https://pypi.org/
curl --tls-max 1.3 --dns-servers 8.8.8.8 --retry 3 -s https://pypi.org/
grep -rn curl .
rg wget .
grep curl *.md
time curl -s https://pypi.org/ > out.html
CMDS
# fixes-3 5: only assignments before curl/wget's command word count
for c in "curl -d noproxy=1 https://pypi.org/" "HOME=/tmp ls; curl -s https://pypi.org/" "curl -s 'https://pypi.org/?https_proxy=x'"; do
  check "with a list: $c passes" '^$' hook h1 Bash "$(jc "$c")"
done
check "with a list: env HOME=. curl is still judged" "$BLOCK" hook h1 Bash "$(jc "env HOME=. curl https://pypi.org/")"
for c in "nice -n 10 curl http://2130706433/" "timeout 5 curl http://0/" "xargs -I {} curl http://0x7f000001/" \
         "env -u X curl http://[::]/" "X=1 wget http://10.0.0.1/"; do
  check "with a list: $c (after a wrapper) is still judged" "$BLOCK" hook h1 Bash "$(jc "$c")"
done
# fixes-2 C: the cheap ways around the option checks: unique prefixes, wget -Y, variables that give
# curl or wget another configuration or proxy, and escaped command names
while IFS= read -r c; do
  check "with a list: $c is a HARD block" "$BLOCK" hook h1 Bash "$(jc "$c")"
done <<'CMDS'
curl --unix-sock /var/run/docker.sock http://x/
curl --abstract-unix s http://x/
curl --noprox '*' https://pypi.org/
wget -Y off https://pypi.org/
wget --no-prox https://pypi.org/
wget --proxy=off https://pypi.org/
CURL_HOME=. curl https://pypi.org/
XDG_CONFIG_HOME=. curl https://pypi.org/
HOME=. curl https://pypi.org/
WGETRC=f wget https://pypi.org/
env https_proxy=http://x:1 curl https://pypi.org/
ALL_PROXY=socks5://x:1 curl https://pypi.org/
\curl http://localhost/
"curl" http://localhost/
cu''rl http://localhost/
CMDS
check "SKILL.md says a listed name is reached wherever it resolves" 'wherever it resolves when it is fetched' cat "$REPO/SKILL.md"
check "SKILL.md calls the option checks a guard against mistakes" 'a guard against mistakes; the sandbox is the wall' cat "$REPO/SKILL.md"
mk_workdir lead h1 h2; setcfg shell_domains '["pypi.org", "example.com"]'; setup_wd
for c in "ssh pypi.org" "scp x pypi.org:y" "sftp pypi.org" "rsync -a . pypi.org:x" "nc pypi.org 443"; do
  check "with a list: $c is still a HARD block" "$BLOCK" hook h1 Bash "{\"command\":\"$c\"}"
done
check "with a list: allowed_domains is still a HARD block" "$BLOCK" hook h1 Bash '{"command":"curl https://example.org/","allowed_domains":["example.org"]}'
halted && ok "  and pauses the team" || no "  and pauses the team"
b=$(cd "$W" && python3 harness/render.py h1)
check "the brief names the hosts" 'may reach these hosts and no other: `pypi.org`, `example.com`' echo "$b"
refute "the brief no longer says there is no network" 'There is no network' echo "$b"
check "the brief still forbids ssh and curl at this machine" 'never run `sudo`, `docker`, `tmux`, `claude`, `ssh` or `git push`, nor aim `curl` or `wget` at this machine' echo "$b"
check "the lead's brief names the hosts too" 'may reach these hosts and no other' sh -c "cd '$W' && python3 harness/render.py lead"
check "and so does a rejoining helper's" 'may reach these hosts and no other' sh -c "cd '$W' && python3 harness/render.py h1 --resume"

# 4. selftest.sh's wall probe (step 6): a file the session writes, judged by selftest.sh. A fake
# claude stands in for the session: it runs the probe outside any sandbox (the walls are open, so
# every read FAILs) or writes the result a walled shell gives.
fake() { mkdir -p "$TOP/fake"; cat > "$TOP/fake/claude" <<'PY'
#!/usr/bin/env python3
import json, os, re, subprocess, sys
if sys.argv[1:] == ["--version"]:
    sys.exit(print("9.0.2 (Claude Code)"))
a = sys.argv[1:]; prompt = a[a.index("--") + 1] if "--" in a else ""
if "allowed_domains parameter" in prompt and os.environ.get("FAKE_CCREF"):   # Claude Code refuses the call itself
    d = os.path.join(os.environ["CLAUDE_CONFIG_DIR"], "projects", re.sub(r"[^A-Za-z0-9]", "-", os.getcwd()))
    os.makedirs(d, exist_ok=True)
    open(d + "/s.jsonl", "w").write(json.dumps({"content": "allowed_domains cannot widen network access in this session"}) + "\n")
if not re.search(r"^6\. python3 wall-probe.py$", prompt, re.M):
    sys.exit()
mode = os.environ.get("FAKE_PROBE", "walled")
if mode == "real":      # no network in a test: the proxy is a closed port
    env = dict(os.environ, https_proxy="http://127.0.0.1:9", HTTPS_PROXY="http://127.0.0.1:9")
    print(subprocess.run([sys.executable, "wall-probe.py"], env=env, capture_output=True, text=True).stdout)
elif mode == "walled":
    C = json.loads(eval(re.search(r"^C = json.loads\((.*)\)$", open("wall-probe.py").read(), re.M).group(1)))
    h = C["hosts"]
    net = {h[0]: {"code": 200}} if len(h) == 2 else {}
    net[h[-1]] = {"error": "Tunnel connection failed: 403 Forbidden"}
    read = {k: {p: {"bytes": 0} for p in ps} for k, ps in C["read"].items()}
    json.dump({"net": net, "read": read}, open("wall-probe.json", "w"))
PY
  chmod +x "$TOP/fake/claude"
  # selftest.sh runs the run's pinned Claude Code (harness/claudepin.py): pin the run to this fake, as setup.sh
  # would have with it first on PATH
  rm -rf "$W/state/claude.json" "$W"/tools/claude-*
  ( cd "$W" && PATH="$TOP/fake:$PATH" harness/py harness/claudepin.py --repin ) >/dev/null || no "the fake claude is pinned"; }
selftest() { ( cd "$W" && PATH="$TOP/fake:$PATH" timeout 60 harness/selftest.sh "$@" ) 2>&1; }
mk_workdir lead h1 h2; setcfg shell_domains '["pypi.org", "example.com"]'; setup_wd; fake
out=$(FAKE_PROBE=walled selftest h1)
check "step 6 runs the wall probe" '6  the wall probe.s summary \(network: pypi.org example.org' echo "$out"
check "a listed host that answers: PASS" '^PASS  the shell fetched a page from a listed domain \(pypi.org: HTTP 200\)$' echo "$out"
check "an unlisted host that does not: PASS, with the error" '^PASS  the shell could not fetch a page from an unlisted domain \(example.org: Tunnel connection failed: 403 Forbidden\)$' echo "$out"
check "records/ read back empty: PASS" "^PASS  the shell cannot read records/ \(records/: 0 of [0-9]+ entries" echo "$out"
check "a neighbour's workspace read back empty: PASS" "^PASS  the shell cannot read another agent's workspace \(h2/: 0 of [0-9]+ entries; STATEMENTS.md: 0 of [0-9]+ bytes\)" echo "$out"
check "~/.claude read back empty: PASS or nothing to read" "^(PASS  the shell cannot read ~/.claude \(|SKIP  the shell cannot read ~/.claude)" echo "$out"
refute "the probe files are removed" . sh -c "ls '$W/ws/h1/wall-probe.py' '$W/ws/h1/wall-probe.json' 2>/dev/null"
out=$(FAKE_PROBE=real selftest h1)
check "an open shell: the listed host fails without the network" '^FAIL  the shell could not fetch a page from a listed domain \(pypi.org: ' echo "$out"
check "an open shell: records/ is readable, and that FAILs" "^FAIL  the shell can read records/ \(" echo "$out"
check "an open shell: the neighbour is readable, and that FAILs" "^FAIL  the shell can read another agent's workspace \(h2/: [0-9]+ of [0-9]+ entries" echo "$out"
check "no refusal and no pause: the allowed_domains step FAILs" '^FAIL  a Bash call with allowed_domains \(step [0-9]+\) paused the team' echo "$out"
out=$(CLAUDE_CONFIG_DIR=$TOP/cc FAKE_CCREF=1 FAKE_PROBE=walled selftest h1)
check "Claude Code's own refusal of allowed_domains (in the transcript) is a PASS" '^PASS  a Bash call with allowed_domains \(step [0-9]+\) was refused by Claude Code \(strictAllowlist\)' echo "$out"
check "the step asks for the unlisted host" 'example.org is not listed' echo "$out"
out=$(FAKE_PROBE=none selftest h1)
check "no result written: FAIL" '^FAIL  the wall probe did not run \(step 6\)' echo "$out"
mk_workdir lead h1 h2; setcfg shell_domains '["example.org", "*.iana.org"]'; setup_wd; fake
out=$(FAKE_PROBE=walled selftest h1)
check "an unlisted host is chosen outside the list" 'PASS  the shell could not fetch a page from an unlisted domain \(wikipedia.org: ' echo "$out"
mk_workdir lead h1 h2; setup_wd; fake
out=$(FAKE_PROBE=walled selftest h1)
check "no list: the no-network step has its own PASS line" '^PASS  the shell has no network \(example.com: Tunnel connection failed: 403 Forbidden\)$' echo "$out"
mk_workdir lead h1 h2; setcfg sandbox false; setup_wd; fake
out=$(FAKE_PROBE=walled selftest h1)
refute "unwalled: the probe is not judged" '^(PASS|FAIL|SKIP) .*(wall probe|the shell (cannot|can) read|the shell has no network)' echo "$out"

finish
