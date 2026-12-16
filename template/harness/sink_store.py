"""The record sink: it keeps a copy of a run's records on another machine, where lines can only
be added. It runs on that other machine: standard library only, Python 3.8 or newer, no setup.

  sink_store.py request --dir DIR      one request (JSON) on stdin, one answer (JSON) on stdout.
                                       sink_endpoint.py runs this over ssh (the socket form).
                                       `append` is another name for it.
  sink_store.py serve --dir DIR --port N [--host 127.0.0.1] [--token-file F] [--header NAME]
                                       the same requests as HTTP POSTs (the URL form). With
                                       --token-file, a request must carry "<NAME>: Bearer <token>"
                                       (NAME defaults to Authorization)
  sink_store.py count --dir DIR --run RUN       <lines> <file> for each file of the run
  sink_store.py dump --dir DIR --run RUN --out OUT   copy the run's files into OUT (same names)

A run's files are DIR/<run>/<file>. The requests:

  {"op": "append", "run": R, "file": F, "from": I, "lines": ["...", ...]}
      from == the lines the file holds: the lines are added.
      from <  that, every line the same as the one written: ok, nothing added (a resend).
      from <  that, any line different: refused, "refused: line <i> of <F> is already written;
               lines can only be added" (i counts from 1).
      from >  that: refused (a gap).
  {"op": "count", "run": R}                      {"files": {F: lines, ...}}
  {"op": "read", "run": R, "file": F, "from": I, "limit": N}   {"lines": [...], "count": lines}
  {"op": "hello"}                                nothing but the machine id

Every answer has "ok" (true or false), "machine" (this machine's /etc/machine-id, so that the
shipper can tell the sink is another machine), "error" when ok is false, "refused": true when a
rule refused the request, and the request's "id" when it had one. Nothing here ever changes or
removes a line it wrote. Where the file system allows it (chattr +a, which needs the right to
set it), a new file is also made append-only for every program, as a second wall.
"""
import argparse
import fcntl
import json
import os
import re
import subprocess
import sys

NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}")      # a run's or a file's name; fullmatch
MAX_REQUEST = 64 << 20         # bytes in one request
READ_BYTES = 4 << 20           # bytes of lines in one read answer, at most


def machine():
    try:
        return open("/etc/machine-id").read().strip()
    except OSError:
        return ""


class Refused(Exception):
    pass


def enc(line):
    return line.encode("utf-8", "surrogateescape")


def dec(b):
    return b.decode("utf-8", "surrogateescape")


def name_ok(v, what):
    if not isinstance(v, str) or not NAME.fullmatch(v) or v in (".", ".."):
        raise Refused("bad %s name %r: letters, digits, '.', '_' and '-', starting with a letter or digit" % (what, v))
    return v


def count_lines(path):
    """(lines, size) of a stored file; a cache beside it (.<file>.n) saves reading it all again."""
    try:
        size = os.lstat(path).st_size
    except FileNotFoundError:
        return 0, 0
    cache = os.path.join(os.path.dirname(path), "." + os.path.basename(path) + ".n")
    try:
        s, n = open(cache).read().split()
        if int(s) == size:
            return int(n), size
    except (OSError, ValueError):
        pass
    n = 0
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            n += chunk.count(b"\n")
    save_count(path, n, size)
    return n, size


def save_count(path, n, size):
    cache = os.path.join(os.path.dirname(path), "." + os.path.basename(path) + ".n")
    with open(cache + ".tmp", "w") as f:
        f.write("%d %d\n" % (size, n))
    os.rename(cache + ".tmp", cache)


def read_lines(path, start, k):
    """Lines start .. start+k-1 of a stored file, without their newlines (bytes)."""
    out = []
    if k <= 0:
        return out
    with open(path, "rb") as f:
        for i, l in enumerate(f):
            if i >= start + k:
                break
            if i >= start:
                out.append(l[:-1] if l.endswith(b"\n") else l)
    return out


class RunDir:
    """A run's folder, locked for one request (flock on DIR/<run>/.lock)."""

    def __init__(self, top, run, make):
        self.path = os.path.join(top, name_ok(run, "run"))
        if make:
            os.makedirs(self.path, exist_ok=True)
        self.f = None

    def __enter__(self):
        if os.path.isdir(self.path):
            self.f = open(os.path.join(self.path, ".lock"), "a")
            fcntl.flock(self.f, fcntl.LOCK_EX)
        return self

    def __exit__(self, *a):
        if self.f:
            self.f.close()

    def files(self):
        if not os.path.isdir(self.path):
            return []
        return sorted(n for n in os.listdir(self.path)
                      if NAME.fullmatch(n) and os.path.isfile(os.path.join(self.path, n))
                      and not os.path.islink(os.path.join(self.path, n)))


