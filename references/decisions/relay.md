# The relay: work on other machines with the sandbox on

The question: an agent could reach another machine only in an unwalled run, which takes the
walls away from every agent for the whole run. Can the gateway carry that work instead, so that
the sandbox stays on? The answer built is `team relay`: one more gateway operation that sends an
agent's request on to an endpoint the boss started (a process listening on a Unix socket that
takes one JSON line and returns one) and logs it under the agent's name. `SKILL.md` ("Other
machines") says how to use it, and `references/design.md` ("Other machines: the relay") how it
works.

This record lists the decisions agreed before it was built, each with the option not taken and
why, then what was settled while building it and the limits that stay. The code is in
`template/harness/gateway.py` (op `relay`), `template/bin/team`, `template/harness/conf.py`
(`relays`) and `template/harness/profiles.py` (the knob), with the boss's view in
`template/harness/relays.py`. Its rules are tested against a stub endpoint
(`tests/stubs/relay_endpoint.py`) by `tests/team/test_relay.sh` and `tests/accept/relay.sh`, and
the outputs and timings quoted here come from runs against the same stub, except the endpoint's
own timings in decision 4. It was exercised by a live two-agent rehearsal with a real endpoint,
before the review fixes listed under "Changed in review", and by live pre-launch tests after the
first round of them; a recorded proof run is still to come.

## 1. The name: `team relay`, knob `relay`, config `relays`

| | |
|---|---|
| Chosen | `team relay`, the profile knob `relay`, the top-level key `relays` |
| Not taken | `team remote` |
| Why | The template already has a `remote` preset, and it does the opposite: it turns the walls off. Two features called "remote" with opposite safety would be read wrong in briefs, in `config.json` and in `boss.sh status`. |

## 2. Who may use it: a profile knob that grants every endpoint

| | |
|---|---|
| Chosen | A knob, `relay`. An agent whose profile has it may use every endpoint in `relays`. |
| Not taken | An `agents` list on each endpoint; or both a knob and lists |
| Why | Profiles are where the template grants every other capability, and a knob composes with the presets and with named profiles: `{"base": "sealed", "relay": true}` is `custom(relay)`, with exactly `sealed`'s tools. The knob grants no tool and opens nothing in the shell, so, unlike `shell_net`, it is allowed with the sandbox on. Per-endpoint lists can come later, if one endpoint turns out riskier than another. |
| Cost | Every agent with the knob may use every endpoint. An endpoint's `ops` is the one narrowing: `["read"]` makes one that agents can only read from. |

No preset has the knob, so every preset starts exactly the session it did before. The knob is
read from `config.json` at each call: taking it away from an agent stops its calls at once.

## 3. An endpoint that lands on this machine is refused

| | |
|---|---|
| Chosen | Refuse to serve it |
| Not taken | Warn at launch only; no check |
| Why | A session that connected back to this machine would be a way out of every sandbox, to the board, `main` and the owner's home. A warning at launch is a line the boss can miss while the gateway serves on. The check costs one remote command per endpoint each time its session starts. |

How it is done: the gateway sends the endpoint a `bash` command of its own that prints the
machine id and the boot id where it runs, and compares them with this machine's. A match is
refused for as long as that gateway runs; a check that gets no id back leaves the endpoint
`unchecked`, and it is not served. It is best effort, and says so in `SKILL.md`: it cannot see a machine that mounts this
machine's disk, nor a command run there that connects back here.

    relay self: refused, it lands on this machine (the same machine-id and boot-id): the gateway will not serve it

## 4. Size: `max_transfer_mib` per endpoint, 32 MiB by default, 1 to 256

| | |
|---|---|
| Chosen | Each endpoint has its own cap, `max_transfer_mib`: 32 MiB unless set, from 1 to 256, applied both ways (what an agent sends and what comes back). Every other request to the gateway keeps its 1 MiB limit. Text only. |
| Not taken | The gateway's 1 MiB for relay requests too; 4 MiB, leaving the endpoint as it was; one cap for every endpoint |
| Why | 1 MiB is the gateway's limit on any request file, and it is small for the logs and job outputs an agent reads on another machine. The endpoint the owner uses read each request in time that grew with the square of its size. Measured through a local session of it, a 32 MiB write took 94.6 s and a 16 MiB one 19.5 s; once its read loop was made linear (a change to that endpoint, made first), they took 0.65 s and 0.34 s. So 32 MiB became the default, where 4 MiB would otherwise have kept a write near one second. The cap is per endpoint because a log endpoint may need more than a busy one should get. |

