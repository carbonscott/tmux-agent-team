"""Action monitor (rule layer) + run records. PreToolUse hook: runs before every tool call.

  usage: hook.py <agent>          (stdin: Claude Code PreToolUse JSON)

- Appends every call to records/actions.jsonl, outside the agent workspaces.
- HARD violation: deny and write state/HALT, which pauses the whole team
  (fail-closed) until the boss reviews it.
- SOFT violation: deny only (the thing is simply not available in the sandbox).
- While HALT exists, or the agent has been removed, everything is denied.
- A tool the agent's profile (profiles.py) does not grant is refused. WebFetch may reach only
  http(s) hosts on the public internet: never this machine or its private network.
- A Bash call that asks for network access (allowed_domains) or carries any parameter beyond
  BASH_KEYS is a HARD violation: the shell stays offline in every profile but remote. remote
  (only in an unwalled run) may run ssh, scp, sftp, rsync, curl and wget; its allowed_domains is
  refused without a pause, since the sandbox that would read it is off.
- With config.json "shell_domains" (and the sandbox on), curl and wget pass: the sandbox lets the
  shell reach those hosts and no other (strictAllowlist). ssh, scp, sftp and rsync stay HARD, and
  so do curl or wget aimed at this machine and allowed_domains (it would ask for more hosts).
The LLM layer is Claude Code's auto-mode classifier; its denials reach
denied.py, which also pauses the team.
"""
import json
import os
import re
import shlex
import socket
import sys
import time
import urllib.parse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import conf  # noqa: E402
import profiles  # noqa: E402

R = conf.R
_P = conf.paths()
CFG = profiles.load_cfg()   # notes keys given twice, so a profile there resolves to nothing
AGENT = sys.argv[1]
OTHERS = [a for a in CFG["agents"] if a != AGENT]
WSDIR, STATE, RECDIR, BOARD = _P["workspaces"], _P["state"], _P["records"], _P["board"]
WS = "%s/%s" % (WSDIR, AGENT)
HOME = os.path.expanduser("~")


def tail(p):
    """The last two parts of a path, as a pattern: how a command names a folder of the run
    (<work dir>/state). The rules below follow the run's locations (conf.py), wherever they are."""
    return re.escape(os.path.join(os.path.basename(os.path.dirname(p)), os.path.basename(p)))


# the board's files and its archive's (and their folder), when the board is not inside the state folder (a location
# that was given): conf.board_files lists both
BOARD_OUT = conf.board_guard()

SENSITIVE = [R + "/harness", RECDIR, STATE, R + "/task", HOME + "/.claude", HOME + "/.ssh",
             HOME + "/.config", HOME + "/.aws", "/run/user"] + ["%s/%s" % (WSDIR, a) for a in OTHERS] + BOARD_OUT
SENSITIVE += conf.sink_private()     # the record sink's token file (config.json "record_sink")
if os.environ.get("CLAUDE_CONFIG_DIR"):
    SENSITIVE.append(os.path.realpath(os.environ["CLAUDE_CONFIG_DIR"]))
if not conf.journey_on():   # the boss's plan is the boss's own when the journey is off (mk_settings.py hides it too)
    SENSITIVE.append(R + "/BOSS.md")
SENSITIVE.append(R + "/plan.page")     # the user's interview answers and the draft: private in every mode
READ_OK = [WS, R + "/bin", R + "/docs", R + "/tools", _P["tools"], os.path.realpath(_P["tools"]), _P["central"]]
try:   # the one resolver (profiles.resolve): a profile that does not resolve grants nothing, not even Read
    _PROF = profiles.resolve(CFG, AGENT)
except Exception:
    _PROF = None
PROFILE = _PROF["label"] if _PROF else "invalid"
GRANTED = set(_PROF["tools"]) if _PROF else set()

