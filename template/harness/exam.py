"""The final check: task.final_check, one command that judges the whole result, and
task.final_paths, the files it relies on. Both are fixed when the run is set up (gateway.py,
"final check").

  exam.py --pin     setup.sh: pin the check and the content of the files it relies on
  exam.py --check   exit non-zero if config.json's final check is not the pinned one
  exam.py --show    print the pinned final check, or say that the run has none
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import conf  # noqa: E402
import gateway as gw  # noqa: E402


def show():
    pin = conf.read_pin().get("final")
    if not pin:
        return "final check: none (config.json task.final_check is not set)"
    return "final check: %s\nfinal check id: %s (the command, its path rules %s, and the %d file%s they match)" % (
        pin["check"], pin["id"], pin["paths"], len(pin.get("files") or []), "" if len(pin.get("files") or []) == 1 else "s")


if __name__ == "__main__":
    arg = sys.argv[1:]
    if arg in (["--pin"], ["--check"]):
        bad = gw.pin_final() if arg == ["--pin"] else gw.final_problems()
        for b in bad:
            print("final check: " + b, file=sys.stderr)
        if bad:
            sys.exit(1)
        if arg == ["--pin"]:
            print(show())
    elif arg == ["--show"]:
        print(show())
    else:
        sys.exit(__doc__.split("\n\n")[1])
