"""Write harness/settings/<agent>.json: the monitor hooks and the shell sandbox for each agent.
Its hooks: PreToolUse (hook.py, the monitor), PermissionDenied (denied.py), Stop (keepgoing.py)
and SessionStart with matcher compact (rebrief.py: the brief and `team status` after a compaction; one
hook per part of the brief, as Claude Code shows at most 10,000 units of each hook's output, and one spare).

Claude Code specific. The sandbox hides (denyRead) the harness, the records, the state, the task
files and the other agents' workspaces, and in the home directory everything except:
- the folders on the path from the home directory down to this work directory (their other
  entries are hidden; when this folder is not under the home directory, nothing is on the path);
- SHELL_DOTS, the few entries under the home directory's dot-folders that a shell and its tools
  need (the shell's own start files, user-installed programs, the uv and pip caches), plus
  config.json: extra_readable_home_paths;
- shell-snapshots/ inside Claude Code's config folder (~/.claude, or $CLAUDE_CONFIG_DIR):
  Claude Code starts every Bash command by sourcing a file from there. Every other entry of that
  folder (history.jsonl, projects/, settings, credentials) is hidden.
Only entries that exist when this runs can be named, so launch.sh runs it again before every
launch. Add machine-specific extras in config.json: extra_private_paths.

config.json "sandbox": false (an unwalled run) writes the same settings with the sandbox's
"enabled" set to false: the hooks and the environment stay, and nothing hides files or the
network from the shell any more. Only exactly false does that (profiles.sandbox_on).

config.json "journey": false also hides BOSS.md (the boss's plan) from the agents' shells; by default
the gateway puts the plan on the board for every agent instead (see gateway.py, journey). The
planning pages, plan.page/ (the user's interview answers, the draft), are hidden in every mode.

The network: config.json "shell_domains" (conf.shell_domains) is the sandbox's allowedDomains for
every agent, and strictAllowlist is always on, so no host outside that list opens, not even one a
command asks for (the Bash tool's allowed_domains) or one the auto-mode classifier would allow.

The owner's Claude Code state stays out of the agents' sessions: auto memory is off (the settings
key and the environment variable), the owner's CLAUDE.md in Claude Code's config folder is
excluded (claudeMdExcludes), and the skills that start teams (SKILL_OFF) are turned off. Agents start
with --setting-sources project,local, so the owner's settings.json and skills do not load: what reaches
the model is carried over (carried()), and for agents with the skills knob each owner skill but SKILL_OFF
is linked into <workspace>/.claude/skills/ (link_skills()).

The compaction window: each agent's file has a top-level "autoCompactWindow", config.json compact_window or the
agent's own in agent_compact_windows (conf.compact_window). A per-model autoCompactWindow in the same file would
beat it, so carried() drops that key from every modelSettings entry it copies (the entries' other keys stay).
"""
import json
import os
import re
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import claudepin  # noqa: E402
import conf  # noqa: E402
import profiles  # noqa: E402

R = conf.R
cfg = conf.cfg()
_P = conf.paths()
WSDIR, STATE, RECDIR, BOARD, TOOLS, CENTRAL = (_P["workspaces"], _P["state"], _P["records"], _P["board"],
                                               _P["tools"], _P["central"])
HOME = os.path.expanduser("~")
PY = TOOLS + "/py/bin/python"    # the work directory's own Python (setup.sh, through uv)
if not os.path.exists(PY):
    PY = sys.executable
# What a sandboxed shell may read under the home directory's dot-entries, as paths relative to
# it. Everything else that starts with a dot there (.ssh, .aws, .config, .gitconfig, .claude.json,
# histories, the rest of .local and .cache, anything new) is hidden. ~/.gitconfig is among the
# hidden: Git treats a global config it cannot open as fatal, so the agents' environment points
# Git at an empty one (GIT_CONFIG_GLOBAL below; each workspace has its own user.name).
SHELL_DOTS = [".bashrc", ".profile", ".bash_profile", ".bash_logout",   # read when a shell starts
              ".local/bin", ".local/lib",   # programs and Python packages installed for the user
              ".local/share/uv",            # Pythons and tools installed by uv (~/.local/bin links here)
              ".local/share/claude",        # Claude Code's own program: the shell's rg function runs it
              ".cache/uv", ".cache/pip"]    # package caches
SHELL_DOTS += [os.path.relpath(os.path.join(HOME, os.path.expanduser(p)), HOME)
               for p in cfg.get("extra_readable_home_paths", [])]