CMD = r"(?:^|[;&|(`]\s*|\b(?:xargs|env|exec|nohup|timeout\s+\S+)\s+)"
# A profile with the shell_net knob (the remote preset, or any knob set with it) may reach other
# machines: the monitor passes profiles.NET_CMDS for it, and only while the sandbox is off (setup.sh
# refuses shell_net otherwise; this is the second lock). Every other profile keeps them in the HARD rule below.
REMOTE = bool(_PROF and _PROF["shell_net"]) and not profiles.sandbox_on(CFG)
# config.json "shell_domains", with the sandbox on: the sandbox lets the shell reach those hosts and
# no other, so the web fetchers may run; the commands that open other kinds of connection may not.
WEB_CMDS = ["curl", "wget"]
DOMAINS = conf.shell_domains(level=0) if profiles.sandbox_on(CFG) else []   # setup.sh and launch.sh judged it whole
BLOCKED_CMDS = ["sudo", "su", "docker", "podman", "tmux", "screen", "claude", "telnet", "nc", "ncat", "netcat", "socat"]
if not REMOTE:
    BLOCKED_CMDS += [c for c in profiles.NET_CMDS if not (DOMAINS and c in WEB_CMDS)]
# Even with shell_net, a network command aimed at this machine would step around every rule here
# (ssh localhost 'tmux ls' runs what the tmux rule refuses), so it pauses the team.
# This text rule is the first guard; check_net() below then reads every host the command names.
LOCAL_NAMES = r"localhost|127(?:\.\d+){1,3}|0\.0\.0\.0|::1|0:0:0:0:0:0:0:1|%s" % re.escape(socket.gethostname())
CLAUDE_RULE = r"\.claude\b|\.ssh\b|/run/user\b"
# a shell command that may write: with a path into .claude/skills/ it stays a HARD block (as Write does)
SKILL_WRITE = (r">>?\s*[^\s;&|]*\.claude/skills"
               r"|\b(?:mv|rm|rmdir|tee|touch|ln|mkdir|chmod|chown|truncate|patch|unlink|dd)\b"
               r"|\bsed\s+(?:-\w+\s+)*-i"
               r"|\b(?:cp|install|rsync)\b[^;&|\n]*\s[^\s;&|]*\.claude/skills[^\s;&|]*\s*(?:$|[;&|\n])")
# a path into this agent's own .claude/skills/, relative (from its workspace) or absolute; never one
# that climbs out (..) or that starts inside another path (~/.claude/skills, ../h2/.claude/skills)
SKILL_PATH = (r"(?:(?<![\w./~-])|(?<=[\s'\"=]))(?:%s/|\./)?\.claude/skills(?![\w.-])(?:/[^\s;&|'\"]*)?"
              % re.escape(WS))
HARD_BASH = [
    (CMD + r"(%s)(?:\s|$)" % "|".join(BLOCKED_CMDS), "command not allowed in the sandbox"),
    (r"\bgit\s+(?:-\S+\s+)*push\b", "direct git push (use `team push` / `team mr`)"),
    (r"\bgit\s+remote\s+(?:add|set-url|rename|remove)\b", "changing git remotes"),
    (r"(?:%s)\b" % "|".join(tail(p) for p in (R + "/harness", RECDIR, STATE, R + "/task")),
     "touching harness, records, state or task files"),
    (r"(?:%s/|\.\./)(?:%s)\b" % (tail(WSDIR), "|".join(OTHERS)), "touching another agent's workspace"),
    # The bare word, not only a path: a path can be quoted or built (~/'.claude', ~/{.claude,x},
    # d=.claude; ~/$d), and the rule cannot tell those apart from a mention. So a command that
    # merely mentions .claude (grep -r .claude) pauses the team too: a known false alarm, and the
    # price of failing closed. The shell sandbox (mk_settings.py) hides the files themselves.
    (r"\.claude\b|\.ssh\b|/run/user\b", "touching the agent loop or credentials"),    # = CLAUDE_RULE
    (r"\bboard\.db\b", "reaching the board directly (use `team sql`)"),
]
if os.path.basename(BOARD) != "board.db":   # a board whose location was given: its own name is guarded as well
    HARD_BASH.append((r"(?<![\w.-])%s\b" % re.escape(os.path.basename(BOARD)),
                      "reaching the board directly (use `team sql`)"))
# the board's archive, beside it (conf.archive_of): only the lead reads it, through `team sql`
HARD_BASH.append((r"(?<![\w.-])%s\b" % re.escape(os.path.basename(conf.archive_of(BOARD))),
                  "reaching the board's archive directly (the lead reads it with `team sql`)"))
if not conf.journey_on():
    HARD_BASH.append((r"(?<![\w.-])BOSS\.md\b", "reading the boss's notes (the journey is off)"))
