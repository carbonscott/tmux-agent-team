"""Print an agent's brief with the team and task filled in.
usage: render.py <agent> [--resume | --restart | --compact | --takeover]

With --resume it prints the brief for an agent that rejoins an interrupted run: the opening
paragraph of docs/<role>-rejoin.md replaces the brief's first paragraph, and each of its
sections replaces the brief's section with the same heading. The rest is the usual brief.
--restart (boss.sh restart: this one agent's session was replaced) and --compact (rebrief.py:
the session's context was compacted) print the same rejoining brief; the three differ only in
the closing section "Why you are rejoining".
With --takeover it does the same with docs/<role>-takeover.md, for a new team that starts where
an earlier one stopped (launch.sh --relaunch, or a board that already holds an earlier team's
tables). The briefs are files named in config.json "briefs"; the board's table names and the
timings in them come from config.json too (harness/conf.py)."""
import json
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import conf  # noqa: E402
import profiles  # noqa: E402

R = conf.R
cfg = conf.cfg()
STATE = conf.paths()["state"]
agent = sys.argv[1]
role = "lead" if agent == "lead" else "helper"
helpers = [a for a in cfg["agents"] if a != "lead"]
task = cfg["task"]
text = open(conf.brief(role)).read()


def split(t):
    """The text before the first '## ' heading, and the sections keyed by their heading line."""
    parts = re.split(r"(?m)^(?=## )", t)
    return parts[0], [(p.split("\n", 1)[0], p) for p in parts[1:]]


WHY = {   # the rejoining brief's last section: why this agent is rejoining
    "--resume": "The whole run was interrupted and has now been resumed: every agent that was not removed is "
                "rejoining with you, each as a fresh session. The time the run was down has been given back.",
    "--restart": "The boss restarted your session alone: you are a fresh session, and the rest of the team kept "
                 "running. Nothing about the run itself changed.",
    "--compact": "Your session's context was compacted: Claude Code replaced the conversation so far with a "
                 "summary. The rest of the team kept running. Trust the board, `team status` and your "
                 "workspace over your memory of the summary.",
}
why = next((a for a in sys.argv[2:] if a in WHY), None)
variant = "rejoin" if why else "takeover" if "--takeover" in sys.argv[2:] else None
if variant:
    head, secs = split(text)
    new_head, new_secs = split(open(conf.brief("%s_%s" % (role, variant))).read())
    head = new_head.rstrip("\n") + "\n\n" + head.split("\n\n", 1)[1]
    new_secs = dict(new_secs)
    text = head + "".join(new_secs.get(h, s) for h, s in secs)
# A line that starts with {ONLY_RESUME} is for a rejoining brief after --resume (the whole run was
# interrupted, and helpers may not come back) and dropped from every other brief; one that starts with
# {NOT_RESUME} is the opposite. The marker itself is never printed.
text = "".join(l[len("{ONLY_RESUME}"):] if l.startswith("{ONLY_RESUME}") and why == "--resume" else
               l[len("{NOT_RESUME}"):] if l.startswith("{NOT_RESUME}") and why != "--resume" else
               "" if l.startswith(("{ONLY_RESUME}", "{NOT_RESUME}")) else l
               for l in text.splitlines(True))
removed = set(os.listdir(STATE + "/removed")) if os.path.isdir(STATE + "/removed") else set()

# The check command. With task.checks, statements may each have their own: the brief then
# points to a list of them, appended at the end.
own = {s: c for s, c in (task.get("checks") or {}).items() if c and s in task["statements"]}
if own:
    check = "the statement's own check command, listed under Checks at the end"
    rest = [s for s in task["statements"] if s not in own]
    lines = ["", "## Checks", "",
             "Each statement is done when its check exits 0 in the repository root. The merge job "
             "runs the same command.", ""]
    lines += ["- `%s`: `%s`" % (s, own[s]) for s in task["statements"] if s in own]
    if rest:
        lines.append("- every other statement: `%s`" % task["check"].replace("{name}", "<name>"))
    tail = "\n".join(lines) + "\n"
else:
    check = "`%s`" % task["check"].replace("{name}", "<name>")
    tail = ""

# The journey: the goal, the plan, the work list and what has landed are on the board for every agent
# to read (gateway.py journey_refresh). Said in every brief, the rejoin and takeover ones too. Not said
# when config.json "journey" is false: there is no such table then.
if conf.journey_on():
    tail += ("\n## The journey\n\n"
             "The whole run is on the board for you to read, in the table `journey`: its `goal`, the boss's "
             "`plan`, the `worklist` (every statement and its check) and what has `landed` on `main`:\n\n"
             "    team sql \"SELECT item, body FROM journey\"\n\n"
             "Everyone can read it and nobody can change it; the gateway keeps it up to date. Read it when you "
             "start and again from time to time. The goal as a whole is everyone's concern, not only your own "
             "statements. If you see a gap or a doubt about the whole (a statement that will not get the team to "
             "the goal, a part of the plan that does not hold, work that goes the wrong way), say so on the board: "
             "a row in `" + conf.tables()["notes"] + "`, or `team msg lead \"...\"`. Do not keep it to yourself.\n")
# config.json "shell_domains": the only hosts the sandboxed shell may reach (none: no network)
DOMAINS = conf.shell_domains() if cfg.get("sandbox", True) is not False else []
if DOMAINS:
    network = ("Your shell may reach these hosts and no other: %s (with `curl`, `wget`, `python3` and the "
               "like); a request to any other host fails." % ", ".join("`%s`" % d for d in DOMAINS))
    not_run = "`sudo`, `docker`, `tmux`, `claude`, `ssh` or `git push`, nor aim `curl` or `wget` at this machine"
