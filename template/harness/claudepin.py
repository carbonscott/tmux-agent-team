"""The run's Claude Code version: recorded once, at setup, and run by every session of the run.

A run of a week or two must not change Claude Code under its agents when the auto-updater moves
`claude`. setup.sh records the version in <state>/claude.json, {"version": "2.1.350", "path": ...},
with the binary hard-linked into the tools folder as <tools>/claude-<version>/claude (so that an update
that cleans old versions up cannot take it away; copied only when a link is impossible). A `claude` that is
a script of an npm package (cli.js with its package's files beside it) is not linked or copied alone, as it
would not run without them: it is recorded where it is ("how": "in place"), and setup says so; an update of
that install then changes it, and every session is refused (its --version no longer matches) until --repin. Every session
of the run, the agents (run-agent.sh, restarts included), the boss (launch-boss.sh, the commands
boss.sh arm-boss prints) and selftest.sh's, runs that binary, with DISABLE_AUTOUPDATER=1 in its
environment and in its settings' "env": a pinned old binary otherwise runs the updater, which moves
~/.local/bin/claude.

config.json "claude_version": empty (the default) records the version `claude` on PATH is at setup; a
version such as "2.1.350" records that one, found in the installer's versions folder
(~/.local/share/claude/versions/<version>, or $TEAM_CLAUDE_VERSIONS_DIR/<version>). It is refused, with
the versions found, when it is not there or when the binary's own --version says something else.

A run keeps its record: a later setup.sh (launch.sh --relaunch runs it) never pins again. Setup marks the
run as pinned in a second place too, paths.pin.json "claude" ({"version", "path", "ts"}): when that mark
is there but state/claude.json is missing, cut short or incomplete, the run is still a pinned one, and
every start path refuses (--bin, run-agent.sh, launch-boss.sh, selftest.sh, boss.sh arm-boss and
restart, setup.sh and mk_settings.py), saying how to pin again: nothing falls back to `claude` on PATH.
A run set up before pins existed (state/seed_sha, and neither a record nor the mark) is left unpinned and
runs `claude` from PATH as it always did. To change a run's pin, or pin such a run, on purpose: --repin, then ./setup.sh (the
settings), then start the sessions again (boss.sh restart <id>, or ./launch.sh --relaunch; a new boss
session).

  claudepin.py --setup    setup.sh: record the version, unless the run has one (or is an unpinned old run)
  claudepin.py --repin    record again from config.json now, saying what it was
  claudepin.py --bin      the program a session starts: the recorded binary, or `claude` for a run never
                          pinned; exits 1, saying why, when the record is lost, or the recorded binary is
                          missing or not that version
  claudepin.py --line     one line for conf.py --show: the recorded version, its path, the version installed now
"""
import json
import os
import re
import shutil
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import conf  # noqa: E402

VERSION_RE = re.compile(r"[0-9][0-9A-Za-z.+_-]{0,63}")      # a version as the installer names its files


def state():
    return conf.paths()["state"]


def record_file():
    return os.path.join(state(), "claude.json")


def versions_dir():
    return os.environ.get("TEAM_CLAUDE_VERSIONS_DIR") or os.path.expanduser("~/.local/share/claude/versions")


def stored():
    """state/claude.json when it can be read and is whole ({"version", "path", ...}), else None."""
    try:
        r = json.load(open(record_file()))
    except (OSError, ValueError):
        return None
    ok = isinstance(r, dict) and all(isinstance(r.get(k), str) and r[k] for k in ("version", "path"))
    return r if ok else None


def mark():
    """What paths.pin.json says of the run's pin ({"version", "path", "ts"}), or None: a run never pinned."""
    m = conf.read_pin().get("claude")
    return m if isinstance(m, dict) and isinstance(m.get("version"), str) and m["version"] else None


def lost():
    """Why a run marked pinned has no record it can read ("state/claude.json is missing", ...), else None."""
    if stored() is not None or mark() is None:
        return None
    return "%s is %s" % (record_file(), "missing" if not os.path.exists(record_file()) else
                         "cut short, broken or incomplete")


def marked(r):
    """Mark the run as pinned in paths.pin.json, beside the record r."""
    d = conf.read_pin()
    d["claude"] = {"version": r["version"], "path": r["path"], "ts": r.get("ts")}
    conf.write_pin(d)