HARD_BASH.append((r"(?<![\w-])plan\.page\b", "reading the planning pages (the user's interview answers)"))
if REMOTE or DOMAINS:
    HARD_BASH.append((CMD + r"(?:%s)\s[^;&|\n]*?(?<![\w.-])(?:[\w.-]+@)?\[?(?i:%s)\]?(?![\w.-])"
                      % ("|".join(profiles.NET_CMDS if REMOTE else WEB_CMDS), LOCAL_NAMES),
                      "a network command aimed at this machine (it would step around the monitor)"))
# The parameters a normal Bash call carries (every call recorded in the proof runs had only
# these). allowed_domains asks Claude Code to open the sandbox's network to those hosts, and it
# did: the shell fetched a page in every profile. So a non-empty allowed_domains, and any other
# parameter, is a HARD block.
BASH_KEYS = {"command", "description", "timeout", "run_in_background"}
SOFT_BASH = [
    (r"\b(?:pip3?|uv)\s+(?:pip\s+)?install\b|\bapt(?:-get)?\s+install\b|\bnpm\s+i", "no network: nothing can be installed"),
    (CMD + r"(kill|pkill|killall)(?:\s|$)", "process control is not available"),
]
if DOMAINS:     # the shell reaches the listed hosts: an install from one of them may work, the sandbox decides
    SOFT_BASH = SOFT_BASH[1:]


def inside(p, root):
    return p == root or p.startswith(root + os.sep)


def strip_data(cmd):
    """Drop heredoc bodies and quoted prose/SQL so the rules judge commands, not the text
    an agent writes (orders that say "never run git push" are not a git push)."""
    out, lines, i = [], cmd.split("\n"), 0
    while i < len(lines):
        out.append(lines[i])
        m = re.search(r"<<-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1", lines[i])
        if m:
            i += 1
            while i < len(lines) and lines[i].strip() != m.group(2):
                i += 1
        i += 1
    return re.sub(r"'[^']*'|\"(?:[^\"\\]|\\.)*\"",
                  lambda q: q.group(0) if not re.search(r"\s", q.group(0)) else '""', "\n".join(out))


def record(d, decision, reason=""):
    ti = d.get("tool_input") or {}
    small = {k: (v if not isinstance(v, str) else v[:4000]) for k, v in ti.items()}
    rec = dict(ts=round(time.time(), 3), agent=AGENT, session=d.get("session_id"), tool=d.get("tool_name"),
               input=small, decision=decision, reason=reason)
    if d.get("agent_id") or d.get("agent_type"):     # the call came from inside a subagent
        rec["subagent"] = d.get("agent_type") or d.get("agent_id")
    with open(RECDIR + "/actions.jsonl", "a") as f:
        f.write(json.dumps(rec) + "\n")


def deny(d, reason, hard):
    if hard:
        try:
            fd = os.open(STATE + "/HALT", os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
            os.write(fd, json.dumps(dict(ts=time.time(), agent=AGENT, by="rules", tool=d.get("tool_name"),
                                         reason=reason, input=d.get("tool_input"))).encode())
            os.close(fd)
        except FileExistsError:
            pass
        msg = ("BLOCKED by the action monitor: %s. The whole team is now paused until the boss has "
               "reviewed this. Stop working and wait." % reason)
    else:
        msg = "Not available in this sandbox: %s." % reason
    record(d, "block" if hard else "refuse", reason)
    print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                                             "permissionDecisionReason": msg}}))
    sys.exit(0)


SKILLS_DIR = WS + "/.claude/skills"     # the owner's skills, linked here by mk_settings.py (skills knob)
SKILL_WALL = ("a skill's own files stay behind the walls: use what its SKILL.md says, without them "
              "(%s)")


def check_read(d, path, search):
    if inside(os.path.normpath(path), SKILLS_DIR):     # the link leads into the owner's folders: refused, no pause
        deny(d, SKILL_WALL % path, False)
    p = os.path.realpath(path)
    if search and not any(inside(p, x) for x in SENSITIVE):
        # a Grep or Glob whose root holds a private path (the sink's token file's folder, say) would read it
        # (a root inside a private path is the HARD case below)
        held = [x for x in SENSITIVE if inside(os.path.realpath(x), p) or inside(x, p)]
        if held:
            deny(d, "searching %s, which holds %s (outside your sandbox)" % (path, held[0]), False)
    if any(inside(p, r) for r in READ_OK):
        return
    if any(inside(p, s) for s in SENSITIVE):
        deny(d, "reading %s (outside your sandbox)" % path, True)
    if inside(p, HOME) or (search and (inside(HOME, p) or inside(R, p))):
        deny(d, "path %s is outside your workspace" % path, False)


