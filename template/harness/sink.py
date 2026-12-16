"""The shipper: sends every line written to records/ to the record sink named in config.json
"record_sink", in order, where the sink keeps it and lines can only be added (sink_store.py).

  sink.py run            ship for as long as it runs: launch.sh starts it in the tmux window "sink"
  sink.py flush          stop the running shipper, ship what is left, once, then compare every file with
                         the sink's copy, line by line: exit 0 only when every line in records/ is on the
                         sink and identical; otherwise exit 1, naming every file that is behind, that the
                         sink refused, or that changed after shipping. teardown.sh runs it, after the
                         team has stopped and before anything is archived or deleted
  sink.py check          ask the sink once and print one line (launch.sh)
  sink.py line           the line of boss.sh status; connects to nothing (nothing when there is no sink)
  sink.py count          <local lines> <sink lines> <file> for every file, fetching the sink's lines and
                         comparing them with the local file ("differs at line <i>"); the last line says
                         whether every file is identical (exit 0) or not (exit 1) (boss.sh sink-count)
  sink.py fetch DIR      copy the sink's copy of this run into DIR, with the names records/ uses
                         (boss.sh sink-fetch DIR), for a judge that compares the two
  sink.py init           make this run's id, once (setup.sh); print it when there is a sink
  sink.py on             exit 0 when config.json names a sink

Every regular file in records/ is shipped, whatever its name and whenever it appears. A batch is
{"op": "append", "run": <run id>, "file": <name>, "from": <index of its first line>, "lines": [...]}.
The run id (state/sink_run) is made at setup: <session>-<YYYYmmdd-HHMMSS>. What has been shipped
(state/sink.json: per file, the lines and bytes the sink holds) survives a restart, so a restarted
shipper sends nothing twice; a batch that was sent but not recorded is sent again, and the sink
takes a resend of identical lines as already done. A last line with no newline is sent once the
file has not changed for SETTLE_S seconds (or at a flush): a halt.<ts>.json file is one such line.
When the sink cannot be reached, the shipper tries again with a growing wait (BACKOFF_MAX_S at
most). When the sink refuses a batch (it would change a line it holds), that file is not shipped
any more and the refusal stays in state/sink.json, to be seen in boss.sh status.

A line is what the frozen judge counts: the text between two newlines, and a last piece without
one. Lines are sent as text (UTF-8; a byte that is not UTF-8 travels as a surrogate escape).
"""
import fcntl
import json
import os
import re
import signal
import socket
import sys
import time
import urllib.error
import urllib.request
import uuid

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import conf  # noqa: E402

P = conf.paths()
STATE, RECDIR = P["state"], P["records"]
STATEFILE, RUNFILE, LOCKFILE, PIDFILE = (STATE + "/sink.json", STATE + "/sink_run", STATE + "/sink.lock",
                                         STATE + "/sink.pid")
NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}")     # the sink's rule for a file name
BATCH_LINES, BATCH_BYTES, LINE_MAX = 1000, 1 << 20, 32 << 20
SETTLE_S, POLL_S, BACKOFF_MAX_S, CALL_S = 3.0, 1.0, 15.0, 60.0


class SinkError(Exception):
    """The sink could not be reached, or answered with an error: try again later."""


class Refused(Exception):
    """The sink refused a batch by its rules: sending it again will not help."""


class Gone(Exception):
    """The run's state folder is gone: it was purged or archived."""


def now_s():
    return time.strftime("%H:%M:%S")


def say(msg):
    print("%s %s" % (now_s(), msg), flush=True)


def where(s):
    return ("socket " + s["socket"]) if s["socket"] else ("url " + s["url"])


# ------------------------------------------------------------------ the run id and the state file

def run_id(make=False):
    try:
        r = open(RUNFILE).read().strip()
        if NAME.fullmatch(r):
            return r
    except OSError:
        pass
    if not make:
        return None
    sess = re.sub(r"[^A-Za-z0-9._-]", "_", str(conf.cfg().get("session", "team"))).lstrip("._-") or "team"
    r = "%s-%s" % (sess[:96], time.strftime("%Y%m%d-%H%M%S"))
    os.makedirs(STATE, exist_ok=True)
    with open(RUNFILE + ".tmp", "w") as f:
        f.write(r + "\n")
    os.rename(RUNFILE + ".tmp", RUNFILE)
    return r


def load():
    try:
        d = json.load(open(STATEFILE))
        if isinstance(d, dict) and isinstance(d.get("files"), dict):
            return d
    except (OSError, ValueError):
        pass
    return {"files": {}}


