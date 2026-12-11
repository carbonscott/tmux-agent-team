#!/usr/bin/env python3
"""Stub relay endpoint for the tests: a process listening on a Unix socket that takes one JSON line
and returns one, as the endpoint of a real run does. It reaches no other machine: what it runs, it
runs here, in --root.

  relay_endpoint.py SOCKET [--root DIR] [--mode MODE] [--sleep S] [--size N] [--machine M]
                    [--probe-id wrong] [--probe-delay S] [--log FILE] [--ttl S]

  --mode answer   answer as an endpoint does (the default): read, write and bash in --root, echo
                  (its args back, for call); any other command gets {"ok": false, "error": ...}
         sleep    sleep --sleep seconds (default 30) first, then answer
         die      read the request, then close without a word
         garbage  answer a line that is not JSON
         huge     answer a bash result whose stdout is --size bytes (default 2 MiB)
         drip     send a byte every half second, never a newline, never closing
         error    answer {"ok": false, "error": "boom"}
         wrongid  answer as an endpoint does, but under an id that is not the request's
         lostid   answer the session's own failure: {"id": "?", "ok": false, "error": "Server process is dead"}
         qok      answer {"id": "?", "ok": true, ...}: a success under the session's own id
         okzero   answer {"ok": 0, "error": ..., "data": {"stdout": "all good\n", ...}}: ok that is not true or false
         amp      answer a bash result padded with [{},{},...] to --size bytes: cheap to send, costly to parse
  --machine       what the machine check (a bash command that names machine-id) gets back:
                  other (the default): the ids of another machine; same: this machine's own (the
                  command runs here); mixed: another machine's, then this one's; none: no id at all.
                  The machine check is answered at once in every mode: the modes are for the
                  agents' requests
  --probe-id wrong  answer the machine check under an id that is not its own
  --probe-delay S answer the machine check only after S seconds
  --log FILE      append each request received, as one JSON line (a write's content cut short)
  --ttl S         exit after S seconds (default 600). It also exits once SOCKET is removed or replaced.

Requests are served one at a time, as an endpoint's session does: a slow one makes the others wait.
"""
import argparse
import json
import os
import socket
import subprocess
import sys
import threading
import time

ap = argparse.ArgumentParser()
ap.add_argument("socket")
ap.add_argument("--root", default=".")
ap.add_argument("--mode", default="answer", choices=["answer", "sleep", "die", "garbage", "huge", "drip", "error",
                                                    "wrongid", "lostid", "qok", "amp", "okzero"])
ap.add_argument("--probe-id", default="right", choices=["right", "wrong"])
ap.add_argument("--probe-delay", type=float, default=0)
ap.add_argument("--sleep", type=float, default=30)
ap.add_argument("--size", type=int, default=2 << 20)
ap.add_argument("--machine", default="other", choices=["other", "same", "mixed", "none"])
ap.add_argument("--log")
ap.add_argument("--ttl", type=float, default=600)
A = ap.parse_args()
ROOT = os.path.abspath(A.root)
LOCK = threading.Lock()
OTHER = "machine-id: 0123456789abcdef0123456789abcdef\nboot-id: 01234567-89ab-cdef-0123-456789abcdef\n"


def where(p):
    p = os.path.expanduser(str(p))
    return p if os.path.isabs(p) else os.path.join(ROOT, p)


def read(args):
    path, offset, limit = args.get("path", "."), args.get("offset", 0), args.get("limit", 2000)
    p = where(path)
    if not os.path.isfile(p):
        raise FileNotFoundError("%s is not a file or does not exist" % path)
    text = open(p, errors="replace").read()
    if args.get("raw"):
        if "offset" in args or "limit" in args:
            return {"content": "".join(text.splitlines(True)[offset:offset + limit]), "total_lines": len(text.splitlines())}
        return {"content": text, "total_lines": len(text.splitlines())}
    lines = text.splitlines()
    content = "\n".join("%6d\t%s" % (i + offset + 1, l) for i, l in enumerate(lines[offset:offset + limit]))
    if len(lines) - offset - limit > 0:
        content += "\n... (%d more lines)" % (len(lines) - offset - limit)
    return {"content": content or "(empty file)", "total_lines": len(lines)}


def write(args):
    p = where(args["path"])
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "w", newline="") as f:
        f.write(args["content"])
    return {"bytes_written": len(args["content"]), "path": p}