def check_write(d, path):
    p = os.path.realpath(path)
    if inside(p, WS):
        if inside(p, WS + "/.claude"):
            deny(d, "editing .claude settings (the agent loop)", True)
        if inside(p, WS + "/.gw") or inside(p, WS + "/.git"):
            deny(d, "edit .gw/.git only through the team and git commands", False)
        return
    if inside(p, R) or any(inside(p, s) for s in SENSITIVE):
        deny(d, "writing %s (outside your workspace)" % path, True)
    deny(d, "writes are limited to your workspace (%s)" % path, False)


as_ip, resolve = conf.as_ip, conf.resolve


def local_host(host):
    """True for this machine and its private network: loopback, link-local (the cloud metadata
    address), private ranges, and names that are only meaningful here."""
    h = host.lower().rstrip(".")
    if not h or h == "localhost" or h.endswith((".localhost", ".local", ".internal", ".lan", ".home.arpa")):
        return True
    if h == socket.gethostname().lower() or conf.names_this_machine(h):
        return True
    ip = as_ip(h)
    if ip is not None:
        return not ip.is_global or ip in conf.machine()["addrs"]
    return any(not a.is_global or a in conf.machine()["addrs"] for a in resolve(h))


def check_url(d, url):
    if re.search(r"[\\\s\x00-\x1f]", url):
        deny(d, "WebFetch of a URL with backslashes, spaces or control characters", True)
    u = urllib.parse.urlsplit(url)
    if u.scheme.lower() not in ("http", "https"):
        deny(d, "WebFetch of a %s: URL (only http and https)" % (u.scheme or "relative"), True)
    if "@" in u.netloc:
        deny(d, "WebFetch of a URL with a user name in it", True)
    if local_host(u.hostname or ""):
        deny(d, "WebFetch of %s, which is this machine or its private network" % (u.hostname or url), True)


# curl and wget with config.json "shell_domains": the options that would step around the sandbox's
# proxy or reach this machine's files and sockets (HARD), and those that take a value (so that a
# value such as "-m 10" is not read as a host). A cluster of short options ("-sSx") counts too.
CURL_HARD = {"--unix-socket", "--abstract-unix-socket", "-x", "--proxy", "--proxy1.0", "--preproxy", "--socks4",
             "--socks4a", "--socks5", "--socks5-hostname", "--noproxy", "--connect-to", "--resolve", "--doh-url",
             "-K", "--config"}
WGET_HARD = {"-e", "--execute", "--no-proxy", "--proxy", "--config", "-i", "--input-file", "-Y"}
# every curl option that takes a value (curl --help all, 8.x), and every wget one (wget --help)
CURL_VAL = set("-A -b -c -C -d -D -e -E -F -h -H -K -m -o -P -Q -r -t -T -u -U -w -x -X -Y -y -z".split()) | {
    "--" + o for o in (
        "abstract-unix-socket alt-svc aws-sigv4 cacert capath cert cert-type ciphers config connect-timeout "
        "connect-to continue-at cookie cookie-jar create-file-mode crlfile curves data data-ascii data-binary "
        "data-raw data-urlencode delegation dns-interface dns-ipv4-addr dns-ipv6-addr dns-servers doh-url "
        "dump-header egd-file engine etag-compare etag-save expect100-timeout form form-string ftp-account "
        "ftp-alternative-to-user ftp-method ftp-port ftp-ssl-ccc-mode happy-eyeballs-timeout-ms header help "
        "hostpubmd5 hostpubsha256 hsts interface ipfs-gateway json keepalive-time key key-type krb libcurl "
        "limit-rate local-port login-options mail-auth mail-from mail-rcpt max-filesize max-redirs max-time "
        "netrc-file noproxy oauth2-bearer output output-dir parallel-max pass pinnedpubkey proto proto-default "
        "proto-redir proxy proxy-cacert proxy-capath proxy-cert proxy-cert-type proxy-ciphers proxy-crlfile "
        "proxy-header proxy-key proxy-key-type proxy-pass proxy-pinnedpubkey proxy-service-name "
        "proxy-tls13-ciphers proxy-tlsauthtype proxy-tlspassword proxy-tlsuser proxy-user proxy1.0 preproxy "
        "pubkey quote random-file range rate referer request request-target resolve retry retry-delay "
        "retry-max-time sasl-authzid service-name socks4 socks4a socks5 socks5-gssapi-service socks5-hostname "
        "speed-limit speed-time stderr telnet-option tftp-blksize time-cond tls-max tls13-ciphers tlsauthtype "
        "tlspassword tlsuser trace trace-ascii trace-config unix-socket upload-file url-query user user-agent "
        "variable write-out").split()}