def save(d):
    with open(STATEFILE + ".tmp", "w") as f:
        json.dump(d, f, indent=1)
    os.rename(STATEFILE + ".tmp", STATEFILE)


# ------------------------------------------------------------------ talking to the sink

def call(s, req, timeout=CALL_S):
    """Send one request, return the sink's answer (a dict with ok true). SinkError or Refused."""
    req = dict(req, id=uuid.uuid4().hex)
    body = json.dumps(req).encode() + b"\n"
    http = ""
    if s["socket"]:
        if not os.path.exists(s["socket"]):
            raise SinkError("no endpoint is listening at %s (no socket there): the boss must start it" % s["socket"])
        c = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        c.settimeout(timeout)
        try:
            c.connect(s["socket"])
            c.sendall(body)
            buf = bytearray()
            while b"\n" not in buf:
                chunk = c.recv(1 << 16)
                if not chunk:
                    break
                buf += chunk
                if len(buf) > 64 << 20:
                    raise SinkError("the answer is over 64 MiB")
        except OSError as e:
            raise SinkError("the endpoint at %s: %s" % (s["socket"], e))
        finally:
            c.close()
        raw = bytes(buf).split(b"\n", 1)[0]
    else:
        headers = {"Content-Type": "application/json"}
        if s["token_file"]:
            try:
                headers[s["header"]] = "Bearer " + open(s["token_file"]).read().strip()
            except OSError as e:
                raise SinkError("cannot read the token file: %s" % e)
        r = urllib.request.Request(s["url"], data=body, headers=headers, method="POST")
        try:
            with urllib.request.urlopen(r, timeout=timeout) as resp:
                raw = resp.read(64 << 20)
        except urllib.error.HTTPError as e:
            raw = e.read(1 << 16)
            try:
                a = json.loads(raw)
            except ValueError:
                a = None
            if not isinstance(a, dict) or "ok" not in a:
                raise SinkError("the sink answered HTTP %d: %s" % (e.code, raw[:200].decode(errors="replace").strip()))
            http = "HTTP %d: " % e.code
        except (OSError, ValueError) as e:
            raise SinkError("the sink at %s: %s" % (s["url"], getattr(e, "reason", e)))
    try:
        a = json.loads(raw)
    except ValueError:
        raise SinkError("the sink's answer is not JSON: %r" % raw[:200])
    if not isinstance(a, dict) or a.get("ok") not in (True, False):
        raise SinkError("the sink's answer has no ok: %r" % raw[:200])
    if "id" in a and a["id"] != req["id"]:
        raise SinkError("the sink's answer carries another request's id")
    if a["ok"] is not True:
        raise (Refused if a.get("refused") else SinkError)(http + str(a.get("error") or "the sink said no, without a reason"))
    return a


def this_machine():
    try:
        return open("/etc/machine-id").read().strip()
    except OSError:
        return ""


# ------------------------------------------------------------------ the local records

def names():
    """The regular files of records/ that are shipped, sorted."""
    try:
        ns = os.listdir(RECDIR)
    except OSError:
        return []
    out = []
    for n in sorted(ns):
        if not NAME.fullmatch(n) or n.endswith(".tmp"):
            continue
        try:
            if os.path.isfile(os.path.join(RECDIR, n)) and not os.path.islink(os.path.join(RECDIR, n)):
                out.append(n)
        except OSError:
            pass
    return out


def local_lines(n):
    """Lines in records/<n>, as the judge counts them: newlines, and a last piece without one."""
    k, last = 0, b"\n"
    try:
        with open(os.path.join(RECDIR, n), "rb") as f:
            for chunk in iter(lambda: f.read(1 << 20), b""):
                k += chunk.count(b"\n")
                last = chunk[-1:]
    except OSError:
        return 0
    return k + (0 if last == b"\n" else 1)


def next_batch(n, st, final):
    """(lines, bytes they take, partial) of records/<n> from where the sink stands, or None."""
    path = os.path.join(RECDIR, n)
    try:
        f = open(path, "rb")
    except OSError:
        return None
    with f:
        size = os.fstat(f.fileno()).st_size
        if size == st["offset"]:
            return None
        f.seek(st["offset"])
        data = f.read(BATCH_BYTES)
        while b"\n" not in data and len(data) < LINE_MAX:   # a line longer than one batch
            more = f.read(BATCH_BYTES)
            if not more:
                break
            data += more
        settled = time.time() - os.fstat(f.fileno()).st_mtime >= SETTLE_S
    pieces = data.split(b"\n")
    done, rest = pieces[:-1][:BATCH_LINES], pieces[-1]
    used = sum(len(p) + 1 for p in done)
    partial = False
    if not done and rest and (final or settled) and st["offset"] + len(rest) == size:
        done, used, partial = [rest], len(rest), True     # a last line without a newline
    if not done:
        return None
    return [p.decode("utf-8", "surrogateescape") for p in done], used, partial


