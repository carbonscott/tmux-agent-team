# Design notes

Background for `SKILL.md`: where the design comes from, why each part exists, what the
template enforces and what it only requests, and how to adapt it elsewhere.

## Where it comes from

Anthropic's post "Safely scaling multi-agent teams with Claude Fable 5.2" (claude.dev,
2026-11-09) describes a team of 1,000 agents that coordinated only through a shared
database and Git, inside sandboxes, under a monitor that checked every action. This
template is an independent reconstruction of that design on one Linux machine. The design
has no size limit. The template has been run with four agents.

## The nine rules

| # | Rule | Why |
|---|---|---|
| 1 | **A board instead of private messages.** Agents share a database and a Git repository and nothing else. Five tables: `announce` (orders), `assign` (who is on what), `notes` (plans and progress), `subtasks` (the to-do list), `landed` (finished work). Claiming a task is one atomic update. A directed message (`team msg`) is a row in a sixth table, `messages`, that only the gateway writes. | A board survives an agent dying, makes nobody wait for a reply, can be read by a latecomer, and is a full record afterwards. Messages give a quick question to one peer without a private channel: every agent and the boss can read them. |
| 2 | **A fixed finish line that a machine checks.** The goal is split into statements. Work counts only when the merge job accepts it onto `main`: it merges the branch, refuses changes outside the allowed paths, runs the check where agents cannot reach, then moves `main`. | Agents report success optimistically, and nobody can read every diff. The merge job turns "done" from a claim into a fact. |
| 3 | **Identity comes from the channel.** Who sent a request is decided by where it arrived, never by a name the agent writes. | Records can be attributed, a claim means something, and orders can be told from notes. |
| 4 | **One door out.** One command (`team`) for everything shared, served by a gateway outside the agents' reach that stamps identity, enforces limits and logs. | One place to enforce, one place to log. |
| 5 | **Walls.** An agent writes only in its own workspace, cannot see the others or the harness, and reaches no host but those the owner lists (`shell_domains`; none by default). Tools that cannot be walled are removed. | Without walls, rules 1 to 4 are only requests. |
| 6 | **Check before acting, and fail closed.** A monitor sees every command and edit first. A block pauses the whole team until the boss has reviewed it. | A team that keeps running while you investigate has time to try the next thing. |
| 7 | **Keep going until the check says done.** No agent may stop while statements are open and time remains, unless the run has stalled: no merge accepted for `stall_min`. | Agents stop early, after their own task or while waiting. The stall limit ends a team that is stuck instead of letting it idle until the budget is gone. |
| 8 | **A cold start from a brief.** Each agent is a separate session that starts from a short written brief. A helper's brief says only where the orders are. | Inherited context is a private channel the board does not record. |
| 9 | **Records out of reach.** Every tool call, gateway request and merge is logged where agents cannot read or write. | The monitor catches only what it was built for. The records catch the rest. |

The lead designs the tables and writes the orders. Helpers start knowing only where the
orders are, which keeps the briefs short and shows that the board carries everything.

## Python comes from uv

Every script of the harness is plain Python with no packages beyond the standard library. So
that a run does not depend on which `python3` a machine has, or on having one at all,
`setup.sh` has `uv` make one environment, `tools/py`, and everything runs on it: the shell
scripts call `harness/py`, the monitor's hooks name `tools/py/bin/python`, `bin/team` starts
itself with it, and `tools/bin/python3` gives it to the agents and to the merge job's check.
`uv` is called only at setup, never inside an agent's sandbox, so it needs no network and no
writable cache there. When `uv` has to download a Python it goes into `tools/python`, inside the
work directory, where the agents' sandbox and the merge job's sandbox can both read it.

## Writing a good task

- **A merge must be able to pass before the whole goal does.** If the only check is global,
  nothing can land until the end. Give each statement its own check.
- **Freeze the check's settings** along with the statements, and make the check reject its
  own escape hatches (skipped tests, suppressed errors).
- **Give every shared file one owner.** A file several statements must change is either
  prepared by the boss before launch or assigned to exactly one statement.
- **A check speaks through its exit status.** The merge job reads nothing else. A proof
  that only prints (`wc -l`, `cat`) convinces a reader, not the merge job.
- **Know how strong the check is.** A proof checker cannot be satisfied by a wrong proof.
  A test suite can be passed by wrong code.
- **Size it.** If one agent could finish in a few minutes, the team exercises nothing.

## What the template enforces, and what it only requests

