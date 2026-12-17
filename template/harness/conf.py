"""Every setting of a run, in one place: where its files are, its timings, the names of the
board's tables and the brief each agent starts from. All of them have defaults, so a
config.json that names none of them runs exactly as the template always has.

  conf.py --show        every setting, its value, and where the value came from
  conf.py --reference   every setting and its default, as Markdown (references/settings.md)
  conf.py --check       exit non-zero (each problem on stderr) if config.json holds a setting
                        that is unknown or badly formed, or the locations no longer match the pin
  conf.py --pin         setup.sh: resolve the locations and pin them in paths.pin.json
  conf.py --sh          shell assignments for the scripts (STATE=..., T_REMIND_S=..., ...);
                        refuses, as --check does, when the locations no longer match the pin
  conf.py --sh-pinned   the same without that refusal: for the scripts that stop a run

Locations (config.json "paths", each overridden by an environment variable at setup):

  name        variable            default           holds
  state       TEAM_STATE_DIR      state             the run's clock, flags and the merge job's scratch
  board       TEAM_BOARD_DB       <state>/board.db  the board (one SQLite file)
  records     TEAM_RECORDS_DIR    records           the audit: every tool call, request and merge
  central     TEAM_CENTRAL_GIT    central.git       the bare repository; the result is its main
  workspaces  TEAM_WS_DIR         ws                one clone per agent
  tools       TEAM_TOOLS_DIR      tools             the run's Python and the check's tools

The board's archive (the rows archive passes moved off the board) follows the board: the same
file name with .db replaced by .archive.db, beside it (archive_of). It is not a location of its own.

A relative path is taken from the work directory. setup.sh pins what it resolved in
paths.pin.json, and from then on the pin is the truth: a run finds its files again in a shell
that has lost the variable. What may not happen silently is a different answer: a variable that
is set and names another place, or a config.json value that changed since setup, is refused.

A board or a tools folder whose location was given (not the default) is meant to outlive the
run or to be shared, so teardown.sh never deletes it.

Timings ("timing"), table names ("board": {"tables": ...}) and briefs ("briefs") are read from
config.json whenever they are needed; see TIMING, TABLES and BRIEFS below for the defaults. The
endpoints of `team relay` ("relays", each with the keys in RELAY) are read when the gateway starts.
The record sink ("record_sink", with the keys in SINK) is read by harness/sink.py, the shipper.
"""
import hashlib
import ipaddress
import json
import os
import re
import shlex
import socket
import sys
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import profiles  # noqa: E402

R = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PIN = R + "/paths.pin.json"

LOCATIONS = (   # name, environment variable, default (from the work directory)
    ("state", "TEAM_STATE_DIR", "state"),
    ("records", "TEAM_RECORDS_DIR", "records"),
    ("central", "TEAM_CENTRAL_GIT", "central.git"),
    ("workspaces", "TEAM_WS_DIR", "ws"),
    ("tools", "TEAM_TOOLS_DIR", "tools"),
    ("board", "TEAM_BOARD_DB", None),       # default: board.db in the state folder
)
NAMES = [n for n, _, _ in LOCATIONS]
OUTLIVES = ("board", "tools")       # kept by teardown.sh when their location was given