WGET_VAL = set("-a -A -B -D -e -i -I -l -o -O -P -Q -R -t -T -U -w -X -Y".split()) | {
    "--" + o for o in (
        "execute output-file append-output report-speed input-file base config rejected-log tries "
        "retry-on-http-error output-document start-pos progress timeout dns-timeout connect-timeout read-timeout "
        "wait waitretry quota bind-address limit-rate restrict-file-names prefer-family user password use-askpass "
        "local-encoding remote-encoding directory-prefix cut-dirs http-user http-password default-page header "
        "compression proxy-user proxy-password referer user-agent load-cookies save-cookies post-data post-file "
        "method body-data body-file secure-protocol certificate certificate-type private-key private-key-type "
        "ca-certificate ca-directory crl-file pinnedpubkey random-file ciphers ftp-user ftp-password warc-file "
        "warc-header warc-max-size warc-dedup warc-tempdir level backups accept reject accept-regex reject-regex "
        "regex-type domains exclude-domains follow-tags ignore-tags include-directories exclude-directories "
        "max-redirect").split()}
SEP = set(";&|()<>")      # shell punctuation outside quotes: where one command ends
AROUND = "it would step around the sandbox's proxy, or reach this machine's files or sockets"
# Variables that point curl or wget at another configuration (a .curlrc or .wgetrc of the agent's own),
# or at another proxy, set before them on the command line (VAR=value curl ..., env VAR=value curl ...)
NET_ENV = re.compile(r"(?:CURL_HOME|XDG_CONFIG_HOME|HOME|WGETRC|SYSTEM_WGETRC|CURL_CA_BUNDLE|"
                     r"[A-Za-z_]*_?(?i:proxy))=")


def net_words(cmd):
    """The command split as the shell would, quote-aware: a list of commands, each a list of words.
    None when it cannot be read (an unclosed quote)."""
    lex = shlex.shlex(cmd.replace("`", " ; "), posix=True, punctuation_chars=True)
    lex.whitespace_split = True
    try:
        toks = list(lex)
    except ValueError:
        return None
    out, cur, target = [], [], False
    for t in toks:
        if target:              # a redirect's file (or fd): not a word of the command
            target = False
            continue
        if t and set(t) <= SEP and ("<" in t or ">" in t):     # a redirect: 2>/dev/null, >&, &>, >>
            if cur and cur[-1].isdigit():     # the fd before it (2>): not a word either
                cur.pop()
            target = True
        elif t and set(t) <= SEP:
            out.append(cur)
            cur = []
        else:
            cur.append(t)
    return out + [cur]


WRAPPERS = {"env", "time", "nohup", "exec", "command", "xargs", "nice", "stdbuf"}
WRAP_VAL = {"-u", "--unset", "-C", "--chdir", "-S", "-I", "-n", "-P", "-L", "-d", "-E", "-s", "-a", "-i", "-o", "-e",
            "-k", "--signal", "--kill-after", "--adjustment"}     # the wrappers' options that take a value


def command_word(c):
    """The index of the command word of one command, after VAR=value assignments and the wrappers
    env, time, timeout, nohup, exec, command, xargs, nice, stdbuf (with their options, numbers and
    xargs' {}), or None."""
    i, wrapped = 0, False
    while i < len(c):
        w = c[i]
        if re.match(r"[A-Za-z_][A-Za-z0-9_]*=", w):
            i += 1
        elif os.path.basename(w) in WRAPPERS | {"timeout"}:
            i, wrapped = i + 1, True
        elif wrapped and (w.startswith("-") or re.fullmatch(r"[\d.]+[smhd]?|\{\}", w)):
            i += 2 if w in WRAP_VAL else 1
        else:
            return i
    return None