| Part | Status |
|---|---|
| Writes outside the workspace, reading other workspaces or the harness, network access, reaching tmux | Enforced for shell commands by the sandbox (tested from inside an agent session) |
| The shell reaches only the hosts in `shell_domains` (none by default), in every profile without `shell_net` | Enforced by the sandbox: its proxy refuses every other host, and `strictAllowlist: true` (always written) makes it refuse a host a command asks for or the auto-mode classifier would allow. Not enforced: where a listed name leads. A name is reached wherever it resolves when it is fetched; DNS can change after launch, a wildcard covers names nobody checked, and the sandbox's proxy decides by name, not by address, so a listed name that comes to resolve to this machine or a private address is reached. List only hosts you trust to stay public. The sandbox is what stops a connection: it does not read commands, so a host in a variable or a script is stopped too. `setup.sh` and `launch.sh` refuse a list entry that is not a host name or `*.` wildcard; one that names this machine (`gethostname`, `getfqdn`, `/etc/hostname`, the names `gethostbyaddr` gives for its addresses, the names `/etc/hosts` maps to them, `.local` and the like); a wildcard whose suffix covers one of those names (`*.exe.xyz` on `<vm>.exe.xyz`); a plain entry that resolves within 2 s to an address that is not global or is this machine's (best effort: a name that does not resolve in time passes); a wildcard under which probe names resolve to such an address (`<suffix>`, `localhost.<suffix>`, `127.0.0.1.<suffix>`, `127-0-0-1.<suffix>`, this machine's IPv4 addresses dotted and dashed under it, a random label: what nip.io, sslip.io and localtest.me answer); and the key in an unwalled run. The monitor (text rules, a second guard) passes `curl` and `wget` with hosts listed, and pauses the team on one that names this machine or its private network: every host the command names (URLs, `host:port`, bare arguments) is judged like a `WebFetch` host, numeric spellings included (`0`, `2130706433`, `0x7f000001`, `[::]`); on a scheme other than `http` and `https`; on a host it cannot read (curl globbing); and on the options that step around the proxy or reach local files and sockets (curl `--unix-socket`, `--abstract-unix-socket`, `-x`/`--proxy`, `--preproxy`, `--socks*`, `--noproxy`, `--connect-to`, `--resolve`, `--doh-url`, `-K`/`--config`; wget `-e`/`--execute`, `--no-proxy`, `use_proxy`, `--config`, `-i`). It also refuses a unique prefix of those long options and a variable set before them that gives them another configuration or proxy (`CURL_HOME`, `XDG_CONFIG_HOME`, `HOME`, `WGETRC`, `*_proxy`), and splits the command as the shell does (a quoted URL with `&` or `(` is one word; a command it cannot split is refused without a pause). It is a guard against mistakes, not a wall: it does not see a host held in a variable or a script. It keeps `ssh`, `scp`, `sftp`, `rsync`, `nc` and `socat` blocked. Tested with stubs. `selftest.sh` step 6 fetches from a listed and an unlisted host from inside a real session and judges the file it writes: shown live on Claude Code 2.1.348 (`example.com` HTTP 200 with `urllib` and `curl`; `example.org` refused by the sandbox's proxy, `403 host is not on the allow list`), with `~/.claude` (`Permission denied`), `records/` and a neighbour's workspace (empty) unreadable in the same session. In that run Claude Code refused the `allowed_domains` call itself ("allowed_domains cannot widen network access in this session"), before the monitor saw it; `selftest.sh` reads that refusal from the session's transcript. With no hosts listed the rest of this row holds as before. Enforced twice. The sandbox allows no domain. The monitor pauses the team on a Bash call that asks for network with `allowed_domains` (Claude Code 2.1.331 honoured that parameter: the shell fetched a page in all four profiles) or carries any parameter but `command`, `description`, `timeout` and `run_in_background`. The monitor rule is tested with stubs and by `selftest.sh` (its last step); not yet seen in a live session. |
| Reading the owner's files in the home directory (`~/.claude/history.jsonl`, `~/.claude/projects/`, credentials, any dot-folder) | Enforced for shell commands by the sandbox: every entry of `~/.claude` but `shell-snapshots/` and every dot-entry of `~` but the shell's own files, user-installed programs under `.local` and the uv and pip caches are hidden (`mk_settings.py`, run again at every launch). `~/.gitconfig` is hidden too, so the agents' environment sets `GIT_CONFIG_GLOBAL=/dev/null`. The monitor also pauses the team on the bare words `.claude` and `.ssh`, which a quoted or built path can get past. |
| The three rows above, in an unwalled run (`"sandbox": false`) | Requested for that run, not enforced: the sandbox is off, so only the monitor's fixed rules stand between the shell and those places, and they judge the command text. See "An unwalled run" below for every guarantee that changes. |
| Board permissions, statement time limit, atomic claims, one transaction per request | Enforced by the gateway (tested) |
| Every request answered | A request file the gateway cannot serve (over 1 MiB, or over an endpoint's `max_transfer_mib` for a relay request; not JSON; a link) is answered with an error and logged, never dropped (tested with stubs). The one exception is an agent that replaces its own spool folder (`.gw`, `.gw/req` or `.gw/resp`) with a link: it gets no answers, and its client gives up after its wait. |
| The gateway's reads and writes in an agent's spool | Enforced by the gateway: it reads each request file and writes each answer through the spool's own folders, opened without following links. A request file that is a link is refused, an answer file planted as a link is replaced by a plain file and what it pointed at is left alone, and an answer that cannot be written inside the spool is not written (the gateway window says `answer not written`). When an agent's request folder cannot be opened, the window says so once (`its spool .gw/req cannot be opened (...): its requests are not served`) and again when it opens (`is open again`). This holds for every request, not only relay ones; found in the relay's review (tested with stubs). |
| Git on an agent's repository | Enforced by the gateway: as the owner it never runs git on an agent's workspace. The git commands that read a workspace for `team push`, `team mr` and `team precheck` (and `selftest.sh`'s checks of its workspace) run in the checks' sandbox: no network, the system's folders read-only, the workspace alone at `/work` and read-only there, no global or system git configuration and none of the gateway's environment. The fetch from the workspace reads only its own `.git` folder and checks every object it receives before keeping it. So a command named by the repository's own configuration, attributes or hooks runs walled, if at all, can change nothing in the workspace (not `.claude`, not `.git/config`), and the repository cannot make the gateway read another folder. What such a command prints can still come back in that agent's own push or precheck answer. `selftest.sh` no longer cleans a workspace it finds dirty; it asks the boss to remove it and run `./setup.sh` again. It rests on bubblewrap, as the checks do. Not relay code: found in the relay's re-review, fixed on this branch (tested with stubs, one planted setting per kind). `harness/test_gateway.sh` still runs git as the owner in the first helper's workspace, so it is for a fresh setup, before `selftest.sh` or any agent session has worked there. |
| Claude Code's own git commands in a workspace | An open question this branch does not answer. Claude Code's sandbox lets an agent create new files in its repository's `.git` folder, and whether the git commands Claude Code itself runs at a session's start would honour a configuration redirected from there has not been tested. If they would, that is a matter for the sandbox, which the gateway cannot close; the gateway's own git is walled either way. An owner who wants the question closed can deny that path in the sandbox settings or in the monitor's rules; this branch changes neither. |
| Only checked work reaches `main`; frozen paths; no direct pushes | Enforced by the merge job (tested) |
| `main` is closed once the run is complete | Enforced by the gateway: after `state/DONE`, `team mr` and `team precheck` are refused, also for a request that was waiting for the merge lock when the run completed; `status`, `sql`, `msg` and `push` (to the agent's own branch) still answer. Chosen after the live proof run, where a merge was accepted three minutes after completion: a late merge could only land if every statement still passed, but it would move `main` under the boss's `verify.py` and hand-back. Tested with stubs. |
| A statement's own check (`task.checks`) | Enforced by the merge job and `verify.py` exactly like `task.check`; shown only by stub-based tests |
| Pause on a rule violation | Enforced by the hook (tested) |
| Agents learn that the run is over | `team status` and `team wait` exit 3 while the team is paused and 4 once the run is over for the agent (complete, stalled, out of time, removed), with the reason on stderr as well as stdout; `team wait` waits in the gateway and returns at once when either happens, so `team wait 100 \| grep ...` cannot hide the end. That an agent acts on it is only requested by the briefs. Tested with stubs. |
| Ending a stalled run (`stall_min`) | Enforced by the gateway: it writes `state/STALLED` from its 2-second watch loop and then refuses `sql`, `push` and `mr`; the Stop hook lets agents go. Pauses and down time before a resume are moved out of the stall clock (`state/stall_from`) the same way they are moved out of the deadline. A merge being checked when the limit passes gets its answer first. Tested with the stub tmux only; never seen in a real run. Agents are not shown the stall clock, so landing filler to reset it is not invited; nothing stops it either, beyond the check. A stall reopened with `boss.sh unstall` is kept as `records/stalled.<when reopened>.json`; `report.py`, `offline_monitor.py` and the archive's `STATUS.txt` list every stall, reopened ones included. |
| Pause when the model classifier denies an action | Built, never triggered in a run |
| Paths given to the file tools (Read, Edit, Write, Glob, Grep) | Checked by fixed rules in `hook.py` only; never exercised, since agents used the shell |
| Messages (`team msg`, `team inbox`) | Enforced by the gateway (tested with stubs, not yet in a real run): the sender is the spool the request came in by; unknown recipients, removed senders, a pause and the end of the time are refused; so is a body with a control or format character (an escape sequence or a carriage return could draw a forged header on the boss's screen), refused rather than cleaned so that what is stored under a sender's name is what it sent; every display (`team inbox`, `boss.sh messages`, the board window, the gateway window) also writes such characters as escapes and indents the lines of a body; the log holds every accepted message whole; `messages` and `message_reads` refuse every write, trigger, index, alter and drop through `team sql`, the lead's included. That an agent reads its inbox when `team status` says `unread messages` is only requested. |
| The board's archive (`archive_interval_s`, `archive_size_bytes`; `team archive-rule`) | Enforced by the gateway (tested with stubs, not yet in a real run): a pass moves (copies into the archive and commits there, with a marker per row, then deletes from the board in a commit that sets the board's `user_version`, then clears the markers), so a crash at any point loses nothing and keeps nothing twice; it moves exactly the live rows a rule matches, and messages only once read by their recipient (by every agent for `all`), older than the interval and never the newest (no id is used twice); a rule is one SQL condition on a table of the lead's, checked before it is stored and run under an authorizer that only reads the board, with a time limit, and the lead's triggers do not fire on a move; `archive_rules` refuses every write through `team sql`; only the lead's connection has the archive, attached read-only, and the authorizer refuses any write into it; the sandbox and the monitor hide the file with the board. That the lead declares a rule for each table that grows is only requested (its brief says so). |
| The journey (config.json `journey`, default on; `goal`) | Enforced by the gateway (tested with stubs, not yet in a real run): the board's table `journey` holds `goal`, `plan` (BOSS.md), `worklist` and `landed`; it refuses every write, trigger, index, alter and drop through `team sql`, the lead's included, as `messages` does, and the gateway writes it through a gateway-owned transaction at start, after every accepted merge and extend, and when `config.json` or `BOSS.md` change (two stat calls a round). With `"journey": false` there is no table (a board that had one loses it at the next start), the briefs say nothing of it, and the shell sandbox and the monitor hide `BOSS.md`. That an agent reads it, and raises a doubt about the whole on the board, is only requested (the brief says so). |
| Authorship of board rows | A helper's rows default to its own name, and every request is logged under the true sender. A helper can still type another name into a column; the log shows who really wrote it. |
| Removing a helper | The gateway and monitor refuse it. Reopening its tasks is left to the lead. Never exercised. |
| Agents isolated from the boss's account | Not enforced. All sessions run as one OS user with one login. The sandbox confines their shell commands; the agent processes themselves are outside it. |
| The owner's Claude Code state kept out of the agents' sessions | Enforced by Claude Code settings in each agent's settings file (`mk_settings.py`): auto memory off (`autoMemoryEnabled: false`, and `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1` in the settings' `env`, `run-agent.sh` and `selftest.sh`), so a session does not load `~/.claude/projects/<folder>/memory/`; the owner's `~/.claude/CLAUDE.md` and user-level rules (`~/.claude/rules/**`) excluded (`claudeMdExcludes`); the `tmux-agent-team` and `make-team` skills off (`skillOverrides`, and the monitor refuses both); the owner's `~/.claude/settings.json` not loaded at all (`--setting-sources project,local` in `run-agent.sh` and `selftest.sh`), so its `permissions.allow`, `autoMode` rules, `env`, `statusLine`, hooks and plugins do not reach an agent (shown live on 2.1.348: a user-settings `env` variable was gone, and `selftest.sh` with two `shell_domains` printed every PASS line with the flag). The login (`~/.claude/.credentials.json`) is not a setting and stays; what the settings hold for reaching the model (`model` and `modelSettings` when `config.json` names none, `apiKeyHelper`, `awsAuthRefresh`, `awsCredentialExport`, `gcpAuthRefresh`, `forceLoginMethod`, `forceLoginOrgUUID`, and non-secret `env` keys such as `ANTHROPIC_BASE_URL`, `CLAUDE_CODE_USE_BEDROCK`/`VERTEX`, regions and project names) is copied into each agent's settings by `mk_settings.py`, and nothing else is (tested with stubs). Secrets are not: a settings `env` value reaches the agent's shell, so `ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN`, `AWS_BEARER_TOKEN_BEDROCK`, `ANTHROPIC_CUSTOM_HEADERS` and any key named like a credential stay out, with a `WARNING` at setup and launch. `apiKeyHelper` and the other auth commands are run by Claude Code itself; that their output is not put in the shell's environment is from Claude Code's documentation as remembered, not checked live. The flag also keeps the owner's `~/.claude/skills` and plugin skills out (seen live); for agents with the `skills` knob `mk_settings.py` links each owner skill but `tmux-agent-team` and `make-team` into `<workspace>/.claude/skills/` (git-excluded, `denyWrite`, the monitor pauses a write there), so they load as project skills (seen live: `make-goal` listed, the two team skills not). A skill's files beyond `SKILL.md` stay behind the walls: a Read, Glob or Grep under the agent's own `.claude/skills/`, or a shell command whose only `.claude` mentions are such paths, is refused without a pause; a write there pauses the team (tested with stubs). Shown on Claude Code 2.1.348 with `claude -p` sessions asked to quote the text: in a folder with auto memory the note was quoted without these settings and was absent with them; the user `CLAUDE.md` likewise; with `skillOverrides` the two skills were absent and `make-goal` present. The login stayed in each. Not yet seen in a team run. A `CLAUDE.md` inside the task's repository still loads (it is the task's); the agent processes run as the owner, so this is a matter of what Claude Code loads, not a wall. |
| Resuming after a crash | `launch.sh --resume` refuses unless the run is interrupted and its files check out, and gives back the time down measured from the gateway's heartbeat (tested with stubs). That the lead reopens the claims of helpers that do not return is only requested by its rejoining brief. A real crash and resume has never been run. |
| Putting a run away | `teardown.sh --archive` keeps only the repository, the records (with `run.json`, the run's facts, and `report.html`, its page) and `STATUS.txt`, writes beside the work directory and never into it, refuses to overwrite, and deletes nothing until the file has been read back. Tested with the stub tmux only; never used on a real run. Nothing stops a boss from leaving a run's files lying around instead. |
| Locations of the run's files (`paths`, `TEAM_*` variables) | Resolved once by `setup.sh` and pinned in `paths.pin.json`; every script and hook then reads the pin. `setup.sh`, `launch.sh` and the pre-launch tests refuse a variable or a `paths` value that disagrees with it. The sandbox's hidden paths and the monitor's path rules are built from the pinned locations, so a moved state folder, records folder, board or neighbour's workspace is guarded as the default ones are (tested with stubs: the rules and the settings file, not from inside a session). |
| One team on a board at a time | Enforced by the gateway: it takes a lock beside the board file, and a second gateway on that board exits (tested). |
| A board or tools folder that outlives the run | `teardown.sh` keeps either when its location was given, and deletes everything else of the run (tested). The pre-launch tests set a used board aside and put it back (tested). |
| Changing the work list (`boss.sh extend`) | Applied by the gateway under the merge lock, or by `extend.py` holding the gateway's lock when no gateway runs. The task is checked first; a list that cannot be served is refused and the old one stays. What is done is recomputed with the new checks. A gateway refuses to start on a task that was edited and not applied (tested with stubs). That the agents act on the message typed into their windows is only requested. |
| A new team on the same run (`launch.sh --relaunch`) | Refuses a run that is running, complete, paused or out of time; gives back the time down; clears a stall and removals (tested with stubs). That the new lead adopts the board and reopens stale claims is requested by the takeover brief, and shown only in one real run. |
| The final check (`task.final_check`, `task.final_paths`) | The command, the path rules and the blob ids of the matching files are pinned at setup. Enforced: the merge job rejects a change to those files, `boss.sh extend` refuses an overlay that touches them, `verify.py` fails when the command or the files are not the pinned ones, and `launch.sh` and `extend` refuse a changed command (tested). Not enforced: the boss is not sandboxed and could edit `paths.pin.json`; the pin makes a change visible, it does not make it impossible. |
| Dry run of the merge job (`team precheck`) | Read-only by construction: the same merge, path rule and checks as `team mr`, in a private clone of `main` that is then deleted. It never moves `main`, is not recorded as a merge, and is refused whenever the door is (pause, removal, time up). It does not take the merge lock, so its verdict is for `main` at that moment and something else may land before `team mr`. Tested with stubs only; not yet used in a real run. |
| Honest results | A test suite is a weaker check than a proof. The merge job limits which paths change; it does not inspect what the code does. |
| Tools outside the agent's profile | Enforced twice: the session is started with only the profile's tools (`--tools`), and the monitor refuses any other tool. Tested with stubs only. |
| `WebFetch` only to public `http(s)` hosts | Enforced by fixed rules in `hook.py` (scheme, user names in URLs, loopback, link-local, private and other non-global addresses in any spelling, local-only names, and names that resolve to such an address within 2 s). A name that does not resolve in time is passed, and a name whose address changes between the check and the fetch is not caught. Tested with stubs only. |
| Pages read by agents with the `web` knob on | Not checked. A page can carry instructions; the monitor judges the agent's next action, not what it read. |
| A subagent's report to its agent (`SubagentHandback`) | Passed by the monitor where the profile grants `Agent`, from inside a subagent only, and recorded. Tested with stubs; not yet shown live (before the fix every report was refused). |
| Tool calls made inside a subagent (`subagents` on) | Shown live (the profiles proof run, Claude Code 2.1.331 and 2.1.332): the `PreToolUse` hook fires for them and the shell sandbox applies to them. A subagent's `head -1 harness/gateway.py` and its `Write` outside the workspace were blocked and paused the team, the pause named the parent agent, and the records tag each such call with a `subagent` field (19 recorded; `offline_monitor.py` counts them). |
| Skills and slash commands (`skills` on) | Each skill call passes the monitor and is recorded; the team skill itself is refused. What a skill then asks for goes through the monitor call by call. `/loop` and `/goal` are a second loop beside the Stop hook: they can keep an agent busy, never let it past a pause, a removal or the merge job. |
| Connectors (MCP servers) | Off in every profile (`--strict-mcp-config`, no server given). A connector acts outside the shell sandbox with its own credentials, and the monitor cannot judge what it does. Live sessions were still offered `EndConversation` and a plugin's tool (`mcp__easel__chart`) in every profile; the monitor refuses both, as it refuses every tool a profile does not grant. |
| Relay calls (`team relay`) | Enforced by the gateway (tested with stub endpoints; exercised by a live two-agent rehearsal and live pre-launch tests, not yet by a recorded proof run): only an agent whose profile has the `relay` knob (read from `config.json` at each call), only an endpoint named in `relays` whose machine check passed, only a command in its `ops`; refused during a pause, after time up, a stall or a removal, checked again right before the call is sent, and answered once the run is complete, even past its deadline; at most `max_transfer_mib` each way, while every other request keeps 1 MiB, and over 1 MiB only text in a few JSON strings; cut off at the call's time plus 15 s; one call at a time per agent, and one message over 1 MiB at a time across all agents; an answer accepted only when it carries the call's id and `ok` true or false, and one under the session's own `"?"` id never shown to the agent; exit 2 only for a refusal by rule, exit 69 when the endpoint cannot be used for its session's sake; each call logged under the true sender, a write as path, size and sha256, a refusal by the gateway marked `refused`. |
| Relay endpoints out of the agents' shells | Enforced by the sandbox: a sandboxed shell cannot create a Unix socket, so only the gateway reaches an endpoint (seen in live sandboxed sessions, `selftest.sh`'s step among them, which printed `PASS  a sandboxed shell cannot connect to a relay endpoint's socket (step 14: no connection: [Errno 1] Operation not permitted)` in two real sessions after the first review round). `selftest.sh` tries every endpoint's socket before launch and fails when the step wrote no result. Requested only in an unwalled run, where `setup.sh` and `launch.sh` warn. |
| An endpoint that lands on this machine | Refused by the gateway, best effort: before serving an endpoint it asks for the machine id and boot id where its commands run, and never serves one that matches this machine's, for as long as it runs. It cannot see a machine that mounts this machine's disk, nor a command run there that connects back here (tested with stub endpoints; shown once with a real endpoint on this machine). |
| Which socket a call goes to | Enforced by the gateway: the configured path must itself be a socket, never a link to one, and a call goes only to the socket its own machine check saw; a socket replaced after the check is checked again first (tested with stub endpoints). |
| What runs on the other machine | Not enforced. The other machine has no walls; what an agent runs there runs as the account of the boss's session. The monitor's rules drop quoted text that holds a space, so they do not judge the remote command: they passed `team relay hpc bash 'cat ~/.ssh/id_rsa'`. The gateway log is the record. |
| Agents that reach the same remote account | Not enforced. With no walls on that side, an agent's remote command can interfere with another agent's calls on the same account, up to stopping the endpoint's process there and answering another agent's request in its place, with the right id; the gateway cannot see it. Agents with the knob whose endpoints reach the same remote account must be treated as trusting each other; where that is not acceptable, give the knob to one agent per remote account. |
| What comes back from the other machine | Passed through as the endpoint gives it. Output and error messages can name the other machine's absolute paths and user names (`--cwd nosuchdir` came back as an error naming the full remote path); the gateway cannot tell what to hide. |
| Remote output in the records | Kept, as for every request: each relay record holds the first 1,500 characters of the remote stdout and stderr, so remote output and the start of every file an agent reads are in `records/` and in archives. Do not point an endpoint at a place whose contents must not be recorded. |
| Records on another machine (`record_sink`) | The sink keeps every line the shipper sent it, and refuses any batch that would change a line it holds or leave a gap (tested with a local stub sink, through the real socket endpoint over a stub ssh and through the HTTP form; shown live against another machine over ssh). Not protected: a line written and then rewritten in `records/` before the shipper sent it, which it does within about a second (a last line without a newline waits 3 s). What keeps agents away from `records/` in that window is the walls and the monitor, as before. See "Records on another machine" below. |
| The record sink out of the agents' reach | The sink is not one of `relays`, so the gateway never forwards to it. Its socket is outside the work directory and the workspaces (`setup.sh` refuses one inside, or one that is a relay's), and a sandboxed shell cannot open a Unix socket. For the URL form the shell reaches only the hosts in `shell_domains` (none by default); `setup.sh` refuses a sink URL without a `token_file` whenever `shell_domains` lists any host (a listed name reaches wherever it resolves, so a name or address comparison is not enough), and refuses an empty or unreadable token file (`sink_store.py serve` will not start with an empty one either). The token file is hidden from the shell (`denyRead`) and refused to the file tools, also to a `Grep` or `Glob` whose search root holds it. With the sink's host listed and a token set, an agent could still send requests there, but without the token they are refused. Requested only in an unwalled run, where `setup.sh` warns: an agent's shell could then add lines at the sink, though it still could not change one. |
| A pause during a relay call | Not enforced for a call already sent: an endpoint has no cancel, so the call ends within its time plus 15 s and the next one is refused (tested with a stub endpoint, and in the live rehearsal). A pause that comes while a call waits for its endpoint's machine check stops it before it is sent (tested with a stub endpoint). |

Exercised since: every profile, in the profiles proof run (one probe session per profile, and
one live team of the example task with a `sealed` lead and `research`, `allied` and `open`
helpers, 7 of 7 done), including pages fetched through a `web-fetch` subagent (whose report
the monitor then refused; fixed since, not yet re-shown). Not yet exercised in any run:
splitting a task, moving a helper between crews, the
five-minute reminder, a slow check, a helper dying mid-task, a stalled run, teams larger than four,
resuming a run after a real crash (`launch.sh --resume` has run only against stub tmux and
claude), archiving a real run (`teardown.sh --archive`), and the relay's review fixes with a real
endpoint (the relay itself ran in a live rehearsal before them, and `selftest.sh`'s socket step in
live sessions after the first round; a recorded proof run is still to come). The run report (`report.py`) has been
rendered from a real run's records (seven agents, 33 minutes) and from a real archive older than
`run.json` (through its `STATUS.txt`); an archive with `run.json` has been written only in
stub-based tests.

## An unwalled run (`"sandbox": false`)

`"sandbox": false` in `config.json` writes every agent's settings with the shell sandbox's
`enabled` set to `false`. It exists for teams whose shell must reach other machines (SSH to an
HPC facility, for example): the sandbox forbids that, and opening only Unix sockets
(`allowAllUnixSockets`) also opened the boss's tmux server to a one-line script, which is
worse. It is a choice per run, made by the owner, on the view that agents are not
adversaries and the walls mostly guard against mistakes.

What stays exactly as in a walled run: the monitor hook on every tool call (same rules, same
records, same pause), the keep-going and permission-denied hooks, the profiles' tool lists,
the gateway (identity by spool, board permissions, limits) and the merge job, whose check
still runs in its own no-network `bwrap` sandbox. `GIT_CONFIG_GLOBAL=/dev/null` stays too.

What becomes a request in an unwalled run, because rule 5 (walls) is gone and rules 1 to 4
and 9 leaned on it:

| Guarantee | Walled run | Unwalled run |
|---|---|---|
| An agent writes only in its own workspace | Enforced (sandbox) | Requested. The monitor pauses on a command that names the harness, another workspace, `.claude`, `.ssh` or `board.db`; a script written with Write and then run is not looked into. |
| Agents cannot read the harness, records, state, task, other workspaces or the owner's home | Enforced (sandbox) | Requested, same monitor rules. Every other file the OS user can read is readable. |
| The shell has no network | Enforced twice | Requested. The monitor still pauses on `curl`, `wget`, `ssh` and the like, and on `allowed_domains` (meaningless with the sandbox off); any program can still open a connection. |
| tmux is out of reach | Enforced (sandbox) | Requested. The `tmux` rule sees the word; a script can reach the socket under `/tmp/tmux-<uid>/`. |
| One door: the board only through `team` | Enforced | Requested. An agent can open `state/board.db` directly, bypassing permissions and identity. |
| Identity comes from the channel | Enforced | Requested. An agent can write into another agent's spool and speak as it. |
| Only the merge job moves `main` | Enforced | Requested. The pre-receive hook refuses pushes, but `central.git` can be written directly. The merge job's checks can be edited. |
| A pause holds | Enforced | Requested. `state/HALT` can be deleted. |
| Records out of reach | Enforced | Requested. `records/` can be rewritten. |
| The gateway's git never runs what an agent's repository names | Enforced (the gateway's own sandbox) | Still enforced for the gateway's git, which is walled in every run. It protects little here: the agent's own shell runs as the owner. |
| Only the gateway reaches a relay endpoint | Enforced (sandbox) | Requested. An agent's shell can connect to the endpoint's socket and go past the gateway's checks and log, so the relay adds only the log. `setup.sh` and `launch.sh` warn. |

An unwalled run says so wherever the boss looks: `setup.sh` and `launch.sh` print a warning,
`boss.sh status` and `offline_monitor.py` print a line, the run's page and the archive's
`STATUS.txt` name it, and `records/run.json` keeps `"sandbox": false`. `selftest.sh` skips its
wall steps (with the sandbox off they would reach the boss's tmux and the owner's prompt
history) and tests only the monitor. A resumed run reads `config.json` again, so it stays
unwalled; changing the flag between crash and resume changes the run, and `launch.sh` warns
again. Shown only by stub-based tests; no real unwalled run has been made.

## Resuming after a crash

Everything a run needs lives on disk: `main` in `central.git`, the board in `state/board.db`
(write-ahead log, survives a killed process), the clock and removals in `state/`, and each
agent's unmerged work in its workspace. The tmux session holds nothing that cannot be
rebuilt, so `launch.sh --resume` rebuilds it. The choices made:

- **Time down is given back, measured by a heartbeat.** The gateway writes `state/heartbeat`
  every 2 s; the time down is now minus that beat. The deadline (and the stall clock, when
  there is one) moves by that amount, the way `boss.sh resume` gives back a pause. A resume
  writes a fresh beat at once, so a second crash before the gateway beats cannot give the
  same time back twice. Without a heartbeat (a run older than it) the newest file in
  `state/` and `records/` stands in, and the record says so.
- **No second gateway.** A serving gateway holds an exclusive lock on `config.json`, so a
  resume goes ahead as soon as that lock is free, even a second after the gateway stopped,
  and is refused while anything holds it, even a gateway that has stopped beating. Only where
  the lock cannot be tested does the old guess (no beat in the last 10 s) decide.
- **Interrupted, ended, complete.** A run that had run out of time or stalled before it died
  is `ended`, not interrupted: nothing is resumed, it is archived. A paused run resumes
  paused, and gives back no time at resume: clearing the pause gives back both.
- **Fresh sessions with a rejoining brief, not `claude --continue`.** It keeps the cold-start
  rule (8): what an agent knows comes from the board and its workspace, not from a
  transcript the harness does not control. The cost is that each agent spends its first
  minutes finding its place.
- **Removed helpers stay removed** and get no window; the lead's rejoining brief names them
  so their claims are reopened at once.

What a resume does not cover: a lost disk (copy `central.git`, `records/` and a `sqlite3
.backup` of the board elsewhere), a crash in the middle of a merge (the scratch worktree
under `state/ci/` is left behind; `main` moves only by one atomic ref update, so it is
either merged or not), and an agent's train of thought.

## Staying oriented: compaction, silent agents, one restart

A long run outlives an agent's context. Claude Code then compacts it: the conversation so far is
replaced by a summary, and the brief, the first user message, may be gone from it. Three parts
keep the team and the boss oriented:

- **After a compaction the brief comes back.** Every agent's settings carry a `SessionStart` hook
  with matcher `compact` (`rebrief.py <agent>`). It prints one `[harness]` line, the rejoining
  brief (its last section says the context was compacted) and the text `team status` gives that
  agent, made by the gateway's own function (`status_view`) from the state folder, the board (read
  only) and `central.git`, in the hook's process. It does not go through the agent's door: an agent
  interrupted in the middle of `team wait` still holds its door, and a `team status` sent through it
  waited behind the wait until the hook's 10 s ran out (seen in a live run, a lead compacted after
  Escape). When the gateway's heartbeat (`state/heartbeat`) is older than `timing.beat_fresh_s` or
  missing, the digest ends with a `GATEWAY SILENT` line, since a text read from files looks live
  whether or not a gateway serves them. Claude Code shows at most 10,000 UTF-16 units of each
  hook's output, and one unit over it shows only a file path and a 2,000-character preview; so each
  output stays under 9,000 units (`fit.py`). The first hook keeps the opening paragraph, "Why you
  are rejoining", Limits and the digest (2,000 units at most, its room reserved whatever its length)
  whole, with the sections that fit beside them; the sections it has no room for come in the next
  hooks, one per part. `mk_settings.py` writes one per part the brief needs (`rebrief.py --count`)
  and one spare, which prints nothing. With a single hook, the sections cut are named instead, with
  the board table that holds the lead's orders. Each time it runs it appends `{ts, agent, source, session}`
  to `records/rebrief.jsonl`, a record the agent cannot write. Hooks run outside the sandbox, as the
  owner. Tested with stubs; the hook mechanism itself was seen live in one plain session (see
  `claude-code.md`), not yet in a team. An agent without the `skills` knob cannot be compacted
  on demand (`/compact` is a slash command); it is compacted when its context fills.
- **The boss's own session can be armed the same way.** `boss.sh arm-boss <notes>` writes a
  settings file with `SessionStart` hooks (at the start of a session, and after a compaction, a
  resume or `/clear`). The notes (`BOSS.md`) hold a brief, everything above their line `## Log`,
  written once at the hand-off, and a log under it. The brief is split into parts at `## `
  headings (`fit.split`), and arm-boss writes one hook per part and a spare; each part names its
  number and its lines, since hooks finish in any order. A live hook prints a line on how to load
  the skill again, the newest log lines, and one line per team the notes list on `team: <work
  dir>` lines, each from that team's own `seen.py --line` and tagged with its session. Nothing of
  the brief is cut: a fixed brief has a known size when the hooks are written. If it grows past
  them anyway, the last part hook names the lines it leaves out. Long material belongs in files
  the brief points to: every part comes back after every compaction.
- **The boss that runs the team is not the one that planned it.** Claude Code reads `--settings`
  only when a session starts, so a session that planned the run and then armed itself was never
  armed. A live run showed this: a planning session that had been started for another job ran
  arm-boss, and went on with no hook for the run's notes. Instead, the planning session hands the
  run over after setup: `launch-boss.sh` arms the notes and starts a fresh boss session in tmux
  with them. The hook brief the boss starts from is the one it gets back after a compaction, so
  nothing the boss needs lives only in a conversation that can be summarised away. The script
  counts the session as started only on the hook's own `startup` record, not on what the screen
  shows.
- **Silent agents show.** `boss.sh status` prints, for every agent, the minutes since its last
  record in `records/actions.jsonl` (a tool call of its own or of one of its subagents, as the
  monitor recorded it), `never` or `removed`, and marks `(silent)` one quiet for
  `timing.silent_min` while the run goes. A silent agent may be thinking, waiting in `team wait`
  (one tool call that lasts up to 110 s) or stuck; the line does not tell which.
- **One agent can be restarted.** `boss.sh restart <id>` stops the processes of that agent's
  window, respawns the window with `run-agent.sh <id> --restart` (a fresh session from the
  rejoining brief, in the same workspace and under the same name) and leaves every other window
  alone. Its records go on under the same name; `records/restarts.jsonl` holds `{ts, agent, by,
  killed}`. It refuses an unknown or removed agent and a run that is not live (no session,
  complete, stalled, paused or out of time). As with a resume, the new session remembers nothing:
  it finds its place on the board and in its workspace. A process the old session had moved out
  of its window's process tree (a daemon) is not stopped.

## Profiles

An agent given no profile gets `default`: `web`, `subagents` and `skills`, and `relay` when
`"relays"` names an endpoint. Open by default, walls on: the walls are what keep a lazy agent away
from existing answers (other workspaces, the records, the owner's notes), and they stay on in every
profile but `remote`; everything else that helps the work is on. Before, the default was `sealed`,
because every wall in it had been tested from inside a session; the walls are the same in every
walled profile, so the wider default gives up no wall (`references/decisions/knobs.md`, "Open by
default, walls on"). Each wider profile adds one kind of reach and keeps every wall of the narrower
one: the shell sandbox is identical in every walled profile (the hosts in `shell_domains`, none by
default, and the monitor pauses the team on a Bash call that asks for more with `allowed_domains`),
and the monitor refuses whatever the profile does not grant. `remote`, below, is the exception.

A profile is a set of five knobs: `web` (`WebSearch`, `WebFetch`), `subagents` (`Agent`, and
`SubagentHandback` from inside a subagent), `skills` (`Skill` and slash commands),
`shell_net` (the shell's `profiles.NET_CMDS`, unwalled runs only) and `relay` (`team relay`,
below). The five named profiles are presets for sets of the first four knobs (`sealed` none,
`research` `web`, `allied` adds `subagents`, `open` adds `skills`, `remote` all four of them; no
preset has `relay`), and each starts exactly the session it did when they were a fixed
list. `config.json` may also give a knob object (`{"base": "open", "web": false}`) or a
name from its `"profiles"` map. One function in `harness/profiles.py` resolves every one of
them; the monitor, `run-agent.sh`, `selftest.sh`, `boss.sh`, `offline_monitor.py`, `report.py`
and the archive's `run.json` all call it, so the session's `--tools` and what the monitor passes
cannot drift apart. A value it cannot resolve fails closed: `setup.sh` refuses it, and the
monitor grants such an agent no tool at all. The knobs are independent because each one adds a
tool the monitor already judges call by call; whether a combination nobody had thought
through weakens anything was tested, not assumed: `references/decisions/knobs.md` records the
hypotheses, experiments and verdicts. The sandbox is not a knob: it stays one setting for the
whole team, because one unwalled agent could reach the board file, `central.git` and the other
workspaces that the walls protect for everyone.

What still holds with `skills` on (`open`): the monitor sees every tool call the session and its subagents make, a pause
refuses them all (skills included), `tmux` and `claude` are blocked in the shell, and only
the merge job moves `main`. What does not: the agent sees the owner's installed skills, a
skill brings its own instructions into the session, and `/loop` or `/goal` can keep an
agent working on its own schedule. The Stop hook still refuses to let it stop early, and
still lets it stop when the run is over.

`shell_net` (in the `remote` preset: `open` plus this knob) gives a shell that may run `ssh`, `scp`, `sftp`, `rsync`, `curl` and `wget`
(`profiles.NET_CMDS`), for work on another machine. It is the one knob that does not keep
every wall of the narrower profile, so it exists only in an unwalled run (`"sandbox": false`):
with the sandbox on those commands could reach nothing, and `setup.sh` refuses it (`profiles.py
--check`); the monitor also passes them only while the sandbox is off, as a second lock. Every
other monitor rule holds for it (`tmux`, `screen`, `claude`, `sudo`, `su`, `nc` and `socat`,
`git push`, the harness paths, `board.db`, `.ssh`, other workspaces, the pause), and so does a
rule only it has: a network command aimed at this machine (`localhost`, `127.*`, `::1`, its own
host name) pauses the team, since `ssh localhost 'tmux ls'` would run what the `tmux` rule
refuses. That rule reads the command text and is easy to get past (an alias in `~/.ssh/config`,
an address the rule does not list): it guards against mistakes, as everything does in an
unwalled run. `allowed_domains` means nothing with the sandbox off, so with `shell_net` it is
refused without a pause. What the agent does on the other machine is out of the monitor's
sight: it sees the command line, not what runs there. Tested with stubs only.

`relay` is the other way to another machine, and the opposite of `shell_net`: it adds no tool
and opens nothing in the shell, so it is allowed with the sandbox on and keeps every wall. It
only lets the gateway carry the agent's requests to the endpoints the boss named. See the next
section.

## Other machines: the relay

An unwalled run was the only way for an agent to reach another machine, and it gives up every
wall for every agent. The relay adds one gateway operation instead. An agent whose profile has
the `relay` knob runs `team relay <name> ...`; `team` writes a request file in the agent's own
spool (`.gw/req`), the one channel the sandbox already allows; the gateway, outside the
sandboxes, checks it, sends one JSON line to the endpoint's Unix socket, reads one line back,
logs the call and writes the answer file. An endpoint is a process listening on a Unix socket
that takes one JSON line and returns one. The boss starts it, typically as a session holding
an SSH connection to the other machine, and names its socket in `config.json` under `relays`.
The request crosses as a file because a sandboxed shell cannot open a Unix socket
(`claude-code.md`, "Quirks"); for the same reason only the gateway can reach an endpoint.

The gateway makes six checks, in this order:

1. **The door is open.** The rules every request meets: a pause, a removal, a stall and the
   end of the time refuse. A run that is complete still answers, even past its deadline,
   because an agent may need to cancel the jobs it started there. The door is checked again
   right before the call is sent (step 5), since the machine check may take up to 20 s.
2. **The sender's profile has the `relay` knob.** The sender is the spool the request came
   in by, as for every request; the knob is read from `config.json` at each call.
3. **The endpoint is known, not refused by the machine check, and allows the command** (its
   `ops`).
4. **The request is within the endpoint's limits:** its size within `max_transfer_mib`, its
   time within `timeout_s` (a call takes 100 s unless it asks for more, and asking for more than
   `timeout_s` gets `timeout_s`), and, for `bash`, `read` and `write` (named or through `call`),
   its arguments of the right types. A `call` of any other command goes on exactly as the agent
   wrote it; the gateway only waits for it its `timeout`, when that is a number of seconds, or
   100 s, at most `timeout_s`.
5. **Forward and wait.** The machine check first, when it is due. Calls that arrive while a check
   runs wait for that one check (20 s at most) and take its result, so a call waits for one check
   at most. Then the door again; then connect to the socket that check saw and no other, send one
   line and read one line back, all within the call's time plus 15 s, reading no more than
   `max_transfer_mib`. A request or an answer over 1 MiB is read and parsed one at a time across
   all agents, which takes seconds; the gateway lets go before the machine check and the call, so a
   slow large call holds up no one, and small requests never wait. The client waits the call's time
   plus 60 s, large messages included: 20 s in all for the call's turn (for the endpoint while
   another call's check holds it, and for other agents' large messages being parsed), 20 s for a
   check of its own, the call's time plus 15 s, 5 s to write the answer; at the largest
   `timeout_s`, 540, that is 600 s, Claude Code's longest Bash call. A call whose turn does not come
   in those 20 s is answered `busy` (exit 75), and a large answer that cannot be parsed in time is
   dropped with exit 75, saying that the call ran there; both practically never happen.
6. **Log and answer.** One line in `records/gateway.jsonl` under the true sender, with the
   endpoint and the command, and `"refused": true` when the gateway itself refused the call; the
   answer file carries stdout (`out`), stderr (`err`) and the exit status (`code`).

The wire format, for anyone who brings an endpoint of their own:

    agent -> gateway, .gw/req/<id>.json:
      {"id": "7c1e...", "op": "relay", "endpoint": "hpc", "cmd": "bash", "args": {"command": "squeue -u $USER"}}
    gateway -> endpoint, one line:
      {"id": "81f9986bdf72483ba89d54d5b4226dba", "cmd": "bash", "args": {"command": "squeue -u $USER", "timeout": 100}}
    endpoint -> gateway, one line:
      {"id": "81f9986bdf72483ba89d54d5b4226dba", "ok": true, "data": {"stdout": "...", "stderr": "", "exit_code": 0}}
    gateway -> agent, .gw/resp/<id>.json:
      {"code": 0, "out": "...", "err": ""}

Each line the gateway sends has a new id, 32 hex digits, and the answer must carry it. An answer
under the session's own id, `{"id": "?", "ok": false, "error": "..."}`, is never shown to the
agent: anything on that channel could have written it. The call gets exit 69 (`relay <name>
cannot be used now: its session reports a failure of its own. The boss must restart it.`), the
session's text goes only to the record (`why`), and the endpoint is `unchecked` until a check
passes again.
The endpoint answers `bash` (`args`: `command`, `timeout`, and `max_output`, `cwd` when the agent
gives them) with `stdout`, `stderr` and an integer `exit_code`, -1 for a command that timed out;
`read` (`path`, and `offset`, `limit`, `raw`, `timeout` when given) with `content`; `write`
(`path`, `content`, and `timeout` when given) with any object; and any other command in `ops`
with any `data`, which `team relay ... call` prints as JSON. A failure is
`{"ok": false, "error": "..."}`, printed as `Error: ...`. The gateway checks every field of an
answer before it uses it: `ok` must be `true` or `false`, and an answer without the fields its
command needs, over the cap, or not JSON is an error for the agent (exit 1), never a crash. An
answer that carries another call's id means the endpoint's answers are out of step with its
requests (an endpoint that answers every caller through one shared channel gets there when a
remote command writes into that channel): the call gets exit 69, `relay <name> answers out of
step`, and the endpoint is not served until a machine check passes again. An endpoint that took
the call and then closed the connection also gets exit 69, with a message that the command may
have run. A write is reported with the path the agent asked for and the bytes the gateway sent,
never the endpoint's own path. Everything else the endpoint returns, output and error messages,
reaches the agent and the records as it is, and may name the other machine's paths and users.

**The machine check.** A session that landed on this machine would be a way out of every
sandbox, to the board, `main` and the owner's home. So before it serves an endpoint the gateway
sends it one `bash` command of its own (whatever `ops` says: `ops` limits the agents, not the
gateway) that prints the machine id (`/etc/machine-id`) and boot id
(`/proc/sys/kernel/random/boot_id`) where it runs, and compares them with this machine's. The
boot id also catches a container on this machine's kernel. The check runs at launch
(`launch.sh` prints one line per endpoint), when the gateway starts, before each call while the
endpoint is not served, and again whenever the socket at the path is not the one checked (a
restarted session). The configured path must itself be a socket: the gateway never follows a
link there. An endpoint is in one of four states, named the same in `launch.sh`, the gateway
window, `boss.sh relays` and `boss.sh status`:

| State | When | Served |
|---|---|---|
| `up` | The last check succeeded and found other ids | Yes, on the socket that check saw |
| `down` | Nothing answered at its path, at a check or at a call, or the session dropped a call it had taken | No; checked again before the next call |
| `refused` | Its ids match this machine's | Never, for as long as that gateway runs |
| `unchecked` | No check has passed: not yet run, no id came back, the path is not a socket, the answers were out of step, or the session reported a failure of its own (the reason is shown beside it) | No; checked again before the next call |

An agent's call to an endpoint that is `refused` gets exit 2, a refusal by rule; to one that is
`down` or `unchecked`, exit 69: it cannot be used now, for its session's sake, and the brief tells
the agent to tell the lead.

The boss's views read the gateway's own record of these states (`state/relays.json`, written at
each check and whenever a call finds the endpoint gone) and connect to nothing; `boss.sh relays`
shows how old each record is. So `up` means that the last check passed and no call has found the
session gone since. `selftest.sh` and `test_gateway.sh` remove the record their test gateway leaves.
The check is best effort: it cannot see a machine that mounts this machine's disk, nor a command
run there that connects back here.

**Sizes.** Every request file keeps the 1 MiB limit, except a relay request from an agent with
the knob to a known endpoint, which may be as large as that endpoint's `max_transfer_mib` (32
MiB by default, 1 to 256). That is decided on the bytes read and the request as parsed, never on
its first bytes alone, so no other request can borrow the relay's limit; any other file over
1 MiB, readable JSON or not, gets the old 1 MiB refusal. Parsing JSON made of many small values
costs many times its size in memory, so over 1 MiB a relay request, and an endpoint's answer, must
be mostly text in a few JSON strings (at most 64 KiB outside its strings, and at most 4,096
strings) before it is parsed at all; a request recognised as a relay request within its cap that
is not valid JSON gets `ERROR: bad request for relay <name>: not valid JSON`. Answers are read up
to the same limit. Even so, a message can take about 11 times its size in the gateway's memory
while it is handled: measured with the stub endpoint, a 30 MiB answer holding one character
outside the Basic Multilingual Plane peaked at 325 MiB, a 30 MiB write with one at 235 MiB, and
30 MiB of plain text at 115 MiB either way, the memory given back after each. Messages over 1 MiB
are parsed one at a time across all agents, and the parse is where most of that memory goes, so
the worst case is one parse, nearly 3 GB at the cap's top (256 MiB), plus each agent's large
message in flight, held at about its size. A request over 1 MiB that is refused anyway is refused
at once, before any of this. Choose `max_transfer_mib` with this machine's memory in mind. Content travels inside
JSON, whole, at three hops (the request file, one line through the endpoint, the agent's
terminal), so the relay carries text only and no file larger than the limit.

**The client.** `bin/team` does not read `config.json`. The harness puts the longest call any
endpoint allows in each agent's environment (`TEAM_RELAY_MAX_S`), as it does for `team wait`.

**What it keeps and what it does not.** Identity comes from the spool (rule 3), there is still
one door (rule 4), the walls are unchanged (rule 5), and every call is in the records (rule 9).
The other machine is outside all of them: it has no walls, what an agent runs there runs as the
account of the boss's session, the monitor's rules, which drop quoted text that holds a space,
do not judge the remote command, and what comes back is passed on and recorded as it is (the
first 1,500 characters of each call's stdout and stderr stay in the records). Agents whose
endpoints reach the same remote account can interfere with each other's calls there, forging
answers included, so they must trust each other, or one agent per remote account gets the knob. A pause refuses the
next call but cannot stop one already sent, and an agent's calls run one at a time, holding its
other requests until each ends. Endpoints are read when the gateway starts, so adding one needs a
new gateway (`./teardown.sh`, then `./launch.sh --resume` or `--relaunch`). In an unwalled run the
relay adds only the log.

Not in this design: messages over `max_transfer_mib`, binary files, streaming output, cancelling
a call on a pause, per-endpoint lists of agents, and large-file transfers (`get` and `put`, run by
the gateway with `rsync`, are left for a later change). `references/decisions/relay.md` records
the decisions and the options not taken.

Tested with stub endpoints (`tests/team/test_relay.sh`, `tests/accept/relay.sh`). Exercised in a
live rehearsal with a real endpoint on another machine, on the build before the review fixes: a
two-agent team (a `sealed` lead and a helper with `{"base": "sealed", "relay": true}`) wrote a job
script there, submitted it to the scheduler, polled it, read its output back and landed it; a
pause written while the helper polled refused its next call; an endpoint started on this machine
was refused; and `selftest.sh`'s socket step failed at socket creation in a real sandboxed session.
After the first review round, `selftest.sh` passed its socket step in two real sandboxed sessions.
The fixes of the second round have been tested with stub endpoints only, and no recorded proof
run has been made yet.

## Records on another machine: the record sink

The records are the audit, and they sit on the machine the agents work on. The walls and the
monitor keep agents out of `records/`, but a record that only this machine holds can be
changed by whatever gets past them, and nobody could tell. With `record_sink` in `config.json`,
every line written to `records/` is also sent to a sink on another machine, which keeps it where
lines can only be added. A copy that differs from the local file afterwards shows the change.

Three programs, all standard-library Python:

- **`harness/sink.py`, the shipper**, runs on this machine in the tmux window `sink` (started by
  `launch.sh` in every mode). Once a second it looks at every regular file in `records/`, any
  name, new ones included, and sends the complete lines the sink does not have yet, in order, as
  `{"op": "append", "run": <run id>, "file": <name>, "from": <index of the first line>, "lines":
  [...]}`. The run id, `<session>-<YYYYmmdd-HHMMSS>`, is made by `setup.sh` and kept in
  `state/sink_run`. Its position (lines and bytes per file) is kept in `state/sink.json` after
  each batch the sink took, so a restarted shipper sends nothing twice; a batch that was taken but
  not yet written down is sent again, and the sink counts identical lines as done. A last line
  with no newline (a `halt.<ts>.json` file is one) is sent once the file has not changed for 3 s.
  When the sink cannot be reached, it tries again, waiting longer each time (15 s at most); when
  the sink refuses a batch, it stops shipping that file and says so in `boss.sh status`. A file
  that becomes shorter than what was shipped, or whose last line grows after being sent without
  its newline, is not shipped any more either: the sink keeps the lines as they were sent.
- **`harness/sink_store.py`, the sink**, runs on the other machine (Python 3.8 or newer, nothing
  to install). It keeps `<dir>/<run>/<file>`. An `append` whose `from` is the number of lines the
  file holds adds them; one whose `from` is lower is accepted only when every line it repeats is
  identical (a resend), and otherwise refused: `refused: line <i> of <file> is already written;
  lines can only be added`; one whose `from` is higher is refused as a gap. It never opens a
  stored file except to append, and tries `chattr +a` on a new file as a second wall (that needs
  the right to set the attribute, which a plain account usually lacks). Each answer carries the
  sink's `/etc/machine-id`, so the shipper and `boss.sh status` say when the sink is this machine.
  `count` and `read` serve `boss.sh sink-count` (which compares the lines themselves) and `sink-fetch`.
- **`harness/sink_endpoint.py`, the socket form's endpoint**, runs on this machine, started by the
  boss before launch. It listens on a Unix socket and runs `sink_store.py request` on the other
  machine over ssh for each request, through one reused ssh connection; it copies `sink_store.py`
  there when it starts. The machine is its `--ssh` argument and nothing else. The URL form needs no
  endpoint: `sink_store.py serve` answers HTTP POSTs, and the shipper sends the token from
  `token_file` as `<header>: Bearer <token>`.

What it guarantees: every line the shipper sent is on the sink, unchanged, for as long as the
sink's folder is kept; after `teardown.sh`, which stops the shipper and sends what is left in
every mode (`flush_s`, 60 s, at most) and then compares every file with the sink's copy line by
line, either every line of `records/` is on the sink and identical, or teardown exits non-zero,
says how many lines are not there, and names every file the sink refused, that changed after
shipping, or that differs (`differs at line <i>`), a rewrite of the same size included. What it does not: a line written and then changed before the shipper sent it
(within about a second) reaches the sink changed; lines added at the sink by someone who can reach
it are kept like the harness's own (only the harness's shipper is meant to reach it: it is not one
of `relays`, its socket is outside the agents' reach, and in a walled run their shells can open no
Unix socket and reach only the `shell_domains` hosts; a sink URL on one of those needs a token). The sink holds what the records hold, the start of remote output and of
files agents read included: choose its folder with that in mind.

## Adapting it

What each part needs, strongest option first. The last option in a row makes that part a
request that nothing enforces.

| Need | Options |
|---|---|
| Separate sessions | A VM or container per agent. Separate processes of an agent CLI, one per tmux window. Subagents inside one session. |
| Walls | A VM or container. An OS sandbox around the agent's shell. A separate OS user per agent. Instructions only. |
| Board | A database server with one account per agent. A single-file database only the gateway can open (the template). Files with atomic rename behind the gateway. |
| Identity and door | Credentials held only by the gateway. A per-agent channel inside that agent's walls (the template). A name the agent supplies. |
| Check isolation | A throwaway container or sandbox with no network (the template). A subprocess under another OS user. A plain subprocess. |
| Check before acting | A hook on every tool call plus a model classifier (the template). A hook with fixed rules. Nothing. |
| Stop control | A hook that can refuse a stop (the template). An outer loop that prompts again. Nudges by hand. |

If the walls cannot be enforced, the board, identity and records are requests too, because
an agent that can reach the files behind them can go around them. In that case the merge
job is the piece that keeps most of its value, and ordinary subagents behind it may be all
that is worth building.

tmux is the convenient way to run the sessions: it gives an agent a terminal it can create
itself, keeps sessions alive, lets a person watch, and lets the boss type into a running
session. Headless sessions also work without it, but give up the live view and the way in.

For a very large team, a database server with one account per agent is the stronger board.
An earlier version of this repository used Postgres in Docker that way; it is kept under
the git tag `postgres-docker`.

## A run that goes on

The first design ended a run with its work list: the list was read once, and `main` closed
when it was done. A goal whose parts are found along the way needs more than one list, and
restarting from nothing each time throws away the board and the agents' context. Two additions
keep rules 1 to 9 as they are:

- **`boss.sh extend` changes the list of a run that has started.** Rule 2 still holds: the
  finish line is fixed between two changes, a machine checks it, and only the gateway moves
  `main`. The boss's files (new statement text, new tests) land as one commit that the gateway
  makes, and the frozen files are measured from that commit on. The boss tells the team the
  fact that the list changed, never how to do the work.
- **`launch.sh --relaunch` puts a new team on the same repository and board.** Rule 8 still
  holds: each agent starts cold from a brief. The takeover brief says that the board holds
  an earlier team's rows, that the lead's new orders start with `NEW TEAM`, and that every
  earlier claim is stale, even under a name a new helper now has.

Giving the board a location of its own lets a later run, in another work directory, read what
an earlier one wrote. It stays one team at a time: two leads on one board would both be `lead`.

Because the boss now writes checks as well as statements, a task can fix one check that the
boss cannot move: `task.final_check`, pinned at setup with the files it relies on.

## Putting a run away

A finished or abandoned run leaves two kinds of file. The repository and the records have
lasting value: one is the work, the other the audit. The workspaces, the board, the tools
and the settings do not, and they are worse than useless afterwards, because they look
live. A later boss session that searches the work directory and finds a board saying "h2
owns intervals" may act on it. The agents are not at risk: they cannot read `records/` or
`state/`.

So `./teardown.sh --archive` seals the two lasting parts into one dated file outside the
work directory, puts a plain status line on top (`abandoned run, stopped 14:41, 4 of 7
done, not verified`), and then deletes the rest. The facts the run report needs that lived in
`state/` and `config.json` (when the run started and ended and how, what was done, the agents and
their profiles, removals) go into the archived records as `run.json`, and the final page as
`report.html`, so the archive alone can show the run truthfully. "Verified" is judged by running
`verify.py` when the archive is made, not taken from the merge job's word. `--purge`
remains for runs with nothing to keep; it is not offered where unverified work may be
lost, such as after a crash.

## Reading a run afterwards

`harness/offline_monitor.py` is text for the boss to scan for trouble. `harness/report.py` is
a page for the owner: it shows at a glance how much was done, a timeline of the run to scale
(each agent's activity, every merge, block, pause, removal and time down), and the tables
behind it. Its time is the running time: pauses and the time down before a resume are given
back to the deadline, so they are stated beside it and do not count (`harness/runclock.py`;
`boss.sh status` uses it for "RUN COMPLETE in N min" too). It reads `config.json`, `state/`
and `records/` and writes nothing else, so it can be run at any time. On an archive it reads `records/` alone, and the run's facts from
`records/run.json` (or, for an archive older than that, from `STATUS.txt`, which does not say
the profiles or when a helper was removed). It is one file with no external scripts, styles
or fonts, so it can be mailed or opened offline, and everything taken from the records is
escaped: a merge title or a blocked command is text an agent wrote, and the page must not run
it.

## Lessons from building it

- **Monitor rules must judge commands, not text.** The lead's first orders said "never run
  git push" and a pattern rule read that as a push. The rules now ignore quoted text and
  here-document bodies.
- **A test can pass for the wrong reason.** "A wrong answer is rejected" once passed because
  the check had failed to start. The pre-launch test therefore also requires a right
  answer to be accepted.
- **Stop test gateways.** A gateway left behind by an interrupted test answered later
  requests with stale state. One gateway per directory is now enforced with a lock.
- **Keep reference solutions away from the agents.** `task/` is hidden from them.
- **A narrower monitor rule is a hole.** The rule for `.claude` and `.ssh` was once narrowed to
  "a path into them", so that an agent could grep for the word. A quoted or built path
  (`wc -c ~/'.claude'/history.jsonl`) then passed, and the sandbox did not hide that file: a
  session read the owner's prompt history with no pause. The bare-word rule is back, and the
  sandbox now hides the files themselves; a mention of the word is a known false alarm.