TIMING = {   # name: (default, what it is)
    "remind_s": (300, "seconds between the time-left reminders typed into the lead's window"),
    "board_refresh_s": (10, "seconds between two refreshes of the board window"),
    "trust_wait_s": (30, "seconds boss.sh trust waits for the trust prompts and the sessions"),
    "stop_guard_count": (6, "an agent that stops this many times within the window is let go"),
    "stop_guard_window_s": (90, "the window, in seconds, of that guard"),
    "wait_run_max_s": (540, "seconds wait-run.sh blocks when it is given no number"),
    "wait_run_poll_s": (5, "seconds between two looks of wait-run.sh"),
    "team_wait_max_s": (110, "the longest `team wait`, in seconds (Claude Code caps a command at 10 minutes)"),
    "team_wait_default_s": (30, "the length of a `team wait` that names no number"),
    "lead_idle_wait_s": (60, "the wait the lead is told to use when there is nothing to do"),
    "helper_idle_wait_s": (45, "the wait a helper is told to use when nothing is open"),
    "rejoin_grace_min": (10, "minutes after which the lead reopens the claims of a helper that did not come back"),
    "watch_s": (2, "seconds between two rounds of the gateway's own checks (heartbeat, stall, extend)"),
    "hook_timeout_s": (15, "seconds Claude Code gives one monitor hook"),
    "teardown_wait_s": (15, "seconds teardown.sh waits for the sessions and the gateway to exit"),
    "beat_fresh_s": (10, "a heartbeat younger than this means a gateway may still be serving"),
    "extend_wait_s": (900, "seconds boss.sh extend waits for the running gateway to apply a new work list"),
    "silent_min": (10, "minutes without a recorded action after which boss.sh status marks an agent (silent)"),
}
REQUIRED = "(required)"
RUN = {   # the top-level keys of config.json: name -> (default, what it is)
    "session": ("team", "name of the team's tmux session"),
    "agents": (REQUIRED, "the agents, lead first: [\"lead\", \"h1\", ...]"),
    "budget_min": (REQUIRED, "minutes the run may take; then it ends with TIME UP"),
    "stall_min": (0, "minutes without an accepted merge before the run stalls; 0 never stalls"),
    "model": ("", "the Claude model of every agent; empty means Claude Code's default"),
    "effort": ("medium", "the reasoning effort of every agent"),
    "claude_version": ("", "the Claude Code version every session of the run runs, recorded at setup (state/claude.json); "
                           "empty: the version `claude` on PATH is then (see harness/claudepin.py)"),
    "compact_window": (400000, "the compaction window of the lead and every helper, in tokens (at least 100000): "
                               "Claude Code compacts a session about 33k tokens below it"),
    "agent_compact_windows": ({}, "another compaction window for single agents: {agent: tokens}"),
    "boss_compact_window": (1000000, "the compaction window of the boss's own session (boss.sh arm-boss), in tokens"),
    **profiles.SETTINGS,   # profile, agent_profiles, profiles: profiles.py owns them
    "sandbox": (True, "run every agent's shell in Claude Code's sandbox; false turns it off for the run"),
    "goal": ("", "the run's goal in a few sentences: it is on the board for every agent to read (see journey)"),
    "journey": (True, "keep the goal, the boss's plan (BOSS.md), the work list and what has landed on the board, "
                      "readable by every agent and writable by none; false hides BOSS.md from the agents instead"),
    "shell_domains": ([], "the only hosts every agent's sandboxed shell may reach (pypi.org, *.example.com); "
                          "empty: no network"),
    "relays": ({}, "the endpoints of `team relay`, for agents whose profile has the relay knob: {name: endpoint}"),
    "record_sink": ({}, "where every line of records/ is also sent, to be kept where lines can only be added: "
                        "{\"socket\": path} or {\"url\": ..., \"token_file\": path}; {} is off"),
    "sql_timeout_s": (5, "seconds one board query may run"),
    "db_cap_bytes": (268435456, "the largest the board file may grow, in bytes"),
    "archive_interval_s": (21600, "seconds between two archive passes: rows the lead's rules match, and messages read "
                                  "and older than this, move off the board into its archive file"),
    "archive_size_bytes": (16777216, "an archive pass also runs when the board's live data passes this many bytes"),
    "extra_private_paths": ([], "more paths to hide from the agents"),
    "extra_readable_home_paths": ([], "paths under the home directory's dot-folders to leave readable"),
}
TASK = {  # the keys of config.json "task": name -> (default, what it is)
    "statements": (REQUIRED, "names of the statements: the work list"),
    "check": (REQUIRED, "command that checks one statement ({name} is replaced); not needed when checks covers every statement"),
    "checks": ({}, "per-statement check commands: {statement: command}, used as written"),
    "attempted_if": ("", "path with {name}: once it exists the statement is checked on every merge"),
    "allowed_paths": (REQUIRED, "regular expressions: the only paths a merge may change"),
    "toolchain_paths": ([], "extra folders the check may read, beyond /usr and the tools folder"),
    "check_timeout_s": (180, "seconds one statement's check may run"),
    "final_check": ("", "one command that judges the whole result, pinned at setup"),
    "final_paths": ([], "regular expressions: the files the final check relies on, frozen"),
    "final_timeout_s": (600, "seconds the final check may run"),
    "seed_repo": ("", "start main from this repository (a path or URL), history included"),
    "seed_ref": ("HEAD", "the commit of seed_repo to start from"),
}
RELAY = {  # the keys of one endpoint in config.json "relays": name -> (default, what it is)
    "socket": (REQUIRED, "the endpoint's Unix socket: an absolute path (a leading ~ is the home directory)"),
    "about": ("", "one line the agents' briefs show for it"),
    "ops": (["read", "write", "bash"], "the commands agents may send it"),
    "timeout_s": (540, "the longest call an agent may ask for, in seconds (1 to 540); a call takes 100 unless it asks"),
    "max_transfer_mib": (32, "the largest request and the largest answer, in MiB (1 to 256)"),
}
SINK = {  # the keys of config.json "record_sink": name -> (default, what it is)
    "socket": ("", "the sink endpoint's Unix socket (sink_endpoint.py): an absolute path outside the work directory"),
    "url": ("", "or the sink's URL (sink_store.py serve, or a proxy in front of it): http:// or https://"),
    "token_file": ("", "for the URL form: a file holding the token, sent as \"<header>: Bearer <token>\""),
    "header": ("Authorization", "for the URL form: the header that carries the token"),
    "flush_s": (60, "seconds teardown.sh gives the shipper to send what is left"),
}
RELAY_NAME = re.compile(r"[a-z][a-z0-9_-]{0,31}")   # an endpoint's name; always used with fullmatch
RELAY_OP = re.compile(r"[a-z][a-z0-9_]{0,31}")       # a command's name in "ops"
# One entry of "shell_domains", as Claude Code's sandbox takes it: a host name of two labels or more
# (the last one starting with a letter, so never an IP address), or *. and such a name for every
# host under it, each with an optional :port. Lower case. Always used with fullmatch.
DOMAIN_RE = re.compile(r"(?:\*\.)?(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?(?::\d{1,5})?")
LOCAL_SUFFIXES = ("localhost", ".localhost", ".local", ".internal", ".lan", ".home.arpa")
SOCKET_MAX = 107    # bytes in a Unix socket's path (sun_path holds 108, with the closing NUL)
GROUPS = ("paths", "timing", "board", "briefs", "task")   # top-level objects, each listed below
TABLES = ("announce", "assign", "notes", "subtasks", "landed")     # the lead's five tables
GATEWAY_TABLES = ("messages", "message_reads", "archive_rules")    # the gateway's own; not configurable
JOURNEY_TABLE = "journey"       # the gateway's own too, but only while config.json "journey" is on
GOAL_MAX = 4000
BRIEFS = {"lead": "docs/lead.md", "helper": "docs/helper.md",
          "lead_rejoin": "docs/lead-rejoin.md", "helper_rejoin": "docs/helper-rejoin.md",
          "lead_takeover": "docs/lead-takeover.md", "helper_takeover": "docs/helper-takeover.md"}

_cfg = None


def cfg():
    global _cfg
    if _cfg is None:
        _cfg = json.load(open(R + "/config.json"))
    return _cfg


def reload():
    """Forget config.json as it was read (the gateway does this when the work list changes)."""
    global _cfg
    _cfg = None
    return cfg()


def _abs(p):
    return os.path.abspath(p if os.path.isabs(p) else os.path.join(R, p))


def resolve_live(env=None):
    """{name: (path, source)} from the environment, config.json and the defaults, ignoring the
    pin. source is "env", "config" or "default"."""
    env = os.environ if env is None else env
    given = cfg().get("paths")
    given = given if isinstance(given, dict) else {}
    out = {}
    for name, var, default in LOCATIONS:
        if env.get(var):
            out[name] = (_abs(env[var]), "env")
        elif isinstance(given.get(name), str) and given[name]:
            out[name] = (_abs(given[name]), "config")
        elif default is not None:
            out[name] = (_abs(default), "default")
    if "board" not in out:
        out["board"] = (os.path.join(out["state"][0], "board.db"), "default")
    return out