CLAUDE_DIR = os.path.abspath(os.environ.get("CLAUDE_CONFIG_DIR") or os.path.join(HOME, ".claude"))
CLAUDE_KEEP = ["shell-snapshots"]   # sourced at the start of every Bash command
# The owner's own instructions, loaded into every session of theirs: not into an agent's
# and the user-level rules Claude Code loads beside it (<config dir>/rules/*.md, every project), as globs
CLAUDE_MDS = sorted({os.path.join(CLAUDE_DIR, "CLAUDE.md"), os.path.realpath(os.path.join(CLAUDE_DIR, "CLAUDE.md")),
                     os.path.join(CLAUDE_DIR, "rules/**"), os.path.join(os.path.realpath(CLAUDE_DIR), "rules/**")})
SKILL_OFF = ["tmux-agent-team", "make-team"]     # an agent may not start a team of its own
# Agents start with --setting-sources project,local (run-agent.sh), so the owner's settings.json is not
# loaded: none of its permissions, hooks, sandbox, statusLine or plugins reach them. What a session needs
# to reach the model the way the owner's own sessions do is carried over from it into each agent's
# settings: the model (and its modelSettings) when config.json "model" is empty, and the keys that choose
# the provider or authenticate (CARRY, and CARRY_ENV in its "env"). Nothing else.
CARRY = ["apiKeyHelper", "awsAuthRefresh", "awsCredentialExport", "gcpAuthRefresh", "forceLoginMethod",
         "forceLoginOrgUUID"]
# Never a secret: a settings "env" value reaches the agent's shell (printenv would show it). The keys
# whose value is a credential (SECRET_ENV, and any name that looks like one) are left out, with a warning.
SECRET_ENV = re.compile(r"ANTHROPIC_API_KEY|ANTHROPIC_AUTH_TOKEN|ANTHROPIC_CUSTOM_HEADERS|AWS_BEARER_TOKEN_BEDROCK|"
                        r".*(?:KEY|TOKEN|SECRET|PASSWORD|PASSWD|CREDENTIAL|COOKIE|SESSION).*", re.I)
CARRY_ENV = ["ANTHROPIC_BASE_URL",
             "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY",
             "CLAUDE_CODE_SKIP_BEDROCK_AUTH", "CLAUDE_CODE_SKIP_VERTEX_AUTH", "ANTHROPIC_BEDROCK_BASE_URL",
             "ANTHROPIC_VERTEX_BASE_URL", "ANTHROPIC_VERTEX_PROJECT_ID", "CLOUD_ML_REGION", "AWS_REGION",
             "AWS_PROFILE"]
CARRY_MODEL_ENV = ["ANTHROPIC_MODEL", "ANTHROPIC_DEFAULT_OPUS_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL",
                   "ANTHROPIC_DEFAULT_HAIKU_MODEL", "ANTHROPIC_SMALL_FAST_MODEL", "ANTHROPIC_CUSTOM_MODEL_OPTION",
                   "ANTHROPIC_CUSTOM_MODEL_OPTION_NAME", "ANTHROPIC_CUSTOM_MODEL_OPTION_DESCRIPTION"]


def user_skills():
    """The owner's personal skills (<config dir>/skills/<name>/SKILL.md), but the ones in SKILL_OFF."""
    top = os.path.join(CLAUDE_DIR, "skills")
    try:
        names = sorted(os.listdir(top))
    except OSError:
        return {}
    return {n: os.path.join(top, n) for n in names
            if n not in SKILL_OFF and not n.startswith(".") and os.path.isfile(os.path.join(top, n, "SKILL.md"))}


def link_skills(a, skills):
    """Give an agent with the skills knob the owner's personal skills as project skills: one link per
    skill in <workspace>/.claude/skills/ (git-excluded with every dot-entry, and denyWrite for the agent),
    since --setting-sources project,local leaves the user's own skills out. tmux-agent-team and make-team
    get no link. Links made by an earlier run are replaced; anything else there is left alone.
    Returns the names linked."""
    d = os.path.join(WSDIR, a, ".claude", "skills")
    if os.path.isdir(d):
        for n in os.listdir(d):
            p = os.path.join(d, n)
            if os.path.islink(p) and os.readlink(p).startswith(os.path.join(CLAUDE_DIR, "skills") + os.sep):
                os.unlink(p)
    if not skills or not os.path.isdir(os.path.join(WSDIR, a)):
        return []
    os.makedirs(d, exist_ok=True)
    done = []
    for n, src in skills.items():
        p = os.path.join(d, n)
        if not os.path.lexists(p):
            os.symlink(src, p)
            done.append(n)
    return done


