#!/usr/bin/env python3
"""Serve one page folder to the user and collect what they enter (tmux-agent-team's own copy of make-goal's page server).

    python3 serve.py <folder> [--port 8765] [--local] [--until-sent]

The folder holds the page as index.html. The page posts the user's answers to
/answers on every change (see references/pages.md in this skill). This script writes them to:

    <folder>/answers.json   the latest answers; "done": true once the user pressed Send
    <folder>/answers.log    every save exactly as received, one line each

Port: the one given (default 8765), or the next free one above it. The banner says
which, and how to reach it:

    port forward    always printed: ssh -L <port>:localhost:<port> <this host>
    public link     printed when the host offers one. Today that is an exe.dev VM,
                    whose proxy serves ports 3000-9999 at https://<vm>.exe.xyz:<port>/
                    to people who can log in to the VM. Then the server listens on
                    every address, and takes answers only from this machine or from a
                    visitor the proxy logged in (it adds X-ExeDev-UserID).
    --local         listen on this machine only and print no public link.

With --until-sent the script exits once the user presses Send. Run it as a
background task: its exit is the signal that the round's answers are in.
Standard library only.
"""
import argparse, errno, functools, json, os, socket, threading, time
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

MAX_BODY = 1 << 20
LOOPBACK = {"127.0.0.1", "::1", "::ffff:127.0.0.1"}


class Handler(SimpleHTTPRequestHandler):
    until_sent = False
    need_identity = False          # off this machine, answers need the proxy's login header

    def end_headers(self):
        self.send_header("Cache-Control", "no-store")   # a rebuilt page shows at once
        super().end_headers()

    def log_message(self, fmt, *args):                  # keep the console to errors
        if not (len(args) > 1 and str(args[1])[:1] in "23"):
            super().log_message(fmt, *args)

    def do_POST(self):
        if urlsplit(self.path).path != "/answers":
            return self.send_error(404)
        origin = self.headers.get("Origin")
        if origin and urlsplit(origin).netloc not in (self.headers.get("Host"), self.headers.get("X-Forwarded-Host")):
            return self.send_error(403, "answers are taken only from this page")
        if self.need_identity and self.client_address[0] not in LOOPBACK and not self.headers.get("X-ExeDev-UserID"):
            return self.send_error(403, "answers are taken only from a logged-in visitor")
        size = int(self.headers.get("Content-Length") or 0)
        if not 0 < size <= MAX_BODY:
            return self.send_error(413)
        raw = self.rfile.read(size).decode("utf-8", "replace")
        try:
            record = json.loads(raw)
        except ValueError:
            return self.send_error(400, "the body is not JSON")
        stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
        with open(os.path.join(self.directory, "answers.log"), "a") as log:
            log.write(json.dumps({"received_at": stamp, "body": raw}) + "\n")
        saved = os.path.join(self.directory, "answers.json")
        with open(saved + ".tmp", "w") as f:
            json.dump(record, f, indent=2)
        os.replace(saved + ".tmp", saved)
        done = isinstance(record, dict) and record.get("done") is True
        reply = json.dumps({"saved": True, "done": done, "host": socket.gethostname(), "file": saved, "at": stamp}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(reply)))
        self.end_headers()
        self.wfile.write(reply)
        if done:
            print(f"SENT {stamp} -> {saved}", flush=True)
            if self.until_sent:
                threading.Thread(target=self.server.shutdown, daemon=True).start()


class DualStack(ThreadingHTTPServer):
    address_family = socket.AF_INET6

    def server_bind(self):
        self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)   # take IPv4 too
        super().server_bind()


def public_link(fqdn, port):
    """A link the host itself offers onto the internet, or None."""
    if fqdn.endswith(".exe.xyz") and 3000 <= port <= 9999:
        return f"https://{fqdn}:{port}/   (exe.dev: log in to the VM to open it)"
    return None


def bind(handler, port, local, tries=100):
    for p in range(port, port + tries):
        try:
            if local:
                return ThreadingHTTPServer(("127.0.0.1", p), handler), p
            return DualStack(("::", p), handler), p
        except OSError as e:
            if e.errno != errno.EADDRINUSE:
                raise
    raise SystemExit(f"no free port in {port}-{port + tries - 1}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("folder")
    ap.add_argument("--port", type=int, default=8765, help="first port to try (default 8765)")
    ap.add_argument("--local", action="store_true", help="listen on this machine only; no public link")
    ap.add_argument("--until-sent", action="store_true", help="exit once the user presses Send")
    args = ap.parse_args()
    folder = os.path.abspath(args.folder)
    if not os.path.isfile(os.path.join(folder, "index.html")):
        raise SystemExit(f"no index.html in {folder}")
    fqdn = socket.getfqdn()
    local = args.local or public_link(fqdn, args.port) is None
    Handler.until_sent = args.until_sent
    Handler.need_identity = not local
    server, port = bind(functools.partial(Handler, directory=folder), args.port, local)
    lines = [f"PORT {port}   serving {folder}",
             f"  on this machine  http://localhost:{port}/",
             f"  port forward     ssh -L {port}:localhost:{port} {fqdn}   then open http://localhost:{port}/"]
    link = None if args.local else public_link(fqdn, port)
    if link:
        lines.append(f"  public link      {link}")
    lines.append(f"  answers go to    {os.path.join(folder, 'answers.json')}")
    print("\n".join(lines), flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