def pinned():
    """What setup.sh pinned ({name: {"path", "from"}}), or None before setup."""
    try:
        p = json.load(open(PIN)).get("paths")
    except (OSError, ValueError, AttributeError):
        return None
    if not isinstance(p, dict) or any(not isinstance(p.get(n), dict) or not p[n].get("path") for n in NAMES):
        return None
    return p


def sources():
    """{name: (path, source)} as the run uses them: the pin once there is one."""
    pin = pinned()
    if pin:
        return {n: (pin[n]["path"], pin[n].get("from", "default")) for n in NAMES}
    return resolve_live()


def paths():
    return {n: v[0] for n, v in sources().items()}


def drift(env=None):
    """Why the locations asked for now are not the pinned ones: one line each, [] when they
    agree or nothing is pinned yet."""
    pin = pinned()
    if not pin:
        return []
    env = os.environ if env is None else env
    live, out = resolve_live(env), []
    for name, var, _ in LOCATIONS:
        was, src = pin[name]["path"], pin[name].get("from", "default")
        now, now_src = live[name]
        if env.get(var):
            if now != was:
                out.append("%s is %s, but this run was set up with its %s at %s" % (var, now, name, was))
        elif src != "env" and now != was:
            out.append("%s is now %s (%s), but this run was set up with it at %s"
                       % ("config.json paths.%s" % name if now_src == "config" else "the default for %s" % name,
                          now, now_src, was))
    return out


def explicit(name):
    """True when this location was given (a variable or config.json), not left at its default."""
    return sources()[name][1] != "default"


def inside(p, root):
    return p == root or p.startswith(root.rstrip(os.sep) + os.sep)


def setting(name):
    """A top-level setting of config.json, or its default (see RUN)."""
    v = cfg().get(name)
    return RUN[name][0] if v is None else v


WINDOW_MIN = 100000     # Claude Code's smallest compaction window, in tokens


def _tokens(v):
    """v as a whole number of tokens of at least WINDOW_MIN, or None."""
    if type(v) is float and v.is_integer():
        v = int(v)
    return v if type(v) is int and v >= WINDOW_MIN else None


def window_problems(c):
    """What is wrong with the compaction windows in config.json: one line each."""
    bad = []
    for k in ("compact_window", "boss_compact_window"):
        if k in c and _tokens(c[k]) is None:
            bad.append('"%s" must be a whole number of tokens of at least %d, not %s' % (k, WINDOW_MIN, json.dumps(c[k])))
    w = c.get("agent_compact_windows", {})
    if not isinstance(w, dict):
        return bad + ['"agent_compact_windows" must be an object: {agent: tokens}']
    agents = [str(a) for a in c.get("agents")] if isinstance(c.get("agents"), list) else []
    for a, v in w.items():
        if a not in agents:
            bad.append('"agent_compact_windows" names %s, which is not an agent of this run (the agents: %s)'
                       % (json.dumps(a), ", ".join(agents) or "none"))
        elif _tokens(v) is None:
            bad.append('"agent_compact_windows".%s must be a whole number of tokens of at least %d, not %s'
                       % (a, WINDOW_MIN, json.dumps(v)))
    return bad


def compact_window(agent):
    """One agent's compaction window, in tokens: its own in agent_compact_windows, else compact_window
    (mk_settings.py writes it into the agent's settings as autoCompactWindow)."""
    c = cfg()
    w = c.get("agent_compact_windows")
    return (_tokens(w.get(agent)) if isinstance(w, dict) else None) or _tokens(c.get("compact_window")) \
        or RUN["compact_window"][0]


def boss_window():
    """The boss's own compaction window, in tokens (boss.sh arm-boss writes it into boss.settings.json)."""
    return _tokens(cfg().get("boss_compact_window")) or RUN["boss_compact_window"][0]


def journey_on(c=None):
    """The journey is kept unless config.json says exactly false (problems() refuses anything else)."""
    return (cfg() if c is None else c).get("journey", True) is not False


