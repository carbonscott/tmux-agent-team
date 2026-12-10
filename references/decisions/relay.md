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
(`relays`) and `template/harness/profiles.py` (the knob). Its rules are tested against a stub
endpoint (`tests/stubs/relay_endpoint.py`) by `tests/team/test_relay.sh`, and the outputs and
timings quoted here come from runs against the same stub, except the endpoint's own timings in
decision 4. No team has used it in a real run yet.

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
unserved. It is best effort, and says so in `SKILL.md`: it cannot see a machine that mounts this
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
| Cost | An endpoint that goes down is noticed when the boss looks: `code=69` in the gateway window, `down` in `boss.sh relays`. |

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
| Refused during a pause, after time up, after a stall and for a removed agent; answered after the run completes | The door's rules for `team sql`. After completion an agent may still need to cancel its remote jobs. |
| The flags and the output of the endpoint's own client, plus `--cwd` and `call` | An agent's habits with that client carry over. |
| No change to the sandbox, the monitor, the `remote` preset or `shell_net` | The relay adds a path and removes nothing. A task that needs a full remote shell can still use an unwalled run. |

## Settled while building

| Point | What the code does |
|---|---|
| A socket path starting with `~` | Expanded to the home directory before the path must be absolute (the design's sample used one). It must also fit a Unix socket (107 bytes) and lie outside the agents' workspaces, where an agent could put a link to another socket of this machine. |
| When the machine check runs | At launch (`launch.sh`), when the gateway starts, before each call while the endpoint is not served, and again when the socket's path names a new file (a restarted session). The boot id is compared too, which also catches a container on this machine's kernel. The gateway sends the check as `bash` whatever `ops` says: `ops` limits the agents, not the gateway. |
| What `setup.sh` refuses in `ops` | A name of the wrong shape (lower-case letters, digits, `_`), an empty list, a name given twice. Any well-shaped name is allowed, since `call` can send it; the design said "an unknown operation". |
| A write's answer | `Wrote <bytes> bytes to <path>` with the path the agent asked for and the bytes the gateway sent. The endpoint's own answer names an absolute path on the other machine (its account, its home) and counts characters, so it is neither shown nor logged. |
| Exit statuses | The remote status as it is; -1 (timed out there) is 124, and so is an endpoint that does not answer in time; 69 for an endpoint that is down, because 2 already means refused. |
| How the client knows how long to wait | `bin/team` does not read `config.json`; the harness puts the longest call any endpoint allows in each agent's environment (`TEAM_RELAY_MAX_S`), as it does for `team wait`. |
| An endpoint whose machine check gets no id | Not served, and checked again before each call. `launch.sh` calls it `not served`, `boss.sh relays` `unserved`, the gateway window `unchecked`. |

## Limits that stay

- The other machine has no walls. What an agent runs there runs as the account of the boss's
  session. The relay protects this machine and the team's rules, not the other side.
- A pause cannot stop a call already running. The endpoint has no cancel; the call ends, and the
  next one is refused.
- The machine check is best effort.
- The monitor does not judge remote commands: its rules drop quoted text that holds a space,
  so for `team relay hpc bash 'ssh otherhost tmux ls'` they see `team relay hpc bash ""`. The gateway log is the record. Like every record there, a relay
  call's record keeps the first 1,500 characters of what came back.
- Out of scope: messages over the size cap, binary files, streaming output, cancelling a call on
  a pause, per-endpoint agent lists, and `get`, `put` and the transfers they would bring.
