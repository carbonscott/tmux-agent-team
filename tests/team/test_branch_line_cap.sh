#!/bin/bash
# The branch line when its walk passes its cap (gateway.py BRANCH_CAP) without finding a commit of the
# agent's own: it never says "0 commits" then, as it cannot know. The case: main moved on by more than
# BRANCH_HINTS first-parent commits since the agent last fetched, and the agent's history holds more than
# BRANCH_CAP of main's older commits, so no hint stops the walk.
. "$(dirname "$0")/../lib.sh"
CAP=$(sed -n 's/^BRANCH_CAP = \([0-9]*\).*/\1/p' "$REPO/template/harness/gateway.py")
HINTS=$(sed -n 's/^BRANCH_HINTS = \([0-9]*\).*/\1/p' "$REPO/template/harness/gateway.py")
line() { as "$1" team status | grep '^your branch:'; }
# grow <n>: n commits on central.git's main, each on the last (git commit-tree, as a merge job's would be)
grow() { python3 - "$W/central.git" "$1" <<'PY'
import subprocess, sys
git = lambda *a, **k: subprocess.run(["git", "--git-dir", sys.argv[1], *a], capture_output=True, text=True, check=True, **k).stdout.strip()
head = git("rev-parse", "refs/heads/main"); tree = git("rev-parse", head + "^{tree}")
env = {"GIT_AUTHOR_NAME": "lead", "GIT_AUTHOR_EMAIL": "lead@team.local", "GIT_COMMITTER_NAME": "lead",
       "GIT_COMMITTER_EMAIL": "lead@team.local", "PATH": "/usr/bin:/bin"}
for i in range(int(sys.argv[2])):
    head = git("commit-tree", tree, "-p", head, "-m", "main %d" % i, env=env)
git("update-ref", "refs/heads/main", head)
PY
}
mk_workdir lead h1 h2; setup_wd; launch >/dev/null 2>&1; start_gateway
grow $((CAP + 5))
as h1 sh -c 'git fetch -q origin main && git merge -q --ff-only origin/main'      # h1 takes main: CAP + 6 commits
check "h1 holds main's commits only: the line says 0 commits" '^your branch: 0 commits not on main$' line h1
grow $((HINTS + 1))                                   # main moves on; h1 does not fetch
out=$(line h1)
refute "past the cap with no commit of its own found: the line does not say 0 commits" '^your branch: 0 commits' echo "$out"
check "it says what it found, and that it did not count further" "^your branch: no commit of yours alone among the newest $CAP; older ones were not counted\$" echo "$out"
check "team wait (only with work) shows no line for it" '^you: h1$' sh -c "cd '$W/ws/h1' && PATH='$W/bin:$PATH' team wait 1 | head -1"
refute "and no 0 there either" '^your branch: 0' sh -c "cd '$W/ws/h1' && PATH='$W/bin:$PATH' team wait 1"
stop_gateway; finish