def problems():
    """What is wrong with the settings in config.json: one line each."""
    c, bad = cfg(), []
    if not isinstance(c.get("journey", True), bool):
        bad.append('"journey" must be true or false')
    cv = c.get("claude_version", "")
    if not isinstance(cv, str) or (cv and not re.fullmatch(r"[0-9][0-9A-Za-z.+_-]{0,63}", cv)):
        bad.append('"claude_version" must be a version such as "2.1.350", or empty for the version `claude` on PATH is')
    g = c.get("goal", "")
    if not isinstance(g, str) or len(g) > GOAL_MAX:
        bad.append('"goal" must be text of at most %d characters: the run\'s goal in a few sentences' % GOAL_MAX)
    for k in ("archive_interval_s", "archive_size_bytes"):
        v = c.get(k, RUN[k][0])
        if type(v) not in (int, float) or not 0 < v < float("inf"):
            bad.append('"%s" must be a number above 0, not %s' % (k, json.dumps(v)))
    bad += window_problems(c)
    known = list(RUN) + list(GROUPS)
    for k in c:
        if k not in known:
            bad.append("config.json has no setting %r (the settings: %s)" % (k, ", ".join(known)))
    t = c.get("task")
    if not isinstance(t, dict):
        bad.append('"task" must be an object')
    else:
        for k in t:
            if k not in TASK:
                bad.append('"task" has no setting %r (the settings: %s)' % (k, ", ".join(TASK)))
    given = c.get("paths", {})
    if not isinstance(given, dict):
        bad.append('"paths" must be an object')
        given = {}
    for k, v in given.items():
        if k not in NAMES:
            bad.append('"paths" has no setting %r (the settings: %s)' % (k, ", ".join(NAMES)))
        elif not isinstance(v, str):
            bad.append('"paths".%s must be a path (a string; empty means the default)' % k)
    p = paths()
    fixed = {"harness": R + "/harness", "task": R + "/task", "bin": R + "/bin", "docs": R + "/docs"}
    for n in NAMES:
        if n != "board" and p[n] == R:
            bad.append("the %s folder may not be the work directory itself" % n)
        for fn, fp in fixed.items():
            if inside(p[n], fp):
                bad.append("the %s location %s is inside %s/, which belongs to the template" % (n, p[n], fn))
    dirs = [n for n in NAMES if n != "board"]
    for i, a in enumerate(dirs):
        for b in dirs[i + 1:]:
            if inside(p[a], p[b]) or inside(p[b], p[a]):
                bad.append("the %s folder (%s) and the %s folder (%s) may not hold each other" % (a, p[a], b, p[b]))
    for n in ("workspaces", "central", "tools"):
        if inside(p["board"], p[n]):
            bad.append("the board (%s) may not be inside the %s folder, which agents can read" % (p["board"], n))
    if os.path.isdir(p["board"]):
        bad.append("the board location %s is a folder; it must name a file" % p["board"])
    if os.path.isdir(archive_of(p["board"])):
        bad.append("the board's archive %s (beside the board) is a folder; it must be free for a file"
                   % archive_of(p["board"]))
    t = c.get("timing", {})
    if not isinstance(t, dict):
        bad.append('"timing" must be an object')
        t = {}
    for k, v in t.items():
        if k not in TIMING:
            bad.append('"timing" has no setting %r (the settings: %s)' % (k, ", ".join(TIMING)))
        elif type(v) not in (int, float) or v <= 0:
            bad.append('"timing".%s must be a number above 0' % k)
    b = c.get("board", {})
    if not isinstance(b, dict) or any(k != "tables" for k in b):
        bad.append('"board" must be an object with one key, "tables"')
        b = {}
    tb = b.get("tables", {})
    if not isinstance(tb, dict):
        bad.append('"board".tables must be an object')
        tb = {}
    for k, v in tb.items():
        if k not in TABLES:
            bad.append('"board".tables has no table %r (the tables: %s)' % (k, ", ".join(TABLES)))
        elif not isinstance(v, str) or not re.fullmatch(r"[a-z][a-z0-9_]{0,40}", v) or v.startswith("sqlite_"):
            bad.append('"board".tables.%s must be a name of lower-case letters, digits and _ that starts '
                       'with a letter' % k)
        elif v in GATEWAY_TABLES:
            bad.append('"board".tables.%s may not be %s: that table is the gateway\'s own' % (k, v))
        elif v == JOURNEY_TABLE and journey_on(c):
            bad.append('"board".tables.%s may not be %s: that table is the gateway\'s own while "journey" is on' % (k, v))
    names = list(tables().values())
    if len(set(names)) != len(names):
        bad.append('"board".tables gives two tables the same name')
    br = c.get("briefs", {})
    if not isinstance(br, dict):
        bad.append('"briefs" must be an object')
        br = {}
    for k, v in br.items():
        if k not in BRIEFS:
            bad.append('"briefs" has no brief %r (the briefs: %s)' % (k, ", ".join(BRIEFS)))
        elif not isinstance(v, str) or not v:
            bad.append('"briefs".%s must be the path of a file' % k)
    for k in BRIEFS:
        if not os.path.isfile(brief(k)):
            bad.append("the %s brief %s is not a file" % (k, brief(k)))
    return bad + relay_problems(c) + sink_problems(c) + domain_problems(c)


def _path(s):
    return os.path.normpath(os.path.expanduser(s)) if isinstance(s, str) and s and "\0" not in s else None


def sink_problems(c):
    """What is wrong with config.json "record_sink": one line each."""
    s = c.get("record_sink")
    if s is None or s == {}:
        return []
    if not isinstance(s, dict):
        return ['"record_sink" must be an object: {"socket": path} or {"url": ..., "token_file": path}']
    bad = ['"record_sink" has no setting %r (the settings: %s)' % (k, ", ".join(SINK)) for k in s if k not in SINK]
    if bool(s.get("socket")) == bool(s.get("url")):
        bad.append('"record_sink" needs exactly one of "socket" and "url"')
    R_, ws = os.path.realpath(R), paths()["workspaces"]
    for k in ("socket", "token_file"):
        if k not in s:
            continue
        p = _path(s[k])
        if p is None:
            bad.append('"record_sink".%s must be a path' % k)
        elif not os.path.isabs(p):
            bad.append('"record_sink".%s must be an absolute path (a leading ~ is allowed), not %s' % (k, s[k]))
        elif k == "socket" and len(os.fsencode(p)) > SOCKET_MAX:
            bad.append('"record_sink".socket is %d bytes long; a Unix socket\'s path may have at most %d'
                       % (len(os.fsencode(p)), SOCKET_MAX))
        elif inside(p, ws) or inside(p, R) or inside(os.path.realpath(p), R_):
            bad.append('"record_sink".%s %s is inside the work directory or the workspaces; put it where no agent '
                       'can reach it' % (k, p))
    if s.get("socket") and _path(s["socket"]) in [e["socket"] for e in relays(c).values()]:
        bad.append('"record_sink".socket is also a relay endpoint\'s socket: the sink must not be one of "relays", '
                   'which agents can reach')
    u = s.get("url")
    if "url" in s and (not isinstance(u, str) or not re.fullmatch(r"https?://[^\s/]+(/\S*)?", u)):
        bad.append('"record_sink".url must be an http:// or https:// URL')
    if "token_file" in s and not s.get("url"):
        bad.append('"record_sink".token_file goes with "url"')
    tf = _path(s.get("token_file")) if s.get("url") and s.get("token_file") else None
    if tf and os.path.isabs(tf):
        try:
            if not open(tf).read().strip():
                bad.append('"record_sink".token_file %s is empty: the sink would take any request' % tf)
        except OSError as e:
            bad.append('"record_sink".token_file %s cannot be read (%s)' % (tf, e.strerror or e))
    doms = c.get("shell_domains") if isinstance(c.get("shell_domains"), list) else []
    if s.get("url") and not s.get("token_file") and doms and profiles.sandbox_on(c):
        bad.append('"record_sink".url needs a token_file while "shell_domains" lists hosts: the agents\' shells '
                   'reach those hosts by name, wherever they resolve, so a name or address check cannot keep them '
                   'from the sink; without a token they could add lines there')
    h = s.get("header", SINK["header"][0])
    if not isinstance(h, str) or not re.fullmatch(r"[A-Za-z0-9-]{1,64}", h):
        bad.append('"record_sink".header must be a header name (letters, digits and -)')
    v = s.get("flush_s", SINK["flush_s"][0])
    if type(v) not in (int, float) or not 1 <= v <= 3600:
        bad.append('"record_sink".flush_s must be a number of seconds from 1 to 3600, not %s' % json.dumps(v))
    return bad