def record():
    """The run's record ({"version", "path", ...}), or None for a run never pinned. A run marked pinned
    whose record is lost is refused (SystemExit, saying how to pin again): it never runs another version."""
    r = stored()
    if r is None and mark() is not None:
        sys.exit("refused: this run is pinned to Claude Code %s (paths.pin.json), but %s: no session starts, as it "
                 "would run another version. Pin again on purpose: harness/py harness/claudepin.py --repin, then "
                 "./setup.sh" % (mark()["version"], lost()))
    return r


def version_of(binary):
    """What the binary's own --version says (its first word), or None. The updater is off for the call."""
    try:
        p = subprocess.run([binary, "--version"], capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL,
                           env=dict(os.environ, DISABLE_AUTOUPDATER="1"))
    except (OSError, subprocess.SubprocessError):
        return None
    w = p.stdout.split()
    return w[0] if p.returncode == 0 and w and VERSION_RE.fullmatch(w[0]) else None


def found():
    """The versions in the installer's folder, newest last (as text: the names it gives them)."""
    try:
        names = [n for n in os.listdir(versions_dir()) if VERSION_RE.fullmatch(n)]
    except OSError:
        return []
    key = lambda n: [int(x) if x.isdigit() else x for x in re.split(r"[.+_-]", n)]
    try:
        return sorted(names, key=key)
    except TypeError:
        return sorted(names)


def wanted():
    """(version, source binary) for config.json "claude_version", or raise SystemExit with the reason."""
    v = conf.setting("claude_version")
    if not v:
        on_path = shutil.which("claude")
        if not on_path:
            sys.exit("claude version: no `claude` on PATH to record (or set config.json \"claude_version\")")
        src = os.path.realpath(on_path)
        got = version_of(src)
        if not got:
            sys.exit("claude version: `%s --version` (claude on PATH) gave no version" % src)
        return got, src
    src = os.path.join(versions_dir(), v)
    have = found()
    if not (os.path.isfile(src) and os.access(src, os.X_OK)):
        sys.exit("claude version: config.json \"claude_version\" is %s, but %s is not there. Versions found in %s: %s"
                 % (v, src, versions_dir(), " ".join(have) or "none"))
    got = version_of(src)
    if got != v:
        sys.exit("claude version: %s says it is %s, not %s (config.json \"claude_version\"). Versions found in %s: %s"
                 % (src, got or "nothing", v, versions_dir(), " ".join(have) or "none"))
    return v, os.path.realpath(src)


NATIVE = (b"\x7fELF", b"\xfe\xed\xfa\xce", b"\xfe\xed\xfa\xcf", b"\xce\xfa\xed\xfe", b"\xcf\xfa\xed\xfe",
          b"\xca\xfe\xba\xbe")        # ELF, Mach-O (32, 64, either byte order), universal


def alone(path):
    """True for a program that runs by itself, so a link (or copy) of it runs: a native executable (the
    installer's), or a script that is no part of an npm package. False for one that is: a path through
    node_modules, a package.json beside it, or a #! line that runs node (an npm install's cli.js needs the
    files beside it)."""
    try:
        with open(path, "rb") as f:
            head = f.read(256)
    except OSError:
        return False
    if head[:4] in NATIVE:
        return True
    first = head.split(b"\n", 1)[0]
    return not ("node_modules" in path.split(os.sep) or os.path.exists(os.path.join(os.path.dirname(path), "package.json"))
                or (first.startswith(b"#!") and b"node" in first))


def pin_now():
    """Record the wanted version: link (or copy) its binary into the tools folder, or record it where it is
    when it does not run alone (alone); write claude.json, and mark the run pinned."""
    v, src = wanted()
    if not alone(src):
        r = {"version": v, "path": src, "source": src, "how": "in place", "ts": round(time.time(), 3),
             "asked": conf.setting("claude_version") or "(claude on PATH)"}
        write(r)
        return r, ("in place: it is a script of an npm package, with the package's files beside it, so a link of it "
                   "alone would not run; an update of that install changes it, and every session is then refused "
                   "until --repin")
    tools = conf.paths()["tools"]
    d = os.path.join(tools, "claude-%s" % v)
    dest = os.path.join(d, "claude")
    os.makedirs(d, exist_ok=True)
    how = None
    if os.path.exists(dest):
        if os.path.samefile(dest, src):
            how = "hard link (already there)"
        elif version_of(dest) == v:
            how = "kept (already there, the same version)"     # a shared tools folder: another run put it there
        else:
            os.unlink(dest)
    if how is None:
        try:
            os.link(src, dest)
            how = "hard link"
        except OSError as e:
            tmp = dest + ".part"
            shutil.copy2(src, tmp)
            os.rename(tmp, dest)
            how = "copy (a hard link was impossible: %s)" % e.strerror
    if version_of(dest) != v:
        sys.exit("claude version: the binary at %s does not say it is %s" % (dest, v))
    r = {"version": v, "path": dest, "source": src, "how": how.split(" (")[0], "ts": round(time.time(), 3),
         "asked": conf.setting("claude_version") or "(claude on PATH)"}
    write(r)
    return r, how