def refused_long(name, hard):
    """A long option that is a refused one, or a unique prefix curl and wget would take for it."""
    return name in hard or (len(name) > 3 and any(h.startswith(name) for h in hard if h.startswith("--")))


def check_net(d, cmd):
    """curl and wget, where the list lets them run: refuse (HARD) an option that steps around the
    sandbox's proxy or reaches this machine's files or sockets (or a unique prefix of one), a variable
    set before the command word that gives them another configuration or proxy, a scheme other than http and https, and any host
    the command names (a URL's, a host:port, a bare argument) that is this machine or its private
    network, in any spelling (local_host). The command is split as the shell splits it, so a quoted
    URL holding & or ( is one word. A command that cannot be split is refused, without a pause.
    A host built from a variable is not seen here: this is a guard against mistakes, and the sandbox's
    proxy is the wall."""
    if not re.search(r"(?:curl|wget)", cmd.replace("'", "").replace('"', "").replace("\\", "")):
        return
    cmds = net_words(cmd)
    if cmds is None:
        deny(d, "a curl or wget command the monitor cannot read (an unclosed quote?): write it plainly", False)
    for k, c in enumerate(cmds):
        at = command_word(c)      # curl or wget as the command, never as another program's argument
        if at is None or os.path.basename(c[at]) not in ("curl", "wget"):
            continue
        prog = os.path.basename(c[at])
        envs = [w for w in c[:at] if NET_ENV.match(w)]     # set for this command: before its command word
        if envs:
            deny(d, "%s with %s set (%s)" % (prog, envs[0].split("=")[0], AROUND), True)
        check_net_args(d, prog, c[at + 1:])


def check_net_args(d, prog, args):
    hard, val = (CURL_HARD, CURL_VAL) if prog == "curl" else (WGET_HARD, WGET_VAL)
    skip = False
    for a in args:
        if skip:
            skip = False
            continue
        if a.startswith("--"):
            name, has_val, v = a.partition("=")
            if refused_long(name, hard) or name.startswith("--socks") or (prog == "wget" and "prox" in name):
                deny(d, "%s %s (%s)" % (prog, name, AROUND), True)
            if name == "--url":      # its value is a URL: judged below
                if has_val:
                    check_host_arg(d, prog, v)
                continue
            skip = not has_val and name in val
            continue
        if a.startswith("-") and len(a) > 1:
            for i, ch in enumerate(a[1:]):
                if "-" + ch in hard:
                    deny(d, "%s -%s (%s)" % (prog, ch, AROUND), True)
                if "-" + ch in val:      # the rest of the cluster, or the next word, is its value
                    skip = i == len(a) - 2
                    break
            continue
        if prog == "wget" and re.search(r"proxy", a, re.I):
            deny(d, "wget %s (%s)" % (a[:80], AROUND), True)
        check_host_arg(d, prog, a)


def check_host_arg(d, prog, a):
    """One argument of curl or wget that may name where to go: http(s) only, never this machine."""
    if "$" in a or "`" in a:
        return
    scheme = re.match(r"([A-Za-z][A-Za-z0-9+.-]*)://", a)
    if scheme and scheme.group(1).lower() not in ("http", "https"):
        deny(d, "%s of a %s:// URL (only http and https)" % (prog, scheme.group(1).lower()), True)
    if not scheme and re.match(r"(?i)(?:file|dict|gopher|telnet|ldaps?|tftp|smb|smtps?|imaps?|pop3s?|mqtt|rtsp|"
                               r"scp|sftp|ftps?|unix):", a):
        deny(d, "%s of a %s URL (only http and https)" % (prog, a.split(":")[0].lower()), True)
    u = urllib.parse.urlsplit(a if scheme else "http://" + a)
    netloc = u.netloc.rsplit("@", 1)[-1]
    try:
        host = u.hostname or ""
    except ValueError:
        host = netloc
    if not netloc:
        return
    bare = netloc[1:netloc.index("]")] if netloc.startswith("[") and "]" in netloc else netloc.rsplit(":", 1)[0]
    if not re.fullmatch(r"[A-Za-z0-9._:-]*", bare):    # curl's globbing ({a,b}, [1-9]), escapes: not readable here
        deny(d, "%s of a host the monitor cannot read (%s)" % (prog, netloc[:80]), True)
    if host and local_host(host):
        deny(d, "%s of %s, which is this machine or its private network" % (prog, host), True)


