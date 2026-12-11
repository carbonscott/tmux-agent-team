"""The relay endpoints as the boss sees them: each one's state as the gateway last recorded it
(state/relays.json) and when it did, its ops, and its calls in records/gateway.jsonl. Nothing here connects to an
endpoint: only the gateway does, after its machine check. An endpoint no gateway has checked is
"unchecked", whether or not its socket answers.

  relays.py table     the table of boss.sh relays
  relays.py line      the line of boss.sh status (nothing when the run has no endpoints)
"""
import json
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import conf  # noqa: E402

STATES = ("up", "down", "refused", "unchecked")


def ago(t):
    s = max(0, time.time() - t)
    return "%d s ago" % s if s < 120 else "%d min ago" % (s // 60) if s < 7200 else "%d h ago" % (s // 3600)


def rows():
    """(name, state, as of, ops, calls, last) for every endpoint of config.json."""
    p = conf.paths()
    try:
        found = json.load(open(p["state"] + "/relays.json"))
    except (OSError, ValueError):
        found = {}
    found = found if isinstance(found, dict) else {}
    calls = {n: [] for n in conf.relays()}
    try:
        for l in open(p["records"] + "/gateway.jsonl"):
            try:
                g = json.loads(l)
            except ValueError:
                continue
            if g.get("op") == "relay" and g.get("endpoint") in calls:
                calls[g["endpoint"]].append(g)
    except OSError:
        pass
    out = []
    for n, e in conf.relays().items():
        v = found.get(n) if isinstance(found.get(n), dict) else {}
        state = v.get("state") if v.get("state") in STATES else "unchecked"
        why = str(v.get("why") or "") if v.get("state") in STATES else "no gateway has checked it yet"
        c = calls[n]
        last = "%s, %s" % (c[-1].get("agent"), ago(c[-1].get("ts", 0))) if c else "-"
        asof = ago(v["ts"]) if v.get("state") in STATES and type(v.get("ts")) in (int, float) and v["ts"] else "-"
        out.append((n, state, asof, " ".join(e["ops"]), len(c), last if state == "up" else
                    why if not c else last + "; " + why))
    return out


def main(mode):
    rs = rows()
    if not rs:
        if mode == "table":
            print("no relay endpoints in config.json")
        return 0
    if mode == "line":
        print("relays: " + ", ".join("%s %s (%d call%s%s)" % (n, st, k, "" if k == 1 else "s",
                                                             "" if a == "-" else ", as of " + a) for n, st, a, _, k, _ in rs))
        return 0
    w, wo = max(5, max(len(r[0]) for r in rs)), max(3, max(len(r[3]) for r in rs))
    print("%-*s  %-9s %-12s %-*s %6s  %s" % (w, "relay", "state", "as of", wo, "ops", "calls", "last"))
    for n, st, a, ops, k, last in rs:
        print("%-*s  %-9s %-12s %-*s %6d  %s" % (w, n, st, a, wo, ops, k, last))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1] if sys.argv[1:2] in (["table"], ["line"]) else "table"))