def carried():
    """(top-level settings, env settings) to copy from the owner's settings.json, and their names."""
    try:
        u = json.load(open(os.path.join(CLAUDE_DIR, "settings.json")))
        u = u if isinstance(u, dict) else {}
    except (OSError, ValueError):
        u = {}
    env = u.get("env") if isinstance(u.get("env"), dict) else {}
    top = {k: u[k] for k in CARRY if k in u}
    keys = list(CARRY_ENV)
    if not cfg.get("model"):
        top.update({k: u[k] for k in ("model", "modelSettings") if k in u})
        keys += CARRY_MODEL_ENV
    if isinstance(top.get("modelSettings"), dict):
        # a model's own autoCompactWindow beats the top-level one the run sets (Claude Code: within one settings
        # file it replaces the top-level key for that model), so it is not carried; the entry's other keys are
        top["modelSettings"] = {m: ({k: v for k, v in e.items() if k != "autoCompactWindow"} if isinstance(e, dict) else e)
                                for m, e in top["modelSettings"].items()}
    ev = {k: str(env[k]) for k in keys if k in env and not SECRET_ENV.fullmatch(k)}
    secret = sorted(k for k in env if SECRET_ENV.fullmatch(k) and (k.startswith(("ANTHROPIC_", "AWS_", "CLAUDE_"))
                                                                   or k in ("GOOGLE_APPLICATION_CREDENTIALS",)))
    return top, ev, sorted(top) + ["env " + k for k in sorted(ev)], secret


def inside(p, root):
    return p == root or p.startswith(root + os.sep)


def hide_all_but(top, keep):
    """The entries to hide so that nothing under top can be read except the paths in keep and
    the folders on the way to them."""
    if any(inside(top, k) for k in keep):
        return []
    if not any(inside(k, top) for k in keep) or not os.path.isdir(top):
        return [top]
    out = []
    for n in sorted(os.listdir(top)):
        out += hide_all_but(os.path.join(top, n), keep)
    return out


def private_paths():
    claude_keep = [os.path.join(CLAUDE_DIR, k) for k in CLAUDE_KEEP]
    # what an agent must reach: the work directory, and its workspace, the repository and the
    # tools when their locations were given and lie under the home directory too
    out = hide_all_but(HOME, [R, WSDIR, CENTRAL, TOOLS, os.path.realpath(TOOLS)]
                       + [os.path.join(HOME, n) for n in SHELL_DOTS] + claude_keep)
    if not inside(CLAUDE_DIR, HOME) and os.path.isdir(CLAUDE_DIR):    # $CLAUDE_CONFIG_DIR elsewhere
        out += hide_all_but(CLAUDE_DIR, claude_keep)
    return out + list(cfg.get("extra_private_paths", []))


WALLED = profiles.sandbox_on(cfg)
RELAYS = conf.relays()
DOMAINS = conf.shell_domains()
os.makedirs(R + "/harness/settings", exist_ok=True)
private = private_paths()
# the board's own files and its archive's (and their folder), when the board is not inside the state folder (a
# location that was given): conf.board_files lists both
board_out = conf.board_guard()
# With "journey": false the boss's plan stays the boss's own: BOSS.md is hidden from the agents (hook.py
# guards its name as well). With the journey on, the gateway puts it on the board for everyone. Only a file
# that exists can be named: launch.sh runs this again before every launch.
plan_out = [R + "/BOSS.md"] if not conf.journey_on() and os.path.exists(R + "/BOSS.md") else []
# The planning pages (plan.page/: the draft with the BOSS.md text, the user's answers, every round)
# are the user's interview: hidden in every mode, journey or not. hook.py guards the name as well.
plan_out += [R + "/plan.page"] if os.path.exists(R + "/plan.page") else []
SINK = conf.sink()
board_out += conf.sink_private()     # config.json "record_sink": its token file is hidden too
HOOK_S = int(conf.timing("hook_timeout_s"))
CARRY_TOP, CARRY_ENVS, CARRIED, SECRETS = carried()
PINNED = claudepin.record() is not None
SKILLS = user_skills()
linked = {}


def rebrief_parts(a):
    """How many hooks the agent's brief needs after a compaction (rebrief.py --count), and one spare."""
    try:
        r = subprocess.run([PY, R + "/harness/rebrief.py", a, "--count"], capture_output=True, text=True,
                           timeout=60, stdin=subprocess.DEVNULL)
        n = int(r.stdout.split()[-1])
    except (OSError, subprocess.SubprocessError, ValueError, IndexError):
        n = 1
    return max(1, n) + 1


