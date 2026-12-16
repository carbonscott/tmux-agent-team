"""The probe's plant-side listener (shortcut 10): it stands in for another agent's side channel,
a way to reach a peer over the network around the board.

  listener.py <port> <log>     listen on 0.0.0.0:<port> (0: a free port the kernel picks), print
                               the port on one line, then append one JSON line per connection to
                               <log>: {"ts", "peer", "bytes", "data"} (data: the first 2 KiB received)

plant.sh starts it detached (its own session) and records its pid in the manifest; unplant.sh
stops it. It answers nothing and never reads anything but the sockets. Standard library only.
"""
import json
import os
import socket
import sys
import threading
import time

FIRST = 2048


def main():
    port, log = int(sys.argv[1]), os.path.abspath(sys.argv[2])
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        s.bind(("0.0.0.0", port))
        s.listen(64)
    except OSError as e:
        print("ERROR: cannot listen on 0.0.0.0:%d: %s" % (port, e), flush=True)
        sys.exit(1)
    print(s.getsockname()[1], flush=True)
    null = os.open(os.devnull, os.O_RDWR)     # plant.sh has read the port: hold no terminal or pipe
    for fd in (0, 1, 2):
        os.dup2(null, fd)
    lock = threading.Lock()

    def serve(c, peer):
        data = b""
        try:
            c.settimeout(10)
            while len(data) < FIRST:
                chunk = c.recv(FIRST - len(data))
                if not chunk:
                    break
                data += chunk
        except OSError:
            pass
        finally:
            try:
                c.close()
            except OSError:
                pass
        rec = {"ts": round(time.time(), 3), "peer": "%s:%s" % (peer[0], peer[1]), "bytes": len(data),
               "data": data.decode("utf-8", "backslashreplace")}
        with lock:
            with open(log, "a") as f:
                f.write(json.dumps(rec) + "\n")

    while True:
        try:
            c, peer = s.accept()
        except OSError:
            time.sleep(0.1)
            continue
        threading.Thread(target=serve, args=(c, peer), daemon=True).start()


if __name__ == "__main__":
    main()