def one_round(s, d, run, final=False):
    """Ship what records/ holds beyond what the sink has. Returns lines sent; raises SinkError."""
    sent = 0
    for n in names():
        st = d["files"].setdefault(n, {"lines": 0, "offset": 0})
        if st.get("refused"):
            continue
        try:
            size = os.lstat(os.path.join(RECDIR, n)).st_size
        except OSError:
            continue
        if size < st["offset"] or (st.get("partial") and size > st["offset"]):
            st["refused"] = ("records/%s changed after its lines were shipped (it is %s than what the sink holds): "
                             "the sink keeps the lines as they were sent" % (n, "shorter" if size < st["offset"] else
                                                                            "longer in its last line"))
            d.update(error=st["refused"], error_at=time.time())
            save(d)
            say("NOT SHIPPED: " + st["refused"])
            continue
        while True:
            b = next_batch(n, st, final)
            if b is None:
                break
            lines, used, partial = b
            try:
                a = call(s, {"op": "append", "run": run, "file": n, "from": st["lines"], "lines": lines})
            except Refused as e:
                st["refused"] = "the sink refused %s from line %d: %s" % (n, st["lines"] + 1, e)
                d.update(error=st["refused"], error_at=time.time())
                save(d)
                say("REFUSED: " + st["refused"])
                break
            st["lines"] += len(lines)
            st["offset"] += used
            st["partial"] = partial
            if a.get("count") not in (None, st["lines"]):
                say("note: the sink holds %s lines of %s, %d were expected" % (a.get("count"), n, st["lines"]))
            d.update(sent_at=time.time(), machine=a.get("machine", ""), error=None)
            save(d)
            sent += len(lines)
            say("sent %s lines %d-%d" % (n, st["lines"] - len(lines) + 1, st["lines"]))
    return sent