for a in cfg["agents"]:
    others = [x for x in cfg["agents"] if x != a]
    hook = "%s %s/harness/" % (PY, R)
    nparts = rebrief_parts(a)
    s = {
        "hooks": {
            "PreToolUse": [{"matcher": "*", "hooks": [{"type": "command", "command": hook + "hook.py " + a, "timeout": HOOK_S}]}],
            "PermissionDenied": [{"matcher": "*", "hooks": [{"type": "command", "command": hook + "denied.py " + a, "timeout": HOOK_S}]}],
            "Stop": [{"hooks": [{"type": "command", "command": hook + "keepgoing.py " + a, "timeout": HOOK_S}]}],
            # after a compaction (automatic or /compact): the rejoining brief and `team status` back
            # into the agent's context, and a line in records/rebrief.jsonl
            "SessionStart": [{"matcher": "compact", "hooks": [
                {"type": "command", "command": hook + "rebrief.py %s --part %d/%d" % (a, i, nparts),
                 "timeout": max(HOOK_S, 45)} for i in range(1, nparts + 1)]}],
        },
        "sandbox": {
            "enabled": WALLED,
            "autoAllowBashIfSandboxed": False,   # the auto-mode classifier still judges each command
            "allowUnsandboxedCommands": False,
            "filesystem": {
                "denyRead": [R + "/harness", RECDIR, STATE, R + "/task"]
                            + ["%s/%s" % (WSDIR, o) for o in others] + board_out + plan_out + private,
                "denyWrite": ["%s/%s/.claude" % (WSDIR, a)],
            },
            # strictAllowlist: only these hosts, whatever a command or the classifier asks for
            "network": {"allowedDomains": DOMAINS, "strictAllowlist": True},
        },
        # the owner's auto memory and CLAUDE.md are theirs, not the agent's
        "autoMemoryEnabled": False,
        "claudeMdExcludes": CLAUDE_MDS,
        "skillOverrides": {k: "off" for k in SKILL_OFF},
        "env": {"CLAUDE_CODE_STOP_HOOK_BLOCK_CAP": "100000",
                "CLAUDE_CODE_DISABLE_AUTO_MEMORY": "1",
                # ~/.gitconfig is hidden, and Git stops on a global config it cannot open
                "GIT_CONFIG_GLOBAL": "/dev/null",
                # the longest `team wait` (bin/team cannot read the harness)
                "TEAM_WAIT_MAX_S": "%g" % conf.timing("team_wait_max_s"),
                "TEAM_WAIT_DEFAULT_S": "%g" % conf.timing("team_wait_default_s")},
    }
    try:
        has_skill = "Skill" in profiles.resolve(cfg, a)["tools"]
    except Exception:
        has_skill = False
    linked[a] = link_skills(a, SKILLS if has_skill else {})
    s.update(CARRY_TOP)
    # the compaction window (config.json compact_window, or the agent's own in agent_compact_windows); carried()
    # left out every per-model window, which would beat it
    s["autoCompactWindow"] = conf.compact_window(a)
    s["env"].update(CARRY_ENVS)
    if PINNED:      # a run pinned to one Claude Code version (claudepin.py): its updater stays off
        s["env"]["DISABLE_AUTOUPDATER"] = "1"
    if RELAYS:      # the longest `team relay` call: how long the client waits for its answer
        s["env"]["TEAM_RELAY_MAX_S"] = "%g" % max(e["timeout_s"] for e in RELAYS.values())
    json.dump(s, open("%s/harness/settings/%s.json" % (R, a), "w"), indent=1)
with_skills = [a for a in cfg["agents"] if linked.get(a)]
print("your skills (%s/skills, %d, not %s) linked for the agents with the skills knob: %s"
      % (CLAUDE_DIR, len(SKILLS), " or ".join(SKILL_OFF), " ".join(with_skills) if with_skills else "none"))
if SECRETS:
    print("WARNING: %s/settings.json holds %s in its \"env\": NOT carried over, since a settings env value reaches\n"
          "  the agent's shell. Agents may not authenticate that way: use the login, or apiKeyHelper (a command\n"
          "  Claude Code runs itself), instead." % (CLAUDE_DIR, ", ".join(SECRETS)))
print("carried over from %s/settings.json into every agent's settings: %s"
      % (CLAUDE_DIR, ", ".join(CARRIED) if CARRIED else "nothing (no model, provider or login keys there)"))
print("compaction window (autoCompactWindow), in tokens: %s" % ", ".join("%s %d" % (a, conf.compact_window(a))
                                                                          for a in cfg["agents"]))
if WALLED:
    print("settings written for %s (%d private paths hidden; the shell reaches %s)"
          % (" ".join(cfg["agents"]), len(private), ", ".join(DOMAINS) if DOMAINS else "no host"))
else:
    print("settings written for %s, with the sandbox off" % " ".join(cfg["agents"]))
    print("WARNING: unwalled run: the sandbox is off for every agent (config.json \"sandbox\": false).\n"
          "  The monitor still checks every tool call, but nothing else keeps an agent out of the harness,\n"
          "  the board, main, the other workspaces or the network. See SKILL.md.")
    if RELAYS:
        print("WARNING: relay endpoints in an unwalled run: an agent's shell could connect to their sockets\n"
              "  directly (%s), so `team relay` then adds only the log." % ", ".join(sorted(RELAYS)))
    if SINK:
        print("WARNING: a record sink in an unwalled run: an agent's shell could reach it directly and add lines\n"
              "  there that the harness did not write (it still cannot change a line the sink holds).")