def sink_private():
    """What of the record sink the agents may not read: its token file ([] when there is none)."""
    s = sink()
    return [s["token_file"]] if s and s["token_file"] else []


def sink(c=None):
    """config.json "record_sink" with its defaults and its paths expanded, or None when it is off
    or has a problem."""
    c = cfg() if c is None else c
    s = c.get("record_sink")
    if not isinstance(s, dict) or not s or sink_problems(c):
        return None
    out = {k: s.get(k, d) for k, (d, _) in SINK.items()}
    for k in ("socket", "token_file"):
        if out[k]:
            out[k] = _path(out[k])
    return out


def as_ip(host):
    """The address a host names, if it is written as one. inet_aton also reads the short and
    numeric forms (0, 127.1, 2130706433, 0x7f000001, 0x7f.0.0.1) that a fetcher may accept."""
    h = host[1:-1] if host.startswith("[") and host.endswith("]") else host
    try:
        return ipaddress.ip_address(h.split("%")[0])
    except ValueError:
        pass
    try:
        return ipaddress.IPv4Address(socket.inet_aton(h))
    except (OSError, ValueError):
        return None


def _within(fn, limit):
    """Run fn in a thread; what it returned, or None if it took longer than limit seconds."""
    out = []

    def run():
        try:
            out.append(fn())
        except (OSError, UnicodeError, ValueError):
            pass
    t = threading.Thread(target=run, daemon=True)
    t.start()
    t.join(limit)
    return out[0] if out else None


def resolve(host, limit=2.0):
    """Best effort: the addresses a name resolves to, or [] if that takes longer than limit."""
    def look():
        found = []
        try:
            for info in socket.getaddrinfo(host, None):
                ip = as_ip(str(info[4][0]))
                if ip is not None:
                    found.append(ip)
        except (OSError, UnicodeError):
            pass
        return found
    return _within(look, limit) or []


_machine = None


def machine():
    """This machine's names and addresses, best effort, each lookup cut off after a second:
    {"names": {...}, "addrs": {...}}. Names: gethostname, getfqdn, /etc/hostname, every name and
    alias gethostbyaddr gives for its addresses, and every name /etc/hosts maps to one of them.
    Addresses: those of its interfaces (/proc/net/fib_trie, /proc/net/if_inet6) and those its own
    names resolve to. Cached for the life of the process."""
    global _machine
    if _machine is not None:
        return _machine
    names, addrs = set(), set()

    def add_name(n):
        n = (n or "").strip().lower().rstrip(".")
        if n:
            names.add(n)
    add_name(socket.gethostname())
    add_name(_within(socket.getfqdn, 1.0))
    try:
        add_name(open("/etc/hostname").read().split()[0])
    except (OSError, IndexError):
        pass
    try:     # the local routes name every IPv4 address of this machine's interfaces
        lines = open("/proc/net/fib_trie").read().split("\n")
        for i, line in enumerate(lines):
            if "/32 host LOCAL" in line and i:
                ip = as_ip(lines[i - 1].split()[-1])
                if ip is not None:
                    addrs.add(ip)
    except OSError:
        pass
    try:
        for line in open("/proc/net/if_inet6"):
            h = line.split()[0]
            ip = as_ip(":".join(h[i:i + 4] for i in range(0, 32, 4)))
            if ip is not None:
                addrs.add(ip)
    except (OSError, IndexError):
        pass
    for n in list(names):
        addrs.update(resolve(n, 1.0))
    hosts = []
    try:
        for line in open("/etc/hosts"):
            f = line.split("#")[0].split()
            if len(f) >= 2:
                hosts.append((as_ip(f[0]), [x.lower().rstrip(".") for x in f[1:]]))
    except OSError:
        pass
    for ip, ns in hosts:       # a line that names this machine gives its address too
        if ip is not None and names & set(ns):
            addrs.add(ip)
    for ip, ns in hosts:
        if ip in addrs:
            for n in ns:
                add_name(n)
    for ip in list(addrs):
        if ip.is_unspecified:
            continue
        got = _within(lambda ip=ip: socket.gethostbyaddr(str(ip)), 1.0)
        if got:
            add_name(got[0])
            for n in got[1]:
                add_name(n)
    _machine = {"names": names, "addrs": addrs}
    return _machine


def names_this_machine(host):
    """The name of this machine (or of one of its addresses) that a host or a *. wildcard
    covers, or "" when none does. A wildcard covers every name under it, and its own suffix."""
    h = host.lower().rstrip(".")
    ms = machine()["names"]
    if h.startswith("*."):
        suf = h[2:]
        return next((n for n in sorted(ms) if n == suf or n.endswith("." + suf)), "")
    return h if h in ms else ""


def wildcard_lands_here(sfx, limit=3.0):
    """A *.<sfx> entry: resolve, at once and best effort (limit seconds in all), names under it that a
    wildcard DNS service would point at this machine or a private network: localhost.<sfx>,
    127.0.0.1.<sfx>, each of this machine's IPv4 addresses (dotted and dashed) under it, a random
    label, and <sfx> itself. (name, addresses) of the first that lands on an address that is not
    global or is this machine's, or None."""
    own = [str(a) for a in machine()["addrs"] if a.version == 4 and not a.is_loopback]
    probes = [sfx, "localhost." + sfx, "127.0.0.1." + sfx, "127-0-0-1." + sfx, "x%s.%s" % (os.urandom(5).hex(), sfx)]
    probes += [a + "." + sfx for a in own] + [a.replace(".", "-") + "." + sfx for a in own]
    found = {}

    def one(n):
        found[n] = resolve(n, limit)
    ts = [threading.Thread(target=one, args=(n,), daemon=True) for n in probes]
    for t in ts:
        t.start()
    end = time.time() + limit
    for t in ts:
        t.join(max(0.0, end - time.time()))
    for n in probes:
        bad = sorted({str(a) for a in found.get(n, []) if not a.is_global or a in machine()["addrs"]})
        if bad:
            return n, ", ".join(bad)
    return None