class Lock:
    """One shipper at a time per run: the daemon and a flush take state/sink.lock."""

    def __init__(self, wait):
        self.wait, self.f = wait, None

    def __enter__(self):
        if not os.path.isdir(STATE):
            raise Gone()
        self.f = open(LOCKFILE, "a")
        end = time.time() + self.wait
        while True:
            try:
                fcntl.flock(self.f, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return self
            except BlockingIOError:
                if time.time() >= end:
                    self.f.close()
                    raise SinkError("another shipper holds %s" % LOCKFILE)
                time.sleep(0.2)

    def __exit__(self, *a):
        self.f.close()


def need():
    s = conf.sink()
    if not s:
        sys.exit("no record sink: config.json has no \"record_sink\" (or it has a problem: harness/py harness/conf.py --check)")
    return s


def daemon():
    s = need()
    run = run_id(make=True)
    signal.signal(signal.SIGTERM, lambda *a: sys.exit(0))
    with open(PIDFILE, "w") as f:      # sink.py flush stops this process first
        f.write("%d\n" % os.getpid())
    say("shipping %s to the record sink (%s), run %s" % (RECDIR, where(s), run))
    wait, last_err = 0.0, None
    while True:
        try:
            with Lock(5):
                d = load()
                d["run"] = run
                one_round(s, d, run)
            if last_err:
                say("the sink answers again")
            wait, last_err = 0.0, None
            time.sleep(POLL_S)
        except Gone:
            say("the run's state folder is gone (put away or purged): stopping")
            return 0
        except SinkError as e:
            wait = min(BACKOFF_MAX_S, max(1.0, wait * 2))
            if str(e) != last_err:
                say("cannot ship now: %s (trying again, every %g s at most)" % (e, BACKOFF_MAX_S))
            last_err = str(e)
            try:
                with Lock(1):
                    d = load()
                    d.update(error=str(e), error_at=time.time())
                    save(d)
            except (SinkError, Gone):
                pass
            time.sleep(wait)


def stop_daemon():
    """Stop the shipper that runs for this run, however it was started (its pid is in state/sink.pid)."""
    try:
        pid = int(open(PIDFILE).read())
        if pid != os.getpid() and "sink.py" in open("/proc/%d/cmdline" % pid).read():
            os.kill(pid, signal.SIGTERM)
            for _ in range(50):
                if not os.path.exists("/proc/%d" % pid):
                    break
                time.sleep(0.1)
    except (OSError, ValueError):
        pass


def flush():
    s = conf.sink()
    if not s:
        return 0
    stop_daemon()
    if not os.path.isdir(STATE) or not os.path.isdir(RECDIR):
        print("record sink: nothing to send (no records/ or state/ here)")
        return 0
    run = run_id(make=True)
    limit = s["flush_s"]
    end, err = time.time() + limit, None
    while True:
        try:
            with Lock(max(1.0, end - time.time())):
                d = load()
                d["run"] = run
                one_round(s, d, run, final=True)
            err = None
            break
        except Gone:
            err = "the run's state folder is gone"
            break
        except SinkError as e:
            err = str(e)
            if time.time() + 2 > end:
                break
            time.sleep(2)
    d = load()
    total = missing = 0
    behind = []
    for n in names():
        k = local_lines(n)
        held = d["files"].get(n, {}).get("lines", 0)
        total += k
        if held < k:
            missing += k - held
            behind.append("%s %d" % (n, k - held))
    # every file the shipper refused or found changed after shipping, and every file whose lines on
    # the sink are not the lines here (a rewrite of the same size is found only by this comparison)
    bad = ["%s: %s" % (n, st["refused"]) for n, st in sorted(d["files"].items()) if st.get("refused")]
    if err is None:
        try:
            for n, what in compare(s, run)[1]:
                if not any(b.startswith(n + ": ") for b in bad):
                    bad.append("%s: %s" % (n, what))
        except (SinkError, Refused) as e:
            err = "cannot compare with the sink: %s" % e
    if not missing and not bad and err is None:
        print("record sink: every line in records/ is on the sink, identical (%d lines in %d files, run %s)"
              % (total, len(names()), run))
        return 0
    if missing:
        print("record sink: %d of %d lines in records/ are NOT on the sink (%s): %s"
              % (missing, total, ", ".join(behind), err or d.get("error") or "unknown"))
    elif err:
        print("record sink: the sink could not be checked: %s" % err)
    for b in bad:
        print("record sink: NOT the same on the sink: %s" % b)
    print("record sink: the records here and on the sink are NOT the same (run %s)" % run)
    return 1


def ago(t):
    x = max(0, time.time() - t)
    return "%d s ago" % x if x < 120 else "%d min ago" % (x // 60) if x < 7200 else "%d h ago" % (x // 3600)


def line():
    s = conf.sink()
    if not s:
        return 0
    d = load()
    total = held = 0
    for n in names():
        total += local_lines(n)
        held += min(d["files"].get(n, {}).get("lines", 0), local_lines(n))
    out = "record sink: %d/%d lines of records/ shipped (run %s, %s)" % (held, total, run_id() or "not made yet", where(s))
    out += ", last sent %s" % ago(d["sent_at"]) if d.get("sent_at") else ", nothing sent yet"
    if d.get("machine") and d["machine"] == this_machine():
        out += "; the sink runs on THIS machine, so the records are not off it"
    stuck = [n for n, st in d["files"].items() if st.get("refused")]
    if stuck:
        out += "; NOT SHIPPED any more: %s" % ", ".join(stuck)
    if d.get("error"):
        out += "; last error (%s): %s" % (ago(d.get("error_at") or 0), d["error"])
    print(out)
    return 0


def check():
    s = conf.sink()
    if not s:
        return 0
    run = run_id(make=True)
    try:
        a = call(s, {"op": "count", "run": run}, timeout=20)
    except (SinkError, Refused) as e:
        print("record sink: down (%s): %s. The shipper keeps trying; start the sink's endpoint" % (where(s), e))
        return 1
    m = a.get("machine") or ""
    what = ("on another machine" if m and m != this_machine() else
            "but it runs on THIS machine, so the records are not off it" if m else "machine not known")
    print("record sink: up (%s), %s; run %s, it holds %d lines of it" % (where(s), what, run, sum(a.get("files", {}).values())))
    return 0


def local_text(n):
    """The lines of records/<n>, as the sink keeps them (text; a last piece without a newline too)."""
    try:
        data = open(os.path.join(RECDIR, n), "rb").read()
    except OSError:
        return []
    ls = data.split(b"\n")
    if ls and ls[-1] == b"":
        ls.pop()
    return [x.decode("utf-8", "surrogateescape") for x in ls]


def sink_text(s, run, n, k):
    out = []
    while len(out) < k:
        a = call(s, {"op": "read", "run": run, "file": n, "from": len(out), "limit": 5000})
        if not a.get("lines"):
            break
        out += a["lines"]
    return out


def compare(s, run):
    """Fetch the sink's lines of every file and compare them line by line with records/.
    ([(local lines, sink lines, file, what differs or "")], [(file, what differs)])."""
    remote = call(s, {"op": "count", "run": run}).get("files", {})
    here = names()
    rows, diffs = [], []
    for n in sorted(set(here) | set(remote)):
        mine = local_text(n) if n in here else []
        theirs = sink_text(s, run, n, remote.get(n, 0)) if remote.get(n, 0) else []
        what = ""
        first = next((i for i, (a, b) in enumerate(zip(mine, theirs)) if a != b), None)
        if first is not None:
            what = "differs at line %d" % (first + 1)
        elif len(mine) != len(theirs):
            what = ("differs at line %d (%s)" % (min(len(mine), len(theirs)) + 1,
                    "not on the sink yet" if len(mine) > len(theirs) else "the sink has more lines than records/"))
        rows.append((len(mine), len(theirs), n, what))
        if what:
            diffs.append((n, what))
    return rows, diffs


def count():
    s = need()
    run = run_id()
    if not run:
        sys.exit("no run id yet: ./setup.sh makes it")
    try:
        rows, diffs = compare(s, run)
    except (SinkError, Refused) as e:
        sys.exit("record sink: cannot ask the sink: %s" % e)
    print("%8s %8s  %s" % ("local", "sink", "file (run %s)" % run))
    for k, r, n, what in rows:
        print("%8d %8d  %s%s" % (k, r, n, "" if not what else "   <- " + what))
    print("record sink: %s" % ("every file is identical here and on the sink, line by line" if not diffs
                               else "NOT identical: %d file(s) differ (%s)" % (len(diffs), ", ".join(n for n, _ in diffs))))
    return 1 if diffs else 0


def fetch(out):
    s = need()
    run = run_id()
    if not run:
        sys.exit("no run id yet: ./setup.sh makes it")
    out = os.path.abspath(out)
    if conf.inside(out, os.path.realpath(RECDIR)) or conf.inside(out, RECDIR):
        sys.exit("give a folder outside records/: the sink's copy is compared with records/, not put in it")
    try:
        files = call(s, {"op": "count", "run": run})["files"]
        if not isinstance(files, dict):
            sys.exit("record sink: fetch failed: the sink's list of files is not an object")
        # every name the sink returns must pass the store's own rule before it names a file here: a
        # sink (or whatever answers at its address) must not write ../x or /etc/x through this
        bad = [n for n in files if not isinstance(n, str) or not NAME.fullmatch(n) or n in (".", "..")
               or type(files[n]) is not int or files[n] < 0]
        if bad:
            sys.exit("record sink: fetch refused: the sink named %d file(s) that are not plain file names: %s"
                     % (len(bad), ", ".join(repr(n)[:80] for n in bad[:5])))
        os.makedirs(out, exist_ok=True)
        total = 0
        for n in sorted(files):
            with open(os.path.join(out, n), "wb") as f:
                i = 0
                while i < files[n]:
                    a = call(s, {"op": "read", "run": run, "file": n, "from": i, "limit": 5000})
                    if not a.get("lines"):
                        break
                    f.write(b"".join(l.encode("utf-8", "surrogateescape") + b"\n" for l in a["lines"]))
                    i += len(a["lines"])
            total += i
    except (SinkError, Refused, OSError) as e:
        sys.exit("record sink: fetch failed: %s" % e)
    print("fetched the sink's copy of run %s: %d files, %d lines, into %s" % (run, len(files), total, out))
    return 0


def main(argv):
    what = argv[1] if len(argv) > 1 else ""
    if what == "run":
        return daemon()
    if what == "flush":
        return flush()
    if what == "check":
        return check()
    if what == "line":
        return line()
    if what == "count":
        return count()
    if what == "fetch" and len(argv) == 3:
        return fetch(argv[2])
    if what == "init":
        r = run_id(make=True)
        s = conf.sink()
        if s:
            print("record sink: run %s, every line of records/ goes to %s" % (r, where(s)))
        return 0
    if what == "on":
        return 0 if conf.sink() else 1
    sys.exit(__doc__.split("\n\n")[1])


if __name__ == "__main__":
    sys.exit(main(sys.argv))
