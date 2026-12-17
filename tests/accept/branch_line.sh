#!/bin/bash
# Acceptance: an agent is told about its own unsubmitted work ("your branch:" in team status, team wait and
# the brief after a compaction), and the line never rides on a refusal.
. "$(dirname "$0")/../lib.sh"
hookcmd() { python3 -c "import json, sys; print(json.load(open(sys.argv[1]))['hooks']['SessionStart'][0]['hooks'][0]['command'])" "$W/harness/settings/$1.json"; }
mk_workdir lead h1 h2; setup_wd; launch >/dev/null 2>&1; start_gateway
check "team status, nothing unsubmitted: 0 commits" '^your branch: 0 commits not on main$' as h1 team status
refute "team wait, nothing unsubmitted: no line" '^your branch:' as h1 team wait 1
as h1 sh -c 'mkdir -p out && echo ok > out/a.txt && git add -A out && GIT_COMMITTER_DATE="$(( $(date +%s) - 11520 )) +0000" git commit -q -m a
  echo ok > out/b.txt && git add -A out && git commit -q -m b'
check "team status: 2 commits, the oldest 3 h 12 min old" '^your branch: 2 commits not on main, the oldest 3 h 1[12] min old' as h1 team status
check "team wait: the same line" '^your branch: 2 commits not on main, the oldest 3 h' as h1 team wait 1
check "the brief after a compaction holds it" '^your branch: 2 commits not on main' sh -c "echo '{\"source\": \"compact\"}' | sh -c \"\$(W='$W'; $(declare -f hookcmd); hookcmd h1)\""
as h1 team mr "a and b" >/dev/null 2>&1 && ok "team mr lands them" || no "team mr lands them"
check "then 0 commits not on main" '^your branch: 0 commits not on main$' as h1 team status
as h2 sh -c 'mkdir -p out && echo no > out/c.txt && git add -A out && git commit -q -m c && team mr c' >/dev/null 2>&1
check "a rejected merge keeps the count" '^your branch: 1 commit not on main' as h2 team status
echo $(( $(date +%s) - 5 )) > "$W/state/deadline"
refute "time up: no line in the refusal" 'your branch:' as h2 team status
check "no reply with a non-zero exit status carries the line" '^0$' python3 -c "
import json, re; print(sum(1 for l in open('$W/records/gateway.jsonl') for r in [json.loads(l)]
          if re.search(r'(?m)^\s*your branch:', r.get('out') or '') and str(r.get('code')) not in ('0', 'None')))"
finish