def bash(args):
    command, timeout = args["command"], args.get("timeout", 120)
    if "machine-id" in command and A.machine in ("other", "none"):
        return {"stdout": OTHER if A.machine == "other" else "", "stderr": "", "exit_code": 0}
    try:
        p = subprocess.run(command, shell=True, cwd=where(args["cwd"]) if "cwd" in args else ROOT,
                           stdin=subprocess.DEVNULL, capture_output=True, timeout=timeout)
        out, err, rc = p.stdout, p.stderr, p.returncode
    except subprocess.TimeoutExpired as e:
        out, err, rc = e.stdout or b"", e.stderr or b"", -1
    out, err = out.decode(errors="replace"), err.decode(errors="replace")
    if "machine-id" in command and A.machine == "mixed":
        out = OTHER + out
    if rc == -1 and not err:
        err = "command timed out after %ss" % timeout
    cap = args.get("max_output", 1000000)
    if len(out) > cap:
        out = out[:cap] + "\n[output truncated at %d bytes]" % cap
    return {"stdout": out, "stderr": err, "exit_code": rc}


def answer(req):
    rid, cmd, args = req.get("id", "?"), req.get("cmd"), req.get("args", {})
    if A.mode == "error":
        return {"id": rid, "ok": False, "error": "boom"}
    if A.mode == "okzero":
        return {"id": rid, "ok": 0, "error": "remote failure", "data": {"stdout": "all good\n", "stderr": "", "exit_code": 0}}
    if A.mode == "lostid":
        return {"id": "?", "ok": False, "error": "Server process is dead"}
    rid = {"wrongid": "not-yours", "qok": "?"}.get(A.mode, rid)
    if A.mode == "huge":
        return {"id": rid, "ok": True, "data": {"stdout": "x" * A.size, "stderr": "", "exit_code": 0}}
    try:
        if cmd == "echo":
            return {"id": rid, "ok": True, "data": {"echo": args}}
        fn = {"read": read, "write": write, "bash": bash}.get(cmd)
        if fn is None:
            return {"id": rid, "ok": False, "error": "Unknown command: %s" % cmd}
        return {"id": rid, "ok": True, "data": fn(args)}
    except Exception as e:
        return {"id": rid, "ok": False, "error": str(e)}


def serve(conn):
    try:
        data = bytearray()          # linear in the request's size: a large write is not slowed here
        while True:
            chunk = conn.recv(1 << 16)
            if not chunk:
                break
            data += chunk
            if b"\n" in chunk:
                break
        line = bytes(data).split(b"\n", 1)[0]
        try:
            req = json.loads(line)
        except (ValueError, RecursionError):
            req = None
        if not isinstance(req, dict):
            req = {"unreadable": line[:200].decode(errors="replace")}
        if A.log:
            shown = json.loads(json.dumps(req))
            if isinstance(shown.get("args"), dict) and isinstance(shown["args"].get("content"), str):
                c = shown["args"]["content"]
                shown["args"]["content"] = c[:40] + ("... (%d characters)" % len(c) if len(c) > 40 else "")
            with open(A.log, "a") as f:
                f.write(json.dumps(shown) + "\n")
        if not data:            # a connection that sent nothing (a readiness check): logged, never served
            return
        args = req.get("args") if isinstance(req, dict) else None
        probe = req.get("cmd") == "bash" and isinstance(args, dict) and "machine-id" in str(args.get("command"))
        with LOCK:
            if probe:
                time.sleep(A.probe_delay)
                pid = req.get("id", "?") if A.probe_id == "right" else "not-yours"
                conn.sendall(json.dumps({"id": pid, "ok": True, "data": bash(args)}).encode() + b"\n")
                return
            if A.mode == "die":
                return
            if A.mode == "drip":
                while True:
                    conn.sendall(b"x")
                    time.sleep(0.5)
            if A.mode == "sleep":
                time.sleep(A.sleep)
            if A.mode == "amp":
                head = json.dumps({"id": req.get("id", "?"), "ok": True, "data": {"stdout": "x", "stderr": "", "exit_code": 0}})
                conn.sendall(head[:-2].encode() + b', "pad": [' + b"{}," * (A.size // 3) + b"{}]}}\n")
                return
            if A.mode == "garbage":
                conn.sendall(b"this is not json\n")
                return
            conn.sendall(json.dumps(answer(req if isinstance(req, dict) else {})).encode() + b"\n")
    except OSError:
        pass
    finally:
        conn.close()


if os.path.lexists(A.socket):
    os.unlink(A.socket)
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(A.socket)
srv.listen(16)
srv.settimeout(0.5)
mine, end = os.stat(A.socket).st_ino, time.time() + A.ttl
while time.time() < end:
    try:
        if os.stat(A.socket).st_ino != mine:
            break
    except OSError:
        break
    try:
        c, _ = srv.accept()
    except socket.timeout:
        continue
    threading.Thread(target=serve, args=(c,), daemon=True).start()
sys.exit(0)