def domain_problems(c, level=2):
    """What is wrong with config.json "shell_domains": one line each. Level 0 checks the form only
    (the monitor, at every tool call); 1 also refuses a name of this machine (its names and aliases,
    and a wildcard that covers one); 2 (setup.sh, launch.sh) also resolves each plain entry, best
    effort within 2 s, and refuses one that lands on an address that is not global or is this
    machine's."""
    d = c.get("shell_domains", [])
    if not isinstance(d, list):
        return ['"shell_domains" must be a list of host names, such as ["pypi.org", "*.python.org"]']
    bad = []
    for x in d:
        if not isinstance(x, str) or not DOMAIN_RE.fullmatch(x) or int(x.rsplit(":", 1)[1] if ":" in x else 1) > 65535:
            bad.append('"shell_domains": %s is not a lower-case host name (pypi.org) or wildcard (*.pypi.org), '
                       'with an optional :port' % json.dumps(x))
            continue
        entry = x.split(":")[0]
        host = entry[2:] if entry.startswith("*.") else entry
        mine = names_this_machine(entry) if level >= 1 else ""
        if host.endswith(LOCAL_SUFFIXES) or mine:
            bad.append('"shell_domains": %s names this machine or its private network%s; agents may never reach it'
                       % (json.dumps(x), " (%s)" % mine if mine and mine != host else ""))
        elif level >= 2 and entry == host:
            local = [str(a) for a in resolve(host) if not a.is_global or a in machine()["addrs"]]
            if local:
                bad.append('"shell_domains": %s resolves to %s, this machine or a private network; agents may never '
                           'reach it' % (json.dumps(x), ", ".join(sorted(set(local)))))
        elif level >= 2:
            hit = wildcard_lands_here(host)
            if hit:
                bad.append('"shell_domains": %s covers %s, which resolves to %s, this machine or a private network '
                           '(names under a wildcard are not all known: a service such as nip.io answers any of '
                           'them); agents may never reach it' % (json.dumps(x), hit[0], hit[1]))
    if len(set(map(str, d))) != len(d):
        bad.append('"shell_domains" names a host twice')
    if d and not profiles.sandbox_on(c):
        bad.append('"shell_domains" needs the sandbox on: with "sandbox": false nothing enforces the list (the '
                   'shell already reaches every host). Take one of them away')
    return bad


def shell_domains(c=None, level=1):
    """The hosts in config.json "shell_domains" (every agent's sandboxed shell may reach these and no
    other), or [] when the list has a problem (setup.sh and launch.sh refuse it first, at level 2)."""
    c = cfg() if c is None else c
    return list(c.get("shell_domains", [])) if not domain_problems(c, level) else []


def endpoint_problems(name, ep):
    """What is wrong with one endpoint of config.json "relays": one line each."""
    where = '"relays".%s' % name
    if not isinstance(name, str) or not RELAY_NAME.fullmatch(name) or name == "help":
        return ['"relays": %r is not a valid name (lower-case letters, digits, - and _, starting with a letter; '
                'not "help")' % (name,)]
    if not isinstance(ep, dict):
        return ['%s must be an object with at least "socket"' % where]
    bad = ['%s has no setting %r (the settings: %s)' % (where, k, ", ".join(RELAY)) for k in ep if k not in RELAY]
    s = ep.get("socket")
    p = os.path.normpath(os.path.expanduser(s)) if isinstance(s, str) and s and "\0" not in s else None
    if p is None:
        bad.append("%s.socket must be the path of the endpoint's Unix socket" % where)
    elif not os.path.isabs(p):
        bad.append("%s.socket must be an absolute path (a leading ~ is allowed), not %s" % (where, s))
    elif len(os.fsencode(p)) > SOCKET_MAX:
        bad.append("%s.socket is %d bytes long; a Unix socket's path may have at most %d"
                   % (where, len(os.fsencode(p)), SOCKET_MAX))
    elif inside(p, paths()["workspaces"]):
        # the gateway, outside the sandbox, connects to this path: an agent must not be able to put
        # something else there (a link to another socket of this machine)
        bad.append("%s.socket %s is inside the agents' workspaces; put it where no agent can write" % (where, p))
    a = ep.get("about", RELAY["about"][0])
    if not isinstance(a, str) or len(a) > 200 or not a.isprintable():
        bad.append("%s.about must be one line of printable text, at most 200 characters" % where)
    ops = ep.get("ops", RELAY["ops"][0])
    if not isinstance(ops, list) or not ops or any(not isinstance(o, str) or not RELAY_OP.fullmatch(o) for o in ops):
        bad.append('%s.ops must be a list of command names (lower-case letters, digits and _), such as '
                   '["read", "write", "bash"]' % where)
    elif len(set(ops)) != len(ops):
        bad.append("%s.ops names a command twice" % where)
    for k, lo, hi in (("timeout_s", 1, 540), ("max_transfer_mib", 1, 256)):
        v = ep.get(k, RELAY[k][0])
        if type(v) not in (int, float) or not lo <= v <= hi:     # NaN fails the comparison too
            bad.append("%s.%s must be a number from %d to %d, not %s" % (where, k, lo, hi, json.dumps(v)))
    return bad


def relay_problems(c):
    """What is wrong with config.json "relays", and a relay knob with no endpoint to use."""
    r = c.get("relays")
    if r is None:
        r = {}
    if not isinstance(r, dict):
        return ['"relays" must be an object: {name: endpoint}']
    bad = [b for name, ep in r.items() for b in endpoint_problems(name, ep)]
    if not r:
        users = []
        for a in c.get("agents") if isinstance(c.get("agents"), list) else []:
            try:
                if profiles.resolve(c, a)["relay"]:
                    users.append(str(a))
            except profiles.ProfileError:     # reported by profiles.py --check
                pass
        if users:
            bad.append("%s ha%s the relay knob, but config.json has no \"relays\": name the endpoints there, or take "
                       "the knob away" % (", ".join(users), "s" if len(users) == 1 else "ve"))
    return bad


