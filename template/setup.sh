#!/bin/bash
# One-time setup: task toolchain, central repository, one workspace per agent, agent settings.
# Safe to run again: it adds what is missing (a workspace for an agent added to config.json).
set -eu
R=$(cd "$(dirname "$0")" && pwd); cd "$R"
cfg() { "$R/harness/py" "$R/harness/cfg.py" "$1"; }
for t in tmux git uv bwrap claude; do command -v $t >/dev/null || { echo "missing: $t"; exit 1; }; done
# checked before anything is created (harness/py runs these on a Python uv finds: tools/py comes next)
"$R/harness/py" harness/profiles.py --check || { echo "fix profile / agent_profiles / sandbox in config.json"; exit 1; }
# Where the run's files go (config.json "paths", or TEAM_STATE_DIR, TEAM_BOARD_DB, ...: harness/conf.py),
# pinned now so that the run finds them again; and the other settings, checked.
"$R/harness/py" harness/conf.py --pin || { echo "fix the settings in config.json (harness/py harness/conf.py --show lists them)"; exit 1; }
CONF=$("$R/harness/py" harness/conf.py --sh) || exit 1; eval "$CONF"
SEED_REPO=$("$R/harness/py" -c "import json; print(json.load(open('config.json'))['task'].get('seed_repo') or '')")
SEED_REF=$("$R/harness/py" -c "import json; print(json.load(open('config.json'))['task'].get('seed_ref') or 'HEAD')")
[ -n "$SEED_REPO" ] || [ -f task/seed/STATEMENTS.md ] || { echo "task/seed/STATEMENTS.md is missing: describe the statements there"; exit 1; }
"$R/harness/py" -c "import json,sys; v=json.load(open('config.json')).get('stall_min', 0)
sys.exit(0 if type(v) in (int, float) and v >= 0 else 1)" || { echo "config.json: stall_min must be a number of minutes, 0 or more (0 switches it off)"; exit 1; }
mkdir -p "$RECORDS" "$STATE/removed" "$STATE/ci" "$WSDIR" "$TOOLS/bin" "$(dirname "$BOARD")"
"$R/harness/py" harness/sink.py init    # the run's id at the record sink (config.json "record_sink"), made once
# harness/py, bin/team and a task's install.sh find the tools at tools/: a link, when they are elsewhere
if [ "$TOOLS" != "$R/tools" ]; then
  [ -L "$R/tools" ] || [ ! -e "$R/tools" ] || { echo "tools/ exists here, but the tools location is $TOOLS: remove tools/ first"; exit 1; }
  ln -sfn "$TOOLS" "$R/tools"
fi
# The run's Claude Code version (config.json "claude_version"; default: the one on PATH now), recorded once in
# $STATE/claude.json with its binary linked into the tools folder: every session of the run runs it (claudepin.py)
"$R/harness/py" harness/claudepin.py --setup || exit 1
# The work directory's own Python, set up by uv: one uv finds on this machine (3.10 or newer) or,
# when there is none, one it downloads into tools/python. Everything below, the gateway, the
# monitor, team and the agents' python3 run on it, so nothing depends on a system python3.
export UV_PYTHON_INSTALL_DIR="$TOOLS/python"
[ -x "$TOOLS/py/bin/python" ] || uv venv -q --python '>=3.10' "$TOOLS/py" || { echo "uv could not set up a Python in $TOOLS/py"; exit 1; }
for n in python python3; do printf '#!/bin/sh\nexec "%s/py/bin/python" "$@"\n' "$TOOLS" > "$TOOLS/bin/$n"; chmod +x "$TOOLS/bin/$n"; done
# a tools folder that is shared remembers that the task's tools are in it
[ -x task/install.sh ] && [ ! -e "$STATE/installed" ] && [ ! -e "$TOOLS/.installed" ] && { TEAM_TOOLS="$TOOLS" task/install.sh; touch "$STATE/installed" "$TOOLS/.installed"; }

# central repository seeded with the task; direct pushes are refused
if [ ! -d "$CENTRAL" ]; then
  git init -q --bare -b main "$CENTRAL"
  T=$(mktemp -d)
  if [ -n "$SEED_REPO" ]; then
    # task.seed_repo: start from a commit of an existing repository (task.seed_ref, default HEAD),
    # history included, so that the result can be fetched back into it as a branch. The files
    # in task/seed/ are laid over it. Fetched with your own Git settings; the rest runs without them.
    git -C "$CENTRAL" fetch -q --no-tags "$SEED_REPO" "$SEED_REF" || { echo "cannot fetch $SEED_REF from $SEED_REPO (task.seed_repo, task.seed_ref)"; rm -rf "$CENTRAL" "$T"; exit 1; }
    SRC=$(git -C "$CENTRAL" rev-parse FETCH_HEAD)
    export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
    git -C "$CENTRAL" worktree add -q --detach "$T/w" "$SRC"
    [ -d task/seed ] && cp -r task/seed/. "$T/w/"
    ( cd "$T/w"; git add -A
      git diff --cached --quiet || git -c user.name=boss -c user.email=boss@team.local commit -q -m "Seed: statements and frozen files" )
    git -C "$CENTRAL" update-ref refs/heads/main "$(git -C "$T/w" rev-parse HEAD)"
    git -C "$CENTRAL" worktree remove --force "$T/w"; git -C "$CENTRAL" worktree prune
    git -C "$CENTRAL" cat-file -e main:STATEMENTS.md 2>/dev/null || { echo "STATEMENTS.md is neither in $SEED_REPO at $SEED_REF nor in task/seed/: describe the statements there"; rm -rf "$CENTRAL" "$T"; exit 1; }
    echo "$SRC" > "$STATE/source_sha"
  else
    export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
    cp -r task/seed/. "$T/"; ( cd "$T"; git init -q -b main; git add -A
      git -c user.name=boss -c user.email=boss@team.local commit -q -m "Seed: statements and frozen files"
      git push -q "$CENTRAL" main )
  fi
  rm -rf "$T"
  printf '#!/bin/sh\necho "direct pushes are refused: use team push / team mr" >&2\nexit 1\n' > "$CENTRAL/hooks/pre-receive"
  chmod +x "$CENTRAL/hooks/pre-receive"
  git -C "$CENTRAL" rev-parse main > "$STATE/seed_sha"
fi
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
for a in $(cfg agents); do
  [ -d "$WSDIR/$a" ] && continue
  git clone -q "$CENTRAL" "$WSDIR/$a"
  ( cd "$WSDIR/$a"; git checkout -q -b agent/$a; git config user.name $a; git config user.email $a@team.local
    mkdir -p .gw/req .gw/resp
    # the spool and the stub dotfiles the sandbox shows inside a workspace are not part of the work
    printf '.gw/\n/.*\n!/.gitignore\n' >> .git/info/exclude )
done
chmod +x bin/* harness/*.sh *.sh
"$R/harness/py" harness/mk_settings.py
# task.final_check, when the task has one: fixed from here on (harness/exam.py)
"$R/harness/py" harness/exam.py --pin | grep -v '^final check: none' || true
"$R/harness/py" harness/exam.py --check || exit 1
echo "setup complete. next: harness/test_gateway.sh, harness/selftest.sh, then ./launch.sh"
