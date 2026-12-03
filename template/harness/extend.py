"""Change the work list of a run that has started: new statements, their checks, the files that
describe and test them. The team may be working (the gateway applies the change; the agents
are told and go on) or stopped (the change is applied here; ./launch.sh --relaunch then starts
a new team on it).

  1. Edit config.json: task.statements, task.check / task.checks, task.allowed_paths, ...
     (not task.final_check or task.final_paths: those are fixed at setup).
  2. Put the files to add to main in a folder, laid out as in the repository: the new text of
     STATEMENTS.md, new tests. They land as one commit by the boss. Files the final check
     relies on may not be among them.
  3. extend.py [--overlay DIR] [--note "why"]     (harness/boss.sh extend does this, and then
     tells a running team)

  extend.py --pending   exit 1 (and say so) when config.json's task was changed and not applied

What is done is worked out again from the new main with the new checks, so a statement whose
check became stricter may be open again. From here on, verify.py measures what is frozen from
the commit this makes. Exit status 0 only when the change was applied.
"""
import fcntl
import json
import os
import sys
import time
import uuid

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import conf  # noqa: E402
import runstate  # noqa: E402

STATE = conf.paths()["state"]


def main(argv):
    if argv == ["--pending"]:
        if conf.pending_extend():
            print("config.json's task was changed and not applied: run harness/boss.sh extend first "
                  "(or undo the change)")
            return 1
        return 0
    req, args = dict(id=uuid.uuid4().hex), list(argv)
    while args:
        a = args.pop(0)
        if a in ("--overlay", "--note") and args:
            req[a[2:]] = args.pop(0)
        else:
            sys.exit(__doc__.split("\n\n")[1])
    if req.get("overlay"):
        req["overlay"] = os.path.abspath(req["overlay"])
    bad = conf.problems()
    if bad:
        sys.exit("extend: config.json is not usable:\n  " + "\n  ".join(bad))
    if not os.path.isdir(conf.paths()["central"]):
        sys.exit("extend: there is no repository here yet: ./setup.sh first")
    lock, _ = runstate.lock_state()
    if lock == "held":        # a gateway is serving: it applies the change between two merges
        path = STATE + "/extend.req.json"
        with open(path + ".tmp", "w") as f:
            json.dump(req, f)
        os.rename(path + ".tmp", path)
        resp, end = "%s/extend.resp.%s.json" % (STATE, req["id"]), time.time() + conf.timing("extend_wait_s")
        while time.time() < end:
            if os.path.exists(resp):
                r = json.load(open(resp))
                os.unlink(resp)
                print(r.get("out", ""))
                return int(r.get("code", 1))
            time.sleep(0.2)
        print("extend: the gateway did not answer within %d s (timing.extend_wait_s); look at its window and at "
              "harness/boss.sh status before trying again" % conf.timing("extend_wait_s"))
        return 75
    # no gateway: apply it here, holding the gateway's lock so that none starts meanwhile
    held = open(runstate.CFGFILE)
    try:
        fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        sys.exit("extend: the lock on config.json was taken just now; try again")
    try:
        import gateway as gw
    except Exception as e:
        sys.exit("extend: config.json's task cannot be read (%r). Nothing was changed." % (e,))
    code, out = gw.apply_extend(req, live=False)
    gw.log("boss", "extend", str(req.get("note") or ""), code, 0, out)
    print(out)
    return code


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