else:
    network = "There is no network and nothing can be installed."
    not_run = "`sudo`, `docker`, `tmux`, `claude`, `curl`, `wget`, `ssh` or `git push`"


def mins(s):
    """A number of seconds in words: whole minutes where it is one, else seconds."""
    return "%d minute%s" % (s // 60, "" if s == 60 else "s") if s % 60 == 0 else "%g seconds" % s


for key, value in {
    "{ID}": agent,
    "{N}": str(len(cfg["agents"])),
    "{NH}": str(len(helpers)),
    "{HELPERS}": ", ".join("`%s`" % h for h in helpers),
    "{BACK}": ", ".join("`%s`" % h for h in helpers if h not in removed) or "none",
    "{GONE}": ", ".join("`%s`" % h for h in helpers if h in removed) or "none",
    "{BUDGET}": str(cfg["budget_min"]),
    "{NSTATE}": str(len(task["statements"])),
    "{CHECK}": check,
    "{SQLT}": "%g" % conf.setting("sql_timeout_s"),
    "{REMIND}": mins(conf.timing("remind_s")),
    "{LEAD_WAIT}": "%g" % conf.timing("lead_idle_wait_s"),
    "{HELPER_WAIT}": "%g" % conf.timing("helper_idle_wait_s"),
    "{GRACE_MIN}": "%g" % conf.timing("rejoin_grace_min"),
    "{NETWORK}": network,
    "{NOT_RUN}": not_run,
    **{"{T_%s}" % k.upper(): v for k, v in conf.tables().items()},
}.items():
    text = text.replace(key, value)
# An unwalled run: the Sandbox limit above describes walls this run does not have. Say so, and that
# its rules still hold (the monitor checks them), so no agent reads "no network" as a fact here.
if cfg.get("sandbox", True) is False:
    tail += ("\n## This run is unwalled\n\n"
             "The owner turned the shell sandbox off for this run (config.json `\"sandbox\": false`). The "
             "Sandbox limit above is no longer a wall: your shell can technically reach the network and "
             "files outside your workspace. The rules still hold all the same. Keep to your workspace, use "
             "only `team` for the board and `main`, and use no network unless your profile below says so. "
             "The action monitor still checks every command and pauses the team on a violation.\n")


def _shell_net(cfg, agent):
    """The agent's profile has the shell_net knob, in a run with the sandbox off (profiles.resolve)."""
    try:
        return bool(profiles.resolve(cfg, agent)["shell_net"])
    except Exception:
        return False


# An agent whose profile has the shell_net knob (the remote preset or a knob set with it; only in a
# run with the sandbox off) may reach other machines: its brief says so, and which limits still hold.
if _shell_net(cfg, agent):
    tail += ("\n## Remote machines\n\n"
             "Your profile (`" + profiles.label_of(cfg, agent) + "`) has the `shell_net` knob. This run's shell sandbox is off, and your shell may reach other "
             "machines: you may run `ssh`, `scp`, `sftp`, `rsync`, `curl` and `wget`. That "
             "replaces the limits above only for those commands, and only for the machines your task "
             "names. Never connect back to this machine with them (`localhost`, its own name): that pauses "
             "the team. Do not give a shell command `allowed_domains`: it is refused, since the network is "
             "already open. Every other rule above still holds: your workspace only, no `tmux`, `claude`, "
             "`sudo` or `git push`, nothing under `.ssh`, `.claude`, the harness, the records or the state. "
             "Write what you do on a remote machine in the board, so the team and the boss can follow it.\n")


def _relay(cfg, agent):
    """The agent's profile has the relay knob (profiles.resolve)."""
    try:
        return bool(profiles.resolve(cfg, agent)["relay"])
    except Exception:
        return False


# An agent whose profile has the relay knob may work on the machines in config.json "relays", through
# the gateway: its brief names them. Every other agent's brief says nothing of them.
RELAYS = conf.relays()
if RELAYS and _relay(cfg, agent):
    w = max(len(n) for n in RELAYS)
    limits = {e["timeout_s"] for e in RELAYS.values()}
    upto = ("%g s" % max(limits) if len(limits) == 1 else
            "each machine's limit (%s)" % ", ".join("%s %g s" % (n, e["timeout_s"]) for n, e in RELAYS.items()))
    tail += ("\n## Other machines\n\n"
             "Your shell cannot reach other machines. To work on the ones below, use\n"
             "`team relay <name> bash|read|write`. Each call is logged under your name.\n\n"
             + "".join("  %-*s   %s[%s]\n" % (w, n, e["about"] + "   " if e["about"] else "", " ".join(e["ops"]))
                       for n, e in RELAYS.items()) +
             "\nA call ends after 100 s%s; for up to %s pass `--timeout N` and give your shell\n"
             "command a timeout of N + 60 s. Put long work in the remote scheduler, not in one call.\n"
             "`write` takes a file from your workspace; `read` prints to your terminal, so\n"
             "redirect it into your workspace to keep it. `team relay help` shows every flag; exit\n"
             "status 69 means that machine cannot be used right now: tell the lead.\n"
             % (" (sooner where a machine's limit is lower)" if min(limits) < 100 else "", upto))
if why:
    tail += "\n## Why you are rejoining\n\n" + WHY[why] + "\n"
print(text.rstrip("\n") + "\n" + tail)