def relays(c=None):
    """{name: endpoint} from config.json "relays", each with its defaults filled in and the socket's
    leading ~ expanded. An endpoint with a problem is left out, so it is never served."""
    c = cfg() if c is None else c
    r = c.get("relays")
    if not isinstance(r, dict):
        return {}
    out = {}
    for name, ep in r.items():
        if endpoint_problems(name, ep):
            continue
        e = {k: ep.get(k, d) for k, (d, _) in RELAY.items()}
        e.update(socket=os.path.normpath(os.path.expanduser(ep["socket"])), ops=list(e["ops"]))
        out[name] = e
    return out


def timing(name):
    v = cfg().get("timing", {})
    v = v.get(name) if isinstance(v, dict) else None
    return v if type(v) in (int, float) and v > 0 else TIMING[name][0]


def tables():
    """{role: name} for the lead's five tables."""
    given = cfg().get("board", {})
    given = given.get("tables", {}) if isinstance(given, dict) else {}
    given = given if isinstance(given, dict) else {}
    return {t: (given[t] if isinstance(given.get(t), str) and given[t] else t) for t in TABLES}


def brief(name):
    given = cfg().get("briefs", {})
    v = given.get(name) if isinstance(given, dict) else None
    return _abs(v if isinstance(v, str) and v else BRIEFS[name])


def read_pin():
    try:
        d = json.load(open(PIN))
        return d if isinstance(d, dict) else {}
    except (OSError, ValueError):
        return {}


def write_pin(d):
    tmp = PIN + ".tmp"
    with open(tmp, "w") as f:
        json.dump(d, f, indent=1)
        f.write("\n")
    os.rename(tmp, PIN)


def pin():
    """Pin the locations (setup.sh). Before a pin exists: write what is resolved now. Once it
    exists: agree with it or refuse."""
    if pinned():
        return drift()
    d = read_pin()
    d["paths"] = {n: {"path": p, "from": s} for n, (p, s) in resolve_live().items()}
    write_pin(d)
    return []


def archive_of(board=None):
    """The board's archive (the rows archive passes moved off it): a second SQLite file beside the board,
    the board's name with .db replaced by .archive.db (or .archive.db added). Not a location of its own:
    it follows the board, so an old paths.pin.json still pins everything."""
    b = board or paths()["board"]
    return (b[:-3] if b.endswith(".db") else b) + ".archive.db"


def board_files(board=None):
    """The board's files and its archive's: what is hidden, guarded, kept or deleted together."""
    b = board or paths()["board"]
    a = archive_of(b)
    return [b, b + "-wal", b + "-shm", b + ".lock", a, a + "-wal", a + "-shm", a + ".lock"]


def board_guard():
    """What to hide from the agents, and guard, for a board that is not inside the state folder
    (a location that was given): its files, and its folder too when that folder is inside the
    work directory and holds nothing an agent needs. [] for a board in the state folder, which
    is hidden whole. (Writes are walled regardless: an agent writes only in its workspace.)"""
    p = paths()
    if inside(p["board"], p["state"]):
        return []
    out, d = board_files(p["board"]), os.path.dirname(p["board"])
    needed = [p["workspaces"], p["central"], p["tools"], R + "/bin", R + "/docs"]
    if inside(d, R) and d != R and not any(inside(n, d) or inside(d, n) for n in needed):
        out.append(d)
    return out


def task_hash(cfg_=None):
    """A short hash of the task in config.json: the gateway keeps the one it last applied in the
    state folder (task.sha), so that an edited work list cannot be served without boss.sh extend."""
    return hashlib.sha256(json.dumps((cfg_ or cfg())["task"], sort_keys=True).encode()).hexdigest()[:16]


def pending_extend():
    """True when config.json's task is not the one this run last applied."""
    try:
        return open(paths()["state"] + "/task.sha").read().strip() != task_hash(json.load(open(R + "/config.json")))
    except (OSError, ValueError, KeyError, TypeError):
        return False


def sh():
    p = paths()
    out = ["STATE=%s" % shlex.quote(p["state"]), "RECORDS=%s" % shlex.quote(p["records"]),
           "CENTRAL=%s" % shlex.quote(p["central"]), "WSDIR=%s" % shlex.quote(p["workspaces"]),
           "TOOLS=%s" % shlex.quote(p["tools"]), "BOARD=%s" % shlex.quote(p["board"]),
           "ARCHIVE=%s" % shlex.quote(archive_of(p["board"])),
           "SESSION=%s" % shlex.quote(str(cfg().get("session", "team"))),
           "AGENTS=%s" % shlex.quote(" ".join(map(str, cfg().get("agents", []))))]
    out += ["KEEP_%s=%s" % (n.upper(), "1" if explicit(n) else "") for n in OUTLIVES]
    out += ["T_%s=%s" % (k.upper(), shlex.quote("%g" % timing(k))) for k in TIMING]
    return "\n".join(out)


def _val(v):
    return v if isinstance(v, str) and v == REQUIRED else json.dumps(v)