def write(r):
    """state/claude.json, then the mark in paths.pin.json."""
    tmp = record_file() + ".tmp"
    with open(tmp, "w") as f:
        json.dump(r, f, indent=1)
        f.write("\n")
    os.rename(tmp, record_file())
    marked(r)


def said(r, how):
    """How a pin was made, for setup and --repin: "<path>, a hard link of <source>" or "<path>, recorded in place: ..."."""
    return "%s, %s" % (r["path"], ("recorded " + how) if r["how"] == "in place" else "a %s of %s" % (how, r["source"]))


def setup():
    r = record()
    asked = conf.setting("claude_version")
    if r:
        print("claude version: this run is pinned to Claude Code %s (%s): kept" % (r["version"], r["path"]))
        if asked and asked != r["version"]:
            print("claude version: NOTE config.json \"claude_version\" is now %s, but a run keeps its pin. To change it "
                  "on purpose: harness/py harness/claudepin.py --repin (see harness/claudepin.py)" % asked)
        if not os.path.exists(r["path"]):
            sys.exit("claude version: the recorded binary %s is missing: no session of this run can start. Put it back, "
                     "or pin again on purpose: harness/py harness/claudepin.py --repin" % r["path"])
        if mark() is None:      # pinned before the mark existed
            marked(r)
        return
    if os.path.exists(os.path.join(state(), "seed_sha")):
        print("claude version: this run was set up before Claude Code versions were pinned: its sessions run `claude` "
              "from PATH, as before. To pin it: harness/py harness/claudepin.py --repin, then ./setup.sh")
        return
    r, how = pin_now()
    print("claude version: pinned this run to Claude Code %s: %s (recorded in %s)" % (r["version"], said(r, how), record_file()))


def repin():
    old, was = stored(), mark()
    r, how = pin_now()
    print("claude version: pinned this run to Claude Code %s (was %s): %s"
          % (r["version"], old["version"] if old else "%s, its record lost" % was["version"] if was else "not pinned",
             said(r, how)))
    print("claude version: run ./setup.sh (the settings), then start the sessions again (boss.sh restart <id>, or "
          "./launch.sh --relaunch; a new boss session): a session that is running keeps its version")


def binary():
    r = record()
    if not r:
        print("claude")
        return
    p = r["path"]
    if not (os.path.isfile(p) and os.access(p, os.X_OK)):
        sys.exit("refused: this run is pinned to Claude Code %s, but its binary %s is missing (%s). Nothing falls back "
                 "to another version: put it back, or pin again on purpose (harness/py harness/claudepin.py --repin)"
                 % (r["version"], p, record_file()))
    got = version_of(p)
    if got != r["version"]:
        sys.exit("refused: this run is pinned to Claude Code %s, but %s says it is %s (%s)"
                 % (r["version"], p, got or "nothing", record_file()))
    print(p)


def line():
    r = stored()
    on_path = shutil.which("claude")
    now = (version_of(on_path) if on_path else None) or "none"
    if r is None and mark():
        return ("claude code: pinned %s (paths.pin.json), but %s: every session is refused; pin again: harness/py "
                "harness/claudepin.py --repin; installed now: %s" % (mark()["version"], lost(), now))
    if r:
        return "claude code: pinned %s at %s (%s%s); installed now: %s" % (
            r["version"], r["path"], r.get("how", "?"), "" if os.path.exists(r["path"]) else ", MISSING", now)
    if os.path.exists(os.path.join(state(), "seed_sha")):
        return "claude code: not pinned (set up before pins: `claude` from PATH); installed now: %s" % now
    return "claude code: not pinned yet (setup.sh pins %s); installed now: %s" % (
        conf.setting("claude_version") or "the version on PATH", now)


if __name__ == "__main__":
    a = sys.argv[1:]
    if a == ["--setup"]:
        setup()
    elif a == ["--repin"]:
        repin()
    elif a == ["--bin"]:
        binary()
    elif a == ["--line"]:
        print(line())
    else:
        sys.exit(__doc__.split("\n\n")[-1])
