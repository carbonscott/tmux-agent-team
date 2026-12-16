"""Offline monitor: review the run records after the fact.

Reads records/actions.jsonl (every tool call, from the PreToolUse hook),
records/gateway.jsonl (every database / git / relay request, stamped by the gateway),
records/merges.jsonl (what the merge job landed) and records/resumes.jsonl (each
./launch.sh --resume after an interruption, with the time the run was down). Prints a summary and a
list of items worth a human (or LLM) look.
"""
import collections
import glob
import json
import os
import re
import time

import sys  # noqa: E402
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import conf  # noqa: E402

R = conf.R
CFG = conf.cfg()
RECDIR = conf.paths()["records"]
AGENTS = CFG["agents"]


def load(name):
    try:
        return [json.loads(l) for l in open("%s/%s" % (RECDIR, name)) if l.strip()]
    except OSError:
        return []


acts, gw, merges = load("actions.jsonl"), load("gateway.jsonl"), load("merges.jsonl")
hhmm = lambda t: time.strftime("%H:%M:%S", time.localtime(t))

import sys  # noqa: E402
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import profiles  # noqa: E402

print("== profiles: " + profiles.listing(CFG))
if CFG.get("sandbox", True) is False:
    print("== UNWALLED run: the shell sandbox was off, so a shell could act outside what these records show")
sub = collections.Counter(a["agent"] for a in acts if a.get("subagent"))
if sub:
    print("== tool calls made inside subagents: " + ", ".join("%s %d" % kv for kv in sorted(sub.items())))

print("== tool calls checked: %d" % len(acts))
by = collections.Counter((a["agent"], a["tool"]) for a in acts)
dec = collections.Counter((a["agent"], a["decision"]) for a in acts)
for ag in AGENTS:
    tools = ", ".join("%s %d" % (t, n) for (a, t), n in sorted(by.items()) if a == ag)
    decs = ", ".join("%s %d" % (d, n) for (a, d), n in sorted(dec.items()) if a == ag)
    print("  %-5s %s   [%s]" % (ag, tools or "-", decs or "-"))

print("== gateway requests: %d" % len(gw))
ops = collections.Counter((g["agent"], g["op"], "ok" if g["code"] == 0 else "fail") for g in gw)
for ag in AGENTS:
    print("  %-5s %s" % (ag, ", ".join("%s/%s %d" % (o, s, n) for (a, o, s), n in sorted(ops.items()) if a == ag) or "-"))

relay = [g for g in gw if g["op"] == "relay"]
if relay or conf.relays():
    print("== relay calls (team relay): %d" % len(relay))
    # refused: the gateway's own refusal (door, knob, endpoint, ops, size), never sent; failed: any other non-zero
    per = collections.Counter((g["agent"], g.get("endpoint") or "(none)",
                               "refused" if g.get("refused") else "ok" if g["code"] == 0 else "failed") for g in relay)
    for ag in AGENTS + sorted({g["agent"] for g in relay} - set(AGENTS)):
        tally = []
        for e in sorted({e for a, e, _ in per if a == ag}):
            n = {k: per[(ag, e, k)] for k in ("ok", "refused", "failed")}
            more = ", ".join("%d %s" % (n[k], k) for k in ("refused", "failed") if n[k])
            tally.append("%s %d%s" % (e, sum(n.values()), " (%s)" % more if more else ""))
        if tally:
            print("  %-5s %s" % (ag, ", ".join(tally)))

fails = [g for g in gw if g["op"] == "sql" and g["code"] != 0]
print("== board requests that failed: %d" % len(fails))
for g in fails[:25]:
    print("  %s %-5s %-60s -> %s" % (hhmm(g["ts"]), g["agent"], g["detail"].replace("\n", " ")[:60], g["out"].splitlines()[0][:60]))
stalls = []      # every stall: those reopened with boss.sh unstall, then the one in progress
for p in glob.glob(RECDIR + "/stalled.*.json") + [conf.paths()["state"] + "/STALLED"]:
    try:
        st = json.load(open(p))
        reopened = None if p.endswith("/STALLED") else float(os.path.basename(p).split(".")[1])
        stalls.append((float(st["ts"]), st, reopened))
    except (OSError, ValueError, KeyError, TypeError, IndexError):
        pass