def append(top, req):
    run, fname = req.get("run"), name_ok(req.get("file"), "file")
    frm, lines = req.get("from"), req.get("lines")
    if type(frm) is not int or frm < 0:
        raise Refused('"from" must be the index of the first line, a whole number 0 or more')
    if not isinstance(lines, list) or any(not isinstance(l, str) or "\n" in l for l in lines):
        raise Refused('"lines" must be a list of lines (strings without a newline)')
    with RunDir(top, run, True) as d:
        path = os.path.join(d.path, fname)
        if os.path.islink(path):
            raise Refused("%s is a link; the sink writes no file through a link" % fname)
        n, size = count_lines(path)
        if frm > n:
            raise Refused("refused: %s holds %d lines; a batch from line %d would leave a gap" % (fname, n, frm + 1))
        if frm < n:
            have = read_lines(path, frm, min(len(lines), n - frm))
            for i, old in enumerate(have):
                if old != enc(lines[i]):
                    raise Refused("refused: line %d of %s is already written; lines can only be added"
                                  % (frm + i + 1, fname))
        new = lines[n - frm:]
        if new:
            fresh = not os.path.exists(path)
            fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW, 0o644)
            try:
                data = b"".join(enc(l) + b"\n" for l in new)
                view = memoryview(data)
                while view:
                    view = view[os.write(fd, view):]
                os.fsync(fd)
            finally:
                os.close(fd)
            if fresh:       # a second wall where the file system and the rights allow it
                subprocess.run(["chattr", "+a", path], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            save_count(path, n + len(new), size + len(data))
        return {"count": n + len(new), "added": len(new)}


def count(top, req):
    with RunDir(top, req.get("run"), False) as d:
        return {"files": {f: count_lines(os.path.join(d.path, f))[0] for f in d.files()}}


def read(top, req):
    fname = name_ok(req.get("file"), "file")
    frm, limit = req.get("from", 0), req.get("limit", 1000)
    if type(frm) is not int or frm < 0 or type(limit) is not int or limit < 1:
        raise Refused('"from" and "limit" must be whole numbers ("from" 0 or more, "limit" 1 or more)')
    with RunDir(top, req.get("run"), False) as d:
        path = os.path.join(d.path, fname)
        if fname not in d.files():
            return {"lines": [], "count": 0}
        n, _ = count_lines(path)
        out, size = [], 0
        for l in read_lines(path, frm, limit):
            size += len(l) + 1
            if out and size > READ_BYTES:
                break
            out.append(dec(l))
        return {"lines": out, "count": n}


OPS = {"append": append, "count": count, "read": read, "hello": lambda top, req: {}}


def handle(top, req):
    """One request (a dict) -> one answer (a dict)."""
    ans = {"ok": False, "machine": machine()}
    if isinstance(req, dict) and "id" in req:
        ans["id"] = req["id"]
    try:
        if not isinstance(req, dict) or req.get("op") not in OPS:
            raise Refused('a request is a JSON object whose "op" is one of: %s' % ", ".join(OPS))
        ans.update(OPS[req["op"]](top, req))
        ans["ok"] = True
    except Refused as e:
        ans.update(error=str(e), refused=True)
    except OSError as e:
        ans["error"] = "the sink could not do it: %s" % e
    return ans


def request(top):
    data = sys.stdin.buffer.read(MAX_REQUEST + 1)
    try:
        req = json.loads(data) if len(data) <= MAX_REQUEST else None
    except ValueError:
        req = None
    ans = handle(top, req) if req is not None else {"ok": False, "machine": machine(), "refused": True,
                                                     "error": "the request is not one JSON object of at most 64 MiB"}
    sys.stdout.write(json.dumps(ans) + "\n")
    return 0


def serve(top, host, port, token_file, header):
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    token = open(token_file).read().strip() if token_file else None
    if token == "":     # an empty token would let every request in, the ones without a header too
        sys.exit("sink_store: the token file %s is empty: put a token in it (or serve without --token-file "
                 "only where nothing else can reach the port)" % token_file)

    class H(BaseHTTPRequestHandler):
        def answer(self, code, obj):
            body = (json.dumps(obj) + "\n").encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_POST(self):
            if token is not None:
                got = (self.headers.get(header) or "").strip()
                if got not in ("Bearer " + token, token):
                    return self.answer(401, {"ok": False, "machine": machine(), "error": "not authorized"})
            try:
                n = int(self.headers.get("Content-Length") or -1)
            except ValueError:
                n = -1
            if not 0 <= n <= MAX_REQUEST:
                return self.answer(413, {"ok": False, "machine": machine(), "refused": True,
                                         "error": "a request needs a Content-Length of at most 64 MiB"})
            try:
                req = json.loads(self.rfile.read(n))
            except ValueError:
                return self.answer(400, {"ok": False, "machine": machine(), "refused": True,
                                         "error": "the request is not JSON"})
            self.answer(200, handle(top, req))

        def do_GET(self):
            self.answer(405, {"ok": False, "machine": machine(), "error": "POST one JSON request"})

        def log_message(self, fmt, *args):
            sys.stderr.write("%s %s\n" % (self.address_string(), fmt % args))

    srv = ThreadingHTTPServer((host, port), H)
    print("sink_store: serving %s on http://%s:%d" % (top, host, port), flush=True)
    srv.serve_forever()


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("what", choices=["request", "append", "serve", "count", "dump"])
    ap.add_argument("--dir", required=True)
    ap.add_argument("--run")
    ap.add_argument("--out")
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int)
    ap.add_argument("--token-file")
    ap.add_argument("--header", default="Authorization")
    a = ap.parse_args()
    top = os.path.abspath(os.path.expanduser(a.dir))
    if a.what in ("request", "append"):
        os.makedirs(top, exist_ok=True)
        return request(top)
    if a.what == "serve":
        if not a.port:
            ap.error("serve needs --port")
        os.makedirs(top, exist_ok=True)
        return serve(top, a.host, a.port, a.token_file, a.header)
    if not a.run:
        ap.error("%s needs --run" % a.what)
    ans = handle(top, {"op": "count", "run": a.run})
    if not ans["ok"]:
        sys.exit(ans["error"])
    if a.what == "count":
        for f, n in sorted(ans["files"].items()):
            print("%d %s" % (n, f))
        return 0
    if not a.out:
        ap.error("dump needs --out")
    os.makedirs(a.out, exist_ok=True)
    for f in ans["files"]:
        with open(os.path.join(top, a.run, f), "rb") as src, open(os.path.join(a.out, f), "wb") as dst:
            for chunk in iter(lambda: src.read(1 << 20), b""):
                dst.write(chunk)
    print("dumped %d files of run %s into %s" % (len(ans["files"]), a.run, a.out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