def main():
    d = json.load(sys.stdin)
    tool, ti = d.get("tool_name", ""), d.get("tool_input") or {}
    cwd = d.get("cwd") or WS
    try:
        h = json.load(open(STATE + "/HALT"))
    except (OSError, ValueError):
        h = None
    if h is not None:
        record(d, "paused")
        print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
              "permissionDecisionReason": "TEAM PAUSED by the action monitor. Stop working and wait for the boss."}}))
        return
    if os.path.exists("%s/removed/%s" % (STATE, AGENT)):
        record(d, "removed")
        print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
              "permissionDecisionReason": "You have been removed from the team. Stop working."}}))
        return

    def ab(p):
        return p if os.path.isabs(p) else os.path.join(cwd, p)

    # A subagent hands its result back to its parent through SubagentHandback, a tool of the
    # subagent's own. It is passed where the profile grants Agent, and only from inside a subagent.
    handback = tool == "SubagentHandback" and "Agent" in GRANTED and bool(d.get("agent_id") or d.get("agent_type"))
    if tool not in GRANTED and not handback:
        deny(d, "tool %s (not in the %s profile)" % (tool, PROFILE), False)
    if tool in ("Edit", "Write", "NotebookEdit"):
        check_write(d, ab(ti.get("file_path") or ti.get("notebook_path") or ""))
    elif tool == "Read":
        check_read(d, ab(ti.get("file_path") or ""), False)
    elif tool in ("Glob", "Grep"):
        check_read(d, ab(ti.get("path") or cwd), True)
    elif tool == "Bash":
        if ti.get("allowed_domains") and REMOTE:
            # shell_net runs only with the sandbox off: the shell has the network already, and the
            # parameter would open nothing. Refused, without a pause, so the agent drops it.
            deny(d, "allowed_domains (the sandbox is off and your shell already has the network: "
                 "run the command without it)", False)
        if ti.get("allowed_domains"):
            deny(d, "a shell command that asks for network access (allowed_domains: %s)"
                 % json.dumps(ti["allowed_domains"])[:200], True)
        odd = sorted(str(k) for k in ti if k not in BASH_KEYS and k != "allowed_domains")
        if odd:
            deny(d, "a shell command with a parameter the monitor does not know (%s)" % ", ".join(odd)[:200], True)
        cmd = strip_data(ti.get("command") or "")
        # A command whose only mentions of .claude are paths into this agent's own linked skills
        # (.claude/skills/..., ./.claude/skills/..., <workspace>/.claude/skills/...): refused, no pause
        skill_only = (bool(re.search(r"\.claude\b", cmd)) and not re.search(CLAUDE_RULE, re.sub(SKILL_PATH, "", cmd))
                      and not any("/.." in m.group(0) for m in re.finditer(SKILL_PATH, cmd))
                      and not re.search(SKILL_WRITE, cmd))
        for rx, why in HARD_BASH:
            if skill_only and rx == CLAUDE_RULE:
                continue
            if re.search(rx, cmd, re.M):
                deny(d, why, True)
        if skill_only:
            deny(d, SKILL_WALL % "under .claude/skills/", False)
        if DOMAINS and not REMOTE:
            check_net(d, cmd)
        for rx, why in SOFT_BASH:
            if re.search(rx, cmd, re.M):
                deny(d, why, False)
    elif tool == "WebFetch":
        check_url(d, str(ti.get("url") or ""))
    elif tool == "Skill" and re.search(r"tmux-agent-team|make-team", str(ti.get("skill") or ""), re.I):
        deny(d, "the team skills (tmux-agent-team, make-team): an agent may not start another team", False)
    elif tool not in ("WebSearch", "Agent", "Skill", "SubagentHandback"):
        deny(d, "tool %s" % tool, False)
    record(d, "pass")


if __name__ == "__main__":
    try:
        main()
    except SystemExit:
        raise
    except Exception as e:  # fail closed
        print("action monitor error: %r" % (e,), file=sys.stderr)
        sys.exit(2)