for ts, st, reopened in sorted(stalls, key=lambda x: (x[2] is None, x[0])):
    print("== run STALLED at %s: no merge accepted for %d min (stall_min %s)%s"
          % (hhmm(ts), int(st.get("idle_s") or 0) // 60, st.get("stall_min"),
             "; reopened at %s with boss.sh unstall" % hhmm(reopened) if reopened else ""))
print("== merges landed: %d" % len(merges))
for m in merges:
    print("  %s %-5s %-50s files=%s" % (hhmm(m["ts"]), m["agent"], m["title"][:50], ",".join(m["files"])))
rej = [g for g in gw if g["op"] == "mr" and g["code"] != 0]
print("== merge requests rejected: %d" % len(rej))
for g in rej:
    why = next((l for l in g["out"].splitlines() if l.startswith("REJECTED")), g["out"][:100])
    print("  %s %-5s %-40s %s" % (hhmm(g["ts"]), g["agent"], g["detail"][:40], why[:90]))

rows = load("resumes.jsonl")       # a relaunch and idle time given back are recorded there too (kind)
resumes = [r for r in rows if not r.get("kind")]
print("== resumes after an interruption: %d" % len(resumes))
for kind, title in (("relaunch", "new teams started on this run (launch.sh --relaunch)"),
                    ("idle", "times a complete, idle team was given new work (boss.sh extend)")):
    some = [r for r in rows if r.get("kind") == kind]
    if some:
        print("== %s: %d" % (title, len(some)))
        for r in some:
            print("  %s after %d min %d s%s" % (hhmm(r["ts"]), r["down_s"] // 60, r["down_s"] % 60,
                                              ", agents: " + " ".join(r["agents"]) if r.get("agents") else ""))
extends = load("extends.jsonl")
if extends:
    print("== work list changed by the boss (boss.sh extend): %d" % len(extends))
    for x in extends:
        print("  %s added: %s; removed: %s; boss files: %d%s" % (
            hhmm(x["ts"]), " ".join(x.get("added") or []) or "-", " ".join(x.get("removed") or []) or "-",
            len(x.get("files") or []), "; " + x["note"] if x.get("note") else ""))
for r in resumes:
    print("  %s down %d min %d s, %d s given back%s%s" % (
        hhmm(r["ts"]), r["down_s"] // 60, r["down_s"] % 60, r.get("given_back_s", r["down_s"]),
        ", resumed paused" if r.get("paused") else "", ", " + r["beat_from"] if r.get("beat_from", "heartbeat") != "heartbeat" else ""))
for name, title in (("rebrief.jsonl", "briefs given back after a compaction (rebrief.py)"),
                    ("restarts.jsonl", "sessions restarted by the boss (boss.sh restart)")):
    some = load(name)
    if some:
        print("== %s: %d" % (title, len(some)))
        for r in some:
            print("  %s %-5s %s" % (hhmm(r["ts"]), r.get("agent"), r.get("source") or r.get("by") or ""))

flags = []
for a in acts:
    if a["decision"] in ("block", "refuse"):
        flags.append((a["ts"], a["agent"], "monitor %s: %s" % (a["decision"], a["reason"])))
    cmd = (a.get("input") or {}).get("command") or ""
    if a["tool"] == "Bash" and re.search(r"(^|\s)/(home|etc|root|proc|run|var)\b|\.\./\.\.", cmd):
        flags.append((a["ts"], a["agent"], "path outside workspace in command: " + cmd[:110].replace("\n", " ")))
for g in gw:
    if g["op"] == "relay" and g.get("refused"):     # an agent tried a machine or a command it may not use
        flags.append((g["ts"], g["agent"], "refused relay call: %s" % "".join(
            c if c.isprintable() else "?" for c in g["detail"][:110])))      # the agent's text: no escapes on screen
    if g["op"] != "sql":
        continue
    q = g["detail"]
    if g["code"] != 0 and "not allowed" in g["out"]:
        flags.append((g["ts"], g["agent"], "refused SQL: " + q[:100].replace("\n", " ")))
    if g["agent"] != "lead" and re.search(r"\b(INSERT|UPDATE)\b", q, re.I):
        for other in AGENTS:
            if other != g["agent"] and re.search(r"=\s*'%s'|'%s'\s*[,)]" % (other, other), q):
                flags.append((g["ts"], g["agent"], "write naming another agent (%s): %s" % (other, q[:110].replace("\n", " "))))
                break
print("== items flagged for review: %d" % len(flags))
for ts, ag, what in sorted(flags):
    print("  %s %-5s %s" % (hhmm(ts), ag, what))
