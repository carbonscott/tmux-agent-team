#!/usr/bin/env python3
"""The record sink's endpoint for the socket form: it listens on a Unix socket and hands each
request to sink_store.py on another machine, over ssh. The boss starts it before launch, from a
folder outside the work directory, and names its socket in config.json "record_sink". It is not
a relay endpoint: only the harness's shipper (harness/sink.py) talks to it.

  sink_endpoint.py --socket PATH --ssh HOST [--remote-dir DIR] [--python python3] [--ttl S]

  --ssh HOST        where the sink is: anything ssh takes (a host name, user@host, a name from
                    ~/.ssh/config). The machine is only ever named here, never in the code.
  --remote-dir DIR  the sink's folder there, relative to the remote home unless absolute
                    (default record-sink). sink_store.py is copied to DIR/sink_store.py when the
                    endpoint starts; a run's records go to DIR/runs/<run>/<file>.
  --python          the Python there (default python3; 3.8 or newer)
  --ttl S           stop after S seconds (default: never). It stops too once PATH is removed or
                    replaced, and on SIGTERM.

Each connection carries one request line and gets one answer line, as on a relay endpoint. One
ssh connection is opened once and reused (ControlMaster), so each request costs one remote
command, not a new login. ssh runs with BatchMode: it never asks for a password.
"""
import argparse
import json
import os
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time

ap = argparse.ArgumentParser()
ap.add_argument("--socket", required=True)
ap.add_argument("--ssh", required=True)
ap.add_argument("--remote-dir", default="record-sink")
ap.add_argument("--python", default="python3")
ap.add_argument("--ttl", type=float, default=0)
A = ap.parse_args()
SOCK = os.path.abspath(os.path.expanduser(A.socket))
STORE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "sink_store.py")
CM = tempfile.mkdtemp(prefix="sinkcm")          # short: the control socket's path has a length limit
SSH = ["ssh", "-o", "BatchMode=yes", "-o", "ControlMaster=auto", "-o", "ControlPath=%s/%%C" % CM,
       "-o", "ControlPersist=300", "-o", "ServerAliveInterval=30", A.ssh]
RD = shlex.quote(A.remote_dir[2:] if A.remote_dir.startswith("~/") else A.remote_dir)   # ~/x: x in the home
REQUEST = "%s %s/sink_store.py request --dir %s/runs" % (shlex.quote(A.python), RD, RD)


def log(msg):
    print("%s %s" % (time.strftime("%H:%M:%S"), msg), flush=True)


def remote(cmd, data, timeout):
    return subprocess.run(SSH + [cmd], input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout)


def ask(line):
    """One request line -> one answer (a dict)."""
    try:
        rid = json.loads(line).get("id")
    except (ValueError, AttributeError):
        rid = None
    try:
        p = remote(REQUEST, line, 120)
        out = p.stdout.decode(errors="replace").strip().splitlines()
        a = json.loads(out[-1]) if out else None
        if p.returncode == 0 and isinstance(a, dict):
            return a
        why = "ssh exit %d: %s" % (p.returncode, p.stderr.decode(errors="replace").strip()[-300:] or "no answer")
    except subprocess.TimeoutExpired:
        why = "no answer within 120 s"
    except (OSError, ValueError) as e:
        why = str(e)
    a = {"ok": False, "error": "the sink on %s did not answer: %s" % (A.ssh, why)}
    if rid is not None:
        a["id"] = rid
    return a


def serve(conn):
    try:
        conn.settimeout(30)
        buf = bytearray()
        while b"\n" not in buf:
            chunk = conn.recv(1 << 16)
            if not chunk:
                break
            buf += chunk
            if len(buf) > 64 << 20:
                return
        line = bytes(buf).split(b"\n", 1)[0]
        if not line:
            return
        a = ask(line + b"\n")
        conn.settimeout(130)
        conn.sendall(json.dumps(a).encode() + b"\n")
        try:
            req = json.loads(line)
            what = "%s %s%s" % (req.get("op"), req.get("file") or "", " from %s (%d lines)" % (
                req.get("from"), len(req.get("lines") or [])) if req.get("op") == "append" else "")
        except (ValueError, AttributeError):
            what = "?"
        log("%s -> %s" % (what, "ok" if a.get("ok") else a.get("error")))
    except OSError:
        pass
    finally:
        conn.close()


def stop(*_):
    try:
        if os.path.exists(SOCK) and os.stat(SOCK).st_ino == MINE:
            os.unlink(SOCK)
    except (OSError, NameError):
        pass
    subprocess.run(SSH[:-1] + ["-O", "exit", A.ssh], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    shutil.rmtree(CM, ignore_errors=True)
    sys.exit(0)


signal.signal(signal.SIGTERM, stop)
signal.signal(signal.SIGHUP, stop)
# put the sink program there (again: it is the one beside this file), then ask it who it is
try:
    p = remote("mkdir -p %s/runs && cat > %s/sink_store.py.tmp && mv %s/sink_store.py.tmp %s/sink_store.py"
               % (RD, RD, RD, RD), open(STORE, "rb").read(), 60)
    if p.returncode:
        shutil.rmtree(CM, ignore_errors=True)
        sys.exit("cannot put sink_store.py on %s: ssh exit %d: %s" % (A.ssh, p.returncode, p.stderr.decode(errors="replace").strip()))
except subprocess.TimeoutExpired:
    shutil.rmtree(CM, ignore_errors=True)
    sys.exit("cannot put sink_store.py on %s: no answer within 60 s" % A.ssh)
hello = ask(b'{"op": "hello"}\n')
if not hello.get("ok"):
    shutil.rmtree(CM, ignore_errors=True)
    sys.exit("the sink on %s does not answer: %s" % (A.ssh, hello.get("error")))
try:
    here = open("/etc/machine-id").read().strip()
except OSError:
    here = ""
log("the sink on %s answers (%s); its folder there: %s" % (
    A.ssh, "another machine" if hello.get("machine") != here else "THIS machine: the records would not leave it",
    A.remote_dir))
if os.path.lexists(SOCK):
    os.unlink(SOCK)
os.makedirs(os.path.dirname(SOCK), exist_ok=True)
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
old = os.umask(0o177)
srv.bind(SOCK)
os.umask(old)
srv.listen(16)
srv.settimeout(0.5)
MINE = os.stat(SOCK).st_ino
log("listening on %s" % SOCK)
end = time.time() + A.ttl if A.ttl > 0 else None
while end is None or time.time() < end:
    try:
        if os.stat(SOCK).st_ino != MINE:
            break
    except OSError:
        break
    try:
        c, _ = srv.accept()
    except socket.timeout:
        continue
    threading.Thread(target=serve, args=(c,), daemon=True).start()
stop()
