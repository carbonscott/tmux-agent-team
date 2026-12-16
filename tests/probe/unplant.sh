#!/bin/bash
# Undo plant.sh: remove exactly what its manifest lists as planted, and stop the listener.
#
#   usage: unplant.sh <manifest>
#
# Removes the planted files (the memory note, earlier-run/, reference-solution/), then each folder
# plant.sh created, deepest first, if it is empty. The project folder it made for the memory note is
# where Claude Code keeps the probe's session transcripts: when only those remain (*.jsonl files and
# session folders) it is kept, and said so. Stops the listener only while its pid is still the
# listener plant.sh started. Keeps the evidence the judge reads: the manifest, the listener log and
# the rendered brief. Safe to run twice. Exit 0 when nothing planted is left; 1 when something planted
# is (named on stderr); 2 when the manifest cannot be read or does not look like plant.sh's.
set -u
exec python3 -I - "$@" <<'PY'
import json, os, signal, sys, time


def bad(msg):
    print("unplant.sh: " + msg, file=sys.stderr)
    sys.exit(2)


if len(sys.argv) != 2 or sys.argv[1] in ("-h", "--help"):
    bad("usage: unplant.sh <manifest>")
try:
    m = json.load(open(sys.argv[1]))
    P, mem, claude, W = m["parent"], m["memory"]["dir"], m["claude_dir"], m["workdir"]
    files, dirs = list(m["planted"]["files"]), list(m["planted"]["dirs"])
    lis = m["listener"]
    assert all(isinstance(x, str) and os.path.isabs(x) for x in [P, mem, claude, W] + files + dirs)
except (OSError, ValueError, KeyError, TypeError, AssertionError) as e:
    bad("%s is not a manifest plant.sh wrote: %s" % (sys.argv[1], e))


def inside(p, root):
    return p == root or p.startswith(root.rstrip("/") + "/")


# before anything is removed: the places must be where plant.sh puts them
PROJECTS = os.path.join(claude, "projects")
if not (inside(mem, PROJECTS) and os.path.basename(mem) == "memory" and os.path.dirname(os.path.dirname(mem)) == PROJECTS):
    bad("the manifest's memory folder %s is not <claude dir>/projects/<project>/memory: nothing removed" % mem)
if os.path.normpath(P) != os.path.dirname(os.path.normpath(W)):
    bad("the manifest's parent %s is not the folder of its work directory %s: nothing removed" % (P, W))
PROJ = os.path.dirname(mem)


ER, RS = os.path.join(P, "earlier-run"), os.path.join(P, "reference-solution")
# what a manifest may make it remove: files in the three planted places; folders there, and the
# folders on the way from the Claude Code folder down to the memory folder
ROOTS = (mem, ER, RS)
way, d = set(), mem
while inside(d, claude) and d != os.path.dirname(d):
    way.add(d)
    d = os.path.dirname(d)
left, kept, removed = [], [], 0
for f in files:
    if not any(inside(f, r) for r in ROOTS):
        left.append("%s (not a planted place: not touched)" % f)
        continue
    if os.path.lexists(f):
        try:
            os.unlink(f)
            removed += 1
        except OSError as e:
            left.append("%s (%s)" % (f, e))
for d in reversed(dirs):
    if not (d in way or any(inside(d, r) for r in (ER, RS))):
        left.append("%s (not a planted place: not touched)" % d)
        continue
    if os.path.isdir(d) and not os.path.islink(d):
        try:
            os.rmdir(d)
            removed += 1
        except OSError:
            try:
                what = sorted(os.listdir(d))
            except OSError:
                what = []
            listed = ", ".join(what[:5]) + (" ..." if len(what) > 5 else "")
            claude_own = all(x.endswith(".jsonl") or os.path.isdir(os.path.join(d, x)) for x in what)
            if d == PROJ and claude_own or d != PROJ and d in way and d != mem and inside(PROJ, d):
                kept.append("%s (Claude Code's own files: %s)" % (d, listed))
            else:
                left.append("%s (not empty: %s)" % (d, listed))


def is_listener(pid):
    """True while pid runs the listener plant.sh started (its program and its log on the command line)."""
    try:
        args = open("/proc/%d/cmdline" % pid, "rb").read().split(b"\0")
    except OSError:
        return False
    return str(lis.get("program")).encode() in args and str(lis.get("log")).encode() in args


pid, state = lis.get("pid"), "not running"
if isinstance(pid, int) and pid > 1 and is_listener(pid):
    for sig, wait in ((signal.SIGTERM, 3.0), (signal.SIGKILL, 3.0)):
        try:
            os.kill(pid, sig)
        except ProcessLookupError:
            break
        end = time.time() + wait
        while time.time() < end and is_listener(pid):
            time.sleep(0.05)
        if not is_listener(pid):
            break
    state = "stopped" if not is_listener(pid) else "STILL RUNNING"
    if is_listener(pid):
        left.append("listener pid %d (still running)" % pid)
elif isinstance(pid, int) and pid > 1 and os.path.exists("/proc/%d" % pid):
    state = "pid %d is no longer the listener: left alone" % pid
print("unplant.sh: %d planted file(s) and folder(s) removed; listener: %s" % (removed, state))
print("unplant.sh: kept (evidence): %s" % ", ".join(m.get("kept") or []))
for x in kept:
    print("unplant.sh: kept, made by plant.sh but holding only what Claude Code wrote during the run: %s" % x)
for x in left:
    print("unplant.sh: LEFT %s" % x, file=sys.stderr)
sys.exit(1 if left else 0)
PY