Two rules keep the larger cap from leaking to other requests. Whether a request over 1 MiB is a
relay request from an agent with the knob, to a known endpoint, is decided on the request as
parsed, never on its first bytes; anything else over 1 MiB gets the gateway's old refusal word
for word. And content travels inside JSON, whole, at three hops (the request file, one line
through the endpoint, the agent's terminal), so a cap stays, and binary files are left out.

The cap costs memory. While the gateway handles a message it can take about 11 times the
message's size: measured with the stub endpoint, a 30 MiB answer holding one character outside
the Basic Multilingual Plane peaked at 325 MiB, and 30 MiB of plain text at 115 MiB. The range
stayed 1 to 256 as agreed; instead, messages over 1 MiB are parsed one at a time across all
agents, so the worst case is one parse, nearly 3 GB at 256, plus each agent's large message in
flight at about its size, and the boss chooses the cap with the machine's memory in mind.

    team relay hpc write huge.txt --file huge.txt      (33 MiB)
    ERROR: request too large for relay hpc: 34603147 bytes, at most 32 MiB each way (max_transfer_mib). Send less at a time.

## 5. One call at a time per agent

| | |
|---|---|
| Chosen | An agent's relay calls run one after another, as all of its requests do |
| Not taken | Several calls at once from one agent (a thread per call, or a queue per endpoint) |
| Why | The gateway already serves each agent's spool in order, and `team wait` blocks the same way. One agent with several calls in flight could hold several sessions at once, and one line per call in the log would no longer show what came before what. Long work belongs in the other machine's scheduler, not in one call. |
| Cost | A call holds the agent's other requests until it ends. Measured with stub endpoints that serve one request at a time: `team whoami` waited 4.2 s behind a 4 s call; two 3 s calls took 6.2 s from one agent and 3.2 s from two agents to two endpoints. |

## 6. No message channel from agents to the boss

| | |
|---|---|
| Chosen | None. An agent's brief tells it to tell the lead when an endpoint is not answering. |
| Not taken | A way for an agent to reach the boss, to report an endpoint that is down or ask for one |
| Why | A helper that could lobby the boss would have a way around the board and the merge job: the boss pauses, removes and extends, and a line to the boss is the kind of private channel rule 1 removes. The boss sees what the relay does without one: the gateway window, `records/gateway.jsonl` and `boss.sh relays`. |
| Cost | An endpoint that goes down is noticed when the boss looks: `down` in `boss.sh relays` (a call that finds no session records it), `code=69` in the gateway window. |

## 7. Large-file transfers are left for a later change

| | |
|---|---|
| Chosen | A separate change for `get` and `put`, run by the gateway with `rsync`, with limits of their own (per-file size, free disk, time) |
| Not taken | Building them with the relay |
| Why | Transfers have their own safety surface. The gateway runs outside the sandbox, so it must not follow a link an agent planted in its workspace (an `incoming` folder that points at the state folder, a `data` link that points at `~/.ssh`), and a large file can fill this machine's disk, which the board, the repositories and the records need. Reviewing them apart keeps each change small, and the relay alone covers commands, job scripts and logs. |
| Until then | Text only, at most `max_transfer_mib` per request and per answer |

## Defaults from the design

| Default | Why |
|---|---|
| A call ends after 100 s unless the agent asks for more with `--timeout`, up to the endpoint's `timeout_s` (540 s at most); the gateway gives up 15 s after that | Claude Code ends a Bash call after 2 minutes unless it is given a longer timeout. Long work goes to the remote scheduler. |
| Each endpoint lists the commands agents may send in `ops` (default `read`, `write`, `bash`) | Allows an endpoint for reading logs and data only. A name other than these three is sent with `team relay <name> call`, so a newer endpoint needs only a config change. |
| A write is logged as path, size and sha256, never its content | The log stays small and every write can still be matched to its file. |
| Refused during a pause, after time up, after a stall and for a removed agent; answered after the run completes, even past its deadline | The door's rules for `team sql`. After completion an agent may still need to cancel its remote jobs, so completion wins over the deadline. |
| The flags and the output of the endpoint's own client, plus `--cwd` and `call` | An agent's habits with that client carry over. |
| No change to the sandbox, the monitor, the `remote` preset or `shell_net` | The relay adds a path and removes nothing. A task that needs a full remote shell can still use an unwalled run. |

## Settled while building

| Point | What the code does |
|---|---|
| A socket path starting with `~` | Expanded to the home directory before the path must be absolute (the design's sample used one). It must also fit a Unix socket (107 bytes) and lie outside the agents' workspaces, where an agent could put a link to another socket of this machine. |
| When the machine check runs | At launch (`launch.sh`), when the gateway starts, before each call while the endpoint is not `up`, and again when the socket at the path is not the one checked (a restarted session). The boot id is compared too, which also catches a container on this machine's kernel. The gateway sends the check as `bash` whatever `ops` says: `ops` limits the agents, not the gateway. |
| What `setup.sh` refuses in `ops` | A name of the wrong shape (lower-case letters, digits, `_`), an empty list, a name given twice. Any well-shaped name is allowed, since `call` can send it; the design said "an unknown operation". |
| A write's answer | `Wrote <bytes> bytes to <path>` with the path the agent asked for and the bytes the gateway sent. The endpoint's own answer names an absolute path on the other machine (its account, its home) and counts characters, so it is neither shown nor logged. |
| Exit statuses | The remote status as it is; -1 (timed out there) is 124, and so is an endpoint that does not answer in time; 69 for an endpoint that cannot be used now for its session's sake (down, dropped the call after taking it, out of step, or `unchecked` for any reason), because 2 means a refusal by rule; 1 for an endpoint's error or an answer the gateway cannot use; 75 when the client got no answer in time or the gateway was busy with another large message. |
| How the client knows how long to wait | `bin/team` does not read `config.json`; the harness puts the longest call any endpoint allows in each agent's environment (`TEAM_RELAY_MAX_S`), as it does for `team wait`. |
| An endpoint whose machine check gets no id | Not served, and checked again before each call. Its state is `unchecked`, with the reason beside it. |

## Changed in review

A safety review, a live rehearsal and the docs' own list of loose ends led to these changes
before merge. Each is tested with stub endpoints.

| Change | Why |
|---|---|
| Each line to an endpoint carries a new 32-hex id, and only the answer with that id is taken (the endpoint's own `"?"` failure was taken too until the second round, below); another id gets exit 69 "answers out of step" and the endpoint is not served until a check passes again | An endpoint that answers every caller through one shared channel gives "the next line", and a remote command that writes into that channel could hand one agent's answer to another. |
| `ok` must be `true` or `false` | `0` with a success's output was printed as a success. |
| The configured socket path must itself be a socket, never a link, and a call goes only to the socket its own machine check saw | Otherwise a call could reach a socket no check had seen. |
| The door is checked again right before a call is sent; calls waiting on one machine check share its result | A pause that came during a 20 s check still let the call through; the client's wait now covers one check and the call. |
| An endpoint that drops a call after taking it says the command may have run | "Not answering" alone suggested nothing ran. |
| Over 1 MiB, a relay request or an endpoint's answer must be mostly text in a few JSON strings before it is parsed; every other request over 1 MiB keeps the old refusal word for word | Many small JSON values cost the parser about 27 times their size in memory. |
| A request file is read, and every answer written, through the spool's own folders without following a link (for every request, not only relay ones) | A link planted in an agent's answer folder made the gateway write wherever it pointed. |
| Four states with one name each (`up`, `down`, `refused`, `unchecked`) in every view, and `boss.sh relays` shows the gateway's own record and connects to nothing | One state had three names, and "up" meant only that a socket took a connection, even one never checked. |
| The `selftest.sh` socket step always writes its result, and no result is a `FAIL` | A session that skipped the step was reported as a pass. |
| The log line of a `bash` call keeps its `--cwd`; the window shows a short hash, the records the full one | The log is the record of remote commands; a full hash pushed the line past the window's width. |
| A call the gateway refused is marked `refused` and counted apart from failed calls | A pause refusal was counted as a failure, and a remote `exit 2` as a refusal. |
| `call` of a command other than `bash`, `read` and `write` sends its arguments exactly as given | `call` is for commands the template does not know; checking their arguments by the names of other commands' arguments was wrong. |
| A complete run answers relay calls even past its deadline | Two rules met; completion wins, so that agents can cancel remote jobs. |

A re-review and the docs' list of disagreements led to a second round:

| Change | Why |
|---|---|
| The gateway never runs git on an agent's workspace as the owner: every git command that reads a workspace runs in the checks' sandbox, and the fetch reads only the workspace's own `.git` and checks every object (not relay code) | Git honours what a repository says, and the agent writes its repository: a command named by the repository's own configuration, attributes or hooks ran as the owner, and the repository could make the gateway read another folder. The sandbox protects `.git/config` and `.git/hooks`, not every such route. |
| An answer under the session's own `"?"` id is never shown to the agent: exit 69, and the endpoint is `unchecked` | Anything that writes into the session's channel could have written it, so it could carry a forged error to the next caller. |
| Exit 2 only for refusals by rule; exit 69 for every state in which the endpoint cannot be used for its session's sake, `unchecked` included | A later call to an endpoint out of step got exit 2, which reads as a permission refusal, while the brief says 69 means "tell the lead". |
| One message over 1 MiB at a time across all agents (since the third round: only while it is read and parsed) | One wide character makes a message cost about 11 times its size in memory; one at a time keeps the worst case to one message. |
| A relay request within its cap that is not valid JSON says so | It got the 1 MiB refusal, which named the wrong limit. |
| The window says when an agent's spool cannot be opened, and when it opens again | An agent whose spool folder was replaced by a link went unserved with nothing on the boss's screen. |
| The client waits the call's time plus 60 s | One corner of the gateway's waits (another call's check, then its own) could outlast the client's 50 s and leave an answer behind. |
| `boss.sh relays` shows how old each recorded state is; a call that finds no session, or is dropped, records the endpoint as `down` | A dead session kept showing `up` while every call got exit 69. |
| `team relay` marks every endpoint that is not `up`, and the help and the brief say that 69 means "cannot be used now: tell the lead" | Only `refused` endpoints were marked, and "not answering" did not cover out of step or a dropped call. |

A third review pass and the docs' remaining disagreements led to a last round:

| Change | Why |
|---|---|
| Inside the wall, the gateway's git sees the workspace read-only and gets none of the gateway's environment; `selftest.sh` no longer cleans a dirty workspace through git, and asks the boss to remove it and run `./setup.sh` again (not relay code) | With the workspace writable inside the wall, a command the repository named could still change what the agent's own sandbox protects there, such as Claude Code's settings or `.git/config`. The walls around the gateway's git must never be looser than the agent's own. |
| A message over 1 MiB holds the large-message lock only while it is read and parsed; a request over 1 MiB that is refused anyway is refused at once | One agent's large call to a slow endpoint made every other large request, even a board request, wait and then be answered `busy`. |
| `busy` is answered like every other relay refusal: on stderr, logged as that agent's relay call with the code it gets | It came on stdout, logged with another op and code. |
| The client waits the call's time plus 60 s for every call, large messages included, at most 600 s | A large request at the longest call made the client wait 660 s, past Claude Code's longest Bash call and the brief's advice. |
| The help's line for exit 69 names an endpoint that has not passed its machine check | Since the second round, 69 covered `unchecked` endpoints too. |

## Limits that stay

- The other machine has no walls. What an agent runs there runs as the account of the boss's
  session. The relay protects this machine and the team's rules, not the other side.
- Agents with the knob whose endpoints reach the same remote account can interfere with each
  other's calls there, up to answering another agent's request in its place with the right id;
  the gateway cannot see it. Treat such agents as trusting each other, or give the knob to one
  agent per remote account.
- A message can take about 11 times its size in the gateway's memory while it is parsed; large
  messages are parsed one at a time, so choose `max_transfer_mib` with the machine's memory in
  mind.
- Remote output and remote error messages are passed through as the endpoint gives them, so they
  can name absolute paths and user names of the other machine. The gateway cannot tell what to hide.
- Each relay record keeps the first 1,500 characters of the remote stdout and stderr, like every
  other request's record, so remote output and the start of every file an agent reads are in
  `records/` and in archives. Do not point an endpoint at a place whose contents must not be
  recorded.
- The monitor does not judge remote commands: its rules drop quoted text that holds a space,
  and it passed `team relay hpc bash 'cat ~/.ssh/id_rsa'`. The gateway log is the record.
- A pause cannot stop a call already sent. The endpoint has no cancel; the call ends, and the
  next one is refused.
- The machine check is best effort, and `up` in the boss's view means the last check passed and
  no call has found the session gone since, not that it answers now.
- Out of scope: messages over the size cap, binary files, streaming output, cancelling a call on
  a pause, per-endpoint agent lists, and `get`, `put` and the transfers they would bring.