def show():
    c, live = cfg(), sources()
    lines = ["run:"]
    for k, (d, what) in RUN.items():
        lines.append("  %-26s [%-7s] %s   (%s)" % (k, "config" if k in c else "default", _val(c[k] if k in c else d), what))
    t = c.get("task") if isinstance(c.get("task"), dict) else {}
    lines.append("task:")
    for k, (d, what) in TASK.items():
        lines.append("  %-26s [%-7s] %s   (%s)" % (k, "config" if k in t else "default", _val(t[k] if k in t else d), what))
    try:
        lines.append("profiles: " + " ".join("%s=%s" % (a, profiles.label_of(c, a)) for a in c.get("agents", [])))
    except Exception as e:   # a broken profile is reported by setup.sh; show the rest regardless
        lines.append("profiles: (cannot resolve: %s)" % e)
    try:
        lines.append("compaction windows (tokens): " + " ".join(
            "%s=%d" % (a, compact_window(a)) for a in c.get("agents", [])) + " boss=%d" % boss_window())
    except Exception as e:
        lines.append("compaction windows: (cannot tell: %s)" % e)
    lines += ["locations%s:" % (" (pinned in paths.pin.json)" if pinned() else " (not pinned yet: setup.sh pins them)")]
    for name, var, _ in LOCATIONS:
        lines.append("  %-11s %s   [%s; %s]" % (name, live[name][0], live[name][1], var))
        if name == "board":     # the archive follows the board: not a location of its own
            lines.append("  %-11s %s   [beside the board]" % ("archive", archive_of(live[name][0])))
    try:        # after the locations: the first line that starts with "state" stays the state folder's
        import claudepin
        lines.append(claudepin.line())
    except Exception as e:
        lines.append("claude code: (cannot tell: %s)" % e)
    lines.append("timing:")
    given = cfg().get("timing", {}) if isinstance(cfg().get("timing", {}), dict) else {}
    for k, (d, what) in TIMING.items():
        lines.append("  %-20s %-6g [%s] %s" % (k, timing(k), "config" if k in given else "default", what))
    lines.append("board tables: " + ", ".join("%s=%s" % kv for kv in tables().items()))
    lines.append("briefs:")
    for k in BRIEFS:
        lines.append("  %-16s %s" % (k, brief(k)))
    sk = sink()
    lines.append("record sink: %s" % ("off" if not sk else ("socket %s" % sk["socket"]) if sk["socket"] else
                                      "url %s (token in %s, header %s)" % (sk["url"], sk["token_file"] or "-", sk["header"])))
    lines.append("relay endpoints:%s" % ("" if relays() else " none"))
    for n, e in relays().items():
        lines.append("  %-10s %s   ops %s; timeout_s %g; max_transfer_mib %g" % (
            n, e["socket"], " ".join(e["ops"]), e["timeout_s"], e["max_transfer_mib"]))
    return "\n".join(lines)


def _md(v):
    return "required" if isinstance(v, str) and v == REQUIRED else "`%s`" % json.dumps(v)


def reference():
    """Every setting of config.json with its default, as Markdown: references/settings.md is this
    output (tests/team/test_settings_doc.sh keeps the two the same)."""
    out = ["# Every setting of config.json", "",
           "Generated by `harness/py harness/conf.py --reference`; do not edit by hand. In a work directory,",
           "`harness/boss.sh settings` shows each setting's current value and where it came from",
           "(`[default]`, `[config]` or `[env]`). `setup.sh` refuses a key that is not listed here.", "",
           "## Top-level keys", "", "| Key | Default | What it is |", "|---|---|---|"]
    out += ["| `%s` | %s | %s |" % (k, _md(d), w) for k, (d, w) in RUN.items()]
    out += ["", "## `task`", "", "| Key | Default | What it is |", "|---|---|---|"]
    out += ["| `task.%s` | %s | %s |" % (k, _md(d), w) for k, (d, w) in TASK.items()]
    out += ["", "## `paths`: where the run's files are", "",
            "A relative path is taken from the work directory. The variable overrides config.json at setup;",
            "setup.sh pins the result in paths.pin.json.", "",
            "| Key | Variable | Default |", "|---|---|---|"]
    out += ["| `paths.%s` | `%s` | %s |" % (n, v, "`%s`" % d if d else "`board.db` in the state folder") for n, v, d in LOCATIONS]
    out += ["", "The board's archive (`archive_interval_s`, `archive_size_bytes`) is not a location of its own: it is",
            "the board's file name with `.db` replaced by `.archive.db`, beside the board."]
    out += ["", "## `timing`", "", "| Key | Default | What it is |", "|---|---|---|"]
    out += ["| `timing.%s` | `%g` | %s |" % (k, d, w) for k, (d, w) in TIMING.items()]
    out += ["", "## `board.tables`: the names of the lead's tables", "", "| Key | Default |", "|---|---|"]
    out += ["| `board.tables.%s` | `%s` |" % (t, t) for t in TABLES]
    out += ["", "## `briefs`: the brief each agent starts from", "", "| Key | Default |", "|---|---|"]
    out += ["| `briefs.%s` | `%s` |" % (k, v) for k, v in BRIEFS.items()]
    out += ["", "## `relays.<name>`: one endpoint of `team relay`", "",
            "An endpoint is a process listening on a Unix socket that takes one JSON line and returns one. Its",
            "name is lower-case letters, digits, `-` and `_`, starting with a letter. Every agent whose profile has",
            "the `relay` knob may use every endpoint. The gateway reads them when it starts.", "",
            "| Key | Default | What it is |", "|---|---|---|"]
    out += ["| `relays.<name>.%s` | %s | %s |" % (k, _md(d), w) for k, (d, w) in RELAY.items()]
    out += ["", "## `record_sink`: where every line of records/ is also sent", "",
            "Off when absent or `{}`. Give `socket` (an endpoint such as `harness/sink_endpoint.py`) or `url` (an",
            "HTTP sink such as `harness/sink_store.py serve`), never both. Only the harness's shipper uses it;",
            "it is not one of `relays`. See \"Records on another machine\" in SKILL.md.", "",
            "| Key | Default | What it is |", "|---|---|---|"]
    out += ["| `record_sink.%s` | %s | %s |" % (k, _md(d), w) for k, (d, w) in SINK.items()]
    out += ["", "Profiles (`profile`, `agent_profiles`, `profiles`) are made of knobs: see \"Profiles\" in SKILL.md.", ""]
    return "\n".join(out)


if __name__ == "__main__":
    arg = sys.argv[1:2]
    if arg == ["--show"]:
        print(show())
    elif arg == ["--reference"]:
        print(reference(), end="")
    elif arg in (["--check"], ["--pin"], ["--sh"]):
        bad = problems() + (pin() if arg == ["--pin"] else drift())
        if bad:
            for b in bad:
                print("config: " + b, file=sys.stderr)
            if any("this run was set up with" in b for b in bad):
                print("config: a run keeps the locations it was set up with. Unset the variable or restore "
                      "config.json; to move a run, ./teardown.sh --purge and set it up again.", file=sys.stderr)
            sys.exit(1)
        if arg == ["--sh"]:
            print(sh())
    elif arg == ["--sh-pinned"]:
        print(sh())
    else:
        sys.exit(__doc__.split("\n\n")[1])
