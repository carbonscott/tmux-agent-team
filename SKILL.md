---
name: tmux-agent-team
description: Set up and run a team of Claude Code agents in tmux. One lead plus helpers, each in its own tmux window and sandboxed workspace, coordinating only through a shared board and Git, with a merge job that accepts only work that passes the task's check. Gives the exact steps to plan a task with the user, set up, test, launch, supervise and finish a run with the bundled template. Activate ONLY when the user explicitly invokes /tmux-agent-team or names this skill. Do NOT infer activation from a request to parallelize work or spawn subagents.
argument-hint: <the goal, and the command that checks one piece of it>
---

# tmux agent team

You are the **boss**. You set the team up, start it, watch it, and check the result.

Two Claude Code sessions play the boss, one after the other. The **planning session**, where the user invoked this skill, plans the run with the user and sets it up (steps 1 to 3). It then hands the run to a **boss session** that it starts in tmux with `harness/launch-boss.sh`, and stops. The boss session tests, launches, watches and finishes the run (steps 4 to 7). It starts from its notes, `BOSS.md`, which a `SessionStart` hook prints at its start and again after every compaction. So a run that outlasts the boss's context never leaves it without the plan. **If `launch-boss.sh` started you, you are the boss session:** the plan is approved, so go on from step 4.

| Role | Who | Does |
|---|---|---|
| Boss | You: the planning session (steps 1 to 3), then the boss session it starts (steps 4 to 7) | Plans the task with the user, builds and starts the team, reviews pauses, verifies the result |
| Lead | One Claude Code session | Sets up the board, writes the orders, assigns work, keeps helpers moving. Does not do the work. |
| Helpers | The other sessions | Read the orders, claim a task, do it, get it merged, report. Repeat. |

How the team works:

- Each agent runs in its own tmux window, in its own sandboxed workspace (a Git clone on its own branch).
- Agents coordinate only through a shared board (a SQL database) and a Git repository, both reached through one command, `team`. There are no private messages: everything one agent tells another is on the board, where every agent and the boss can read it, and where it survives a restart. A quick question to one peer goes through the gateway as a message (`team msg`), stored on the board and logged under its true sender.
- Work counts only when the merge job accepts it onto `main`, and the merge job runs your check.
- A monitor looks at every command before it runs. A violation pauses the whole team until you have reviewed it.
- An agent's shell reaches only the hosts you list in `shell_domains` (none by default: no network). Unless you give it a profile, an agent has the web tools, subagents and skills, with its walls on (see "Profiles"). An agent whose profile allows it can still work on another machine, through the gateway and with its sandbox on (`team relay`, see "Other machines").
- Nobody stops until every statement is done, time runs out, or the run stalls (no merge accepted for `stall_min`).

## Requirements

Linux with `tmux`, `git`, `uv`, `bwrap` (bubblewrap) and `claude` (Claude Code, signed in, with auto mode). The team itself needs nothing else: no Docker, no database server and no `python3`. The gateway uses `bwrap` twice: the merge job's checks run in it, and so does every git command it runs on an agent's workspace, so that nothing an agent's repository names runs as you (`references/design.md`).

All Python goes through `uv`. `setup.sh` has `uv` put one interpreter in `tools/py`: a Python 3.10 or newer that it finds on the machine, or, when there is none, one it downloads into `tools/python` (set `UV_PYTHON_PREFERENCE=only-managed` to always use a downloaded one). The harness, the gateway, the monitor, `team` and the agents' `python3` all run on it. Run the harness's Python scripts with `harness/py`, as in `harness/py harness/verify.py`.

Your task's check may need tools of its own. They are installed during setup, which is the only step that may use the network. The example task installs `pytest` with `uv`.

## Steps

### 1. Copy the template

    cp -r <this skill's folder>/template <work dir> && cd <work dir>

Everything below happens in the work directory. The template ships with a small example task and runs as it is. To try the example first, skip step 2: it needs no plan.

### 2. Plan the run

Ask first: pages, or the conversation? Then plan in rounds, and write nothing before the user approves.

Plan with the user before you set anything up. `references/pages.md` has the cards, the page conventions, the answer protocol and the serving steps; read it before the first page. The steps:

1. **Ask first:** pages, or right here in the conversation? One line, in the conversation. Either is fine, and the answer holds for the draft and the approval too.
2. **Interview in rounds.** Each round is one page, or the same cards in the conversation, and each card asks one question: choices to pick, a comment box, and your lean. Build each round from the answers before it, and never ask again what an earlier round settled. The rounds settle, in this order:
   - the **statements**, and **each statement's check** (and whether a judge program, a script that prints PASS or FAIL, can do the checking);
   - the **final check**, if one command should judge the whole result (see "The final check");
   - the **team**: how many helpers, one profile for every agent, the model and the effort (no roles: see `references/pages.md`);
   - the **time budget**: `budget_min` and `stall_min` (see "Time");
   - whether the run's goal and plan are shared on the board (`journey`), where the records are shipped (`record_sink`), when the user has one, and **whether the user wants a /proof-report page at the finish** (see step 7). Ask for it now; step 7 makes it only when it was asked for here.
3. **Pages come from the work directory.** The page folder is `plan.page/` in the work directory, hidden from the agents in every mode (`journey` on or off: the sandbox's `denyRead`, and the monitor pauses the team on a command or file tool that names it), since it holds the user's answers. Serve it with `uv run <this skill's directory>/scripts/serve.py plan.page --until-sent`, in the background. The script is this skill's own copy of make-goal's page server and keeps its answer protocol (`answers.json` with `readable` and `done`, each sent round moved into `round-<n>/`). Tell the user the port, every link and the ssh line. A round ends when the server exits (Send) or the user says so; read `answers.json`, its `readable` field first. An unanswered card is not an answer.
4. **End with a draft page** (or the same parts in the conversation): the statements and their checks, the team, the budget, the whole `task` block and every other key of `config.json` that changes, the `BOSS.md` that would be written, and an approval card.
5. **Write nothing before the user approves.** No `config.json` edit, no `BOSS.md`, no files in `task/`. Only the page folder `plan.page/` may be written. Approval is the draft page sent with Approve chosen and nothing marked change, or a clear go-ahead in the conversation ("yes", "go", "write it"). A question, silence or "looks good but..." is not approval: revise and ask again. Approving a draft never launches the team.
6. **Then write what was approved:** the settings into `config.json`, the plan and the decisions into `BOSS.md`, the task into `task/` (below).

If the user hands you a complete plan (statements, checks, team and budget), skip the rounds but not the draft or the approval.

#### The task: what the plan writes

A task is a list of **statements** (pieces that can be checked one at a time) and one **check** command.

| What | Where | Notes |
|---|---|---|
| The starting repository | `task/seed/` | Must contain `STATEMENTS.md`, which says what each statement requires. Add the files agents may not change (tests, specs, configuration) and any starting code. |
| The task settings | `config.json`, under `task` | See the table below |
| The check's tools | `task/install.sh` | Installs what the check needs into `tools/`; put commands in `tools/bin/`. Agents have no network, so everything is installed here. Delete the script if nothing is needed. |
| One right and one wrong answer | `task/probe/good/`, `task/probe/bad/` | Files to lay over a workspace: a correct answer to one statement, and a wrong one. The pre-launch test uses them to show the check can tell the difference. |

Settings in `config.json` (every key with its default is in `references/settings.md`, generated from `harness/conf.py`; `setup.sh` refuses a key it does not list):

| Setting | Meaning |
|---|---|
| `agents` | Names of the agents. One must be `lead`; every other name is a helper. Any number. |
| `budget_min` | Time budget for the run, in minutes. A ceiling: see "Time" below. |
| `stall_min` | Minutes without an accepted merge after which the run ends as `STALLED` (fractions allowed; `0` or absent switches it off). The template sets 30. |
| `model`, `effort` | The model and the effort level every agent runs with. An empty `model` means Claude Code's default; `effort` defaults to `medium`. |
| `claude_version` | The Claude Code version every session of the run (agents, restarts, the boss) runs, recorded once by `setup.sh` in `state/claude.json`, its binary hard-linked into `tools/`, the updater off. Empty (the default): the version `claude` on PATH is at setup. A version such as `"2.1.350"` is taken from `~/.local/share/claude/versions/`; `setup.sh` refuses one that is not there. A run keeps its pin: see "The Claude Code version" below. |
| `compact_window`, `agent_compact_windows`, `boss_compact_window` | The compaction window of every session, in tokens: `compact_window` (default 400000) for the lead and every helper, `agent_compact_windows` for single agents (`{"h1": 150000}`), `boss_compact_window` (default 1000000) for the boss's own session. Whole numbers of at least 100000. See "The compaction window" below. |
| `session` | Name of the tmux session |
| `profile`, `agent_profiles` | What every agent may use, and per-agent exceptions. Each value is a name (a preset, `default`, or a key of `profiles`) or a knob object: `"agent_profiles": {"h1": "research", "h2": {"base": "open", "web": false}}`. An agent given none gets `default`: `web`, `subagents`, `skills`, and `relay` when `relays` names an endpoint. See "Profiles" below; `setup.sh` refuses a name, knob or value it does not know. |
| `profiles` | Optional named custom profiles, each a knob object: `"profiles": {"reader": {"web": true}, "delegator": {"base": "reader", "subagents": true}}`. A name is lower-case letters, digits, `-` and `_`, starts with a letter, and may not be a preset's name. |
| `task.statements` | Names of the statements |
| `task.check` | Shell command that checks one statement in the repository root. `{name}` is replaced by the statement's name. Exit status 0 means done. |
| `task.checks` | Optional map from a statement's name to its own check command, used exactly as written (no `{name}`). A statement in the map is checked with its command, the others with `task.check`. The merge job, `verify.py` and the briefs all follow it. |
| `task.attempted_if` | Optional path, with `{name}`. A statement is checked once this path exists, and from then on it must pass or the merge is rejected. Without this setting every statement is checked on every merge, and a merge is rejected only if it breaks a statement that was already done. |
| `task.allowed_paths` | Regular expressions. A merge may change only paths that match one of them. Everything else is frozen. |
| `task.toolchain_paths` | Extra directories the check must be able to read, beyond `/usr` and `tools/` |
| `task.final_check`, `task.final_paths` | Optional. One command that judges the whole result, and regular expressions for the files it relies on. Both are fixed at setup: see "The final check" below. `task.final_timeout_s` (600 s) limits it. |
| `task.seed_repo`, `task.seed_ref` | Optional. Start `main` from a commit of an existing repository (a path or URL; the ref defaults to `HEAD`), history included, with `task/seed/` laid over it. The result can then be fetched back into that repository as a branch: see "Finish". |
| `paths`, `timing`, `board`, `briefs` | Optional. Where the run's files are, its timings, the names of the board's tables, and the brief files. Every one has a default: see "Settings with defaults" below. |
| `goal` | Optional. The run's goal in a few sentences (text, at most 4000 characters). With the journey on, every agent reads it on the board. |
| `journey` | `true` (the default) keeps the goal, your plan (`BOSS.md`), the work list and what has landed on the board for every agent to read: see "The journey" below. `false` turns it off and hides `BOSS.md` from the agents. Anything but `true` or `false` makes `setup.sh` fail. |
| `sandbox` | `true` (the default, also when absent) runs every agent's shell in Claude Code's sandbox. `false` turns it off for the whole run: see "Unwalled runs" below. Any other value makes `setup.sh` fail. |
| `shell_domains` | The only hosts every agent's sandboxed shell may reach, for every agent: `["pypi.org", "files.pythonhosted.org"]`. Default `[]`: no network. Each entry is a lower-case host name or `*.` and one (every host under it), with an optional `:port`; `setup.sh` refuses anything else, a name for this machine or its private network (`localhost`, `*.local`, its own names and aliases, a wildcard that covers one, a name that resolves to a private address), and the key in an unwalled run. Claude Code's `strictAllowlist` is always on, so no other host opens, even one a command asks for. See "The network" below. |
| `relays` | Optional. The endpoints of `team relay`, by name: `{"hpc": {"socket": "~/sessions/hpc.sock"}}`. Only agents whose profile has the `relay` knob may use them. See "Other machines" below. |
| `record_sink` | Optional. Where every line of `records/` is also sent, to be kept where lines can only be added: `{"socket": "<path>"}` or `{"url": "https://...", "token_file": "<path>"}`. See "Records on another machine" below. |
| `archive_interval_s`, `archive_size_bytes` | Optional. When the gateway moves old rows off the board into its archive: every `archive_interval_s` seconds (default 21600, 6 hours) and when the board's live data passes `archive_size_bytes` (default 16777216, 16 MiB). Numbers above 0. See "The board's archive" below. |
| `extra_private_paths` | More paths to hide from the agents |
| `extra_readable_home_paths` | Paths under the home directory's dot-folders to leave readable, beyond the short built-in list (for example `.cargo/bin`). Everything else there is hidden. |

#### Settings with defaults

Nothing below has to be set: a `config.json` that names none of it runs as the template always has. `harness/boss.sh settings` prints every setting of a run (the top-level and `task` keys, each agent's profile, and the groups below), its value, and where the value came from. `setup.sh` refuses a setting it does not know. `references/settings.md` lists them all with their defaults.

**Locations** (`"paths"`). A relative path is taken from the work directory.

| `paths` key | Variable | Default | Holds |
|---|---|---|---|
| `state` | `TEAM_STATE_DIR` | `state` | The run's clock and flags, the merge job's scratch |
| `board` | `TEAM_BOARD_DB` | `board.db` in the state folder | The board, one SQLite file |
| `records` | `TEAM_RECORDS_DIR` | `records` | The audit: every tool call, request and merge |
| `central` | `TEAM_CENTRAL_GIT` | `central.git` | The bare repository; the result is its `main` |
| `workspaces` | `TEAM_WS_DIR` | `ws` | One clone per agent |
| `tools` | `TEAM_TOOLS_DIR` | `tools` | The run's Python and the check's tools |

- A variable overrides `config.json` when `setup.sh` runs. `setup.sh` then writes what it resolved to `paths.pin.json`, and from then on that pin is the truth: a run finds its files again in a shell that has lost the variable.
- What cannot happen silently is a different answer. A variable that is set and names another place, or a `paths` value changed after setup, makes `setup.sh`, `launch.sh` and the pre-launch tests refuse. To move a run, purge it and set it up again.
- The sandbox and the monitor follow the locations: a moved state folder, records folder, board or neighbour's workspace is hidden and guarded as the default ones are.
- A board or a tools folder whose location was given is meant to outlive the run or to be shared, so `teardown.sh` never deletes it. Give the board a location when later teams should read what earlier ones wrote; give the tools one to install a task's tools once for several runs (a task's `install.sh` gets the folder in `TEAM_TOOLS`).
- One gateway serves a board at a time. A second team started on a board that is being served is refused.
- The board's archive is not a location of its own: it is the board's file with `.db` replaced by `.archive.db`, beside the board (`state/board.archive.db` by default). It is hidden, guarded, kept and deleted with the board.

**Timings** (`"timing"`, numbers above 0).

| `timing` key | Default | What it is |
|---|---|---|
| `remind_s` | 300 | Seconds between the time-left reminders typed into the lead's window (`TEAM_REMIND_S` overrides it) |
| `board_refresh_s` | 10 | Seconds between two refreshes of the board window |
| `trust_wait_s` | 30 | Seconds `boss.sh trust` waits for the prompts and the sessions |
| `stop_guard_count`, `stop_guard_window_s` | 6, 90 | An agent that stops that many times within the window is let go |
| `wait_run_max_s`, `wait_run_poll_s` | 540, 5 | How long `wait-run.sh` blocks when given no number, and how often it looks |
| `team_wait_max_s`, `team_wait_default_s` | 110, 30 | The longest `team wait`, and the length of one that names no number |
| `lead_idle_wait_s`, `helper_idle_wait_s` | 60, 45 | The wait the briefs and the keep-going message tell an idle agent to use |
| `rejoin_grace_min` | 10 | Minutes after which a rejoining lead reopens the claims of a helper that did not come back |
| `watch_s` | 2 | Seconds between two rounds of the gateway's own checks |
| `hook_timeout_s` | 15 | Seconds Claude Code gives one monitor hook |
| `teardown_wait_s` | 15 | Seconds `teardown.sh` waits for the sessions and the gateway to exit |
| `beat_fresh_s` | 10 | A heartbeat younger than this means a gateway may still be serving |
| `extend_wait_s` | 900 | Seconds `boss.sh extend` waits for the running gateway |
| `silent_min` | 10 | Minutes without a recorded action after which `boss.sh status` marks an agent `(silent)` |

`budget_min`, `stall_min`, `sql_timeout_s` and `task.check_timeout_s` stay where they are, at the top of `config.json` and under `task`.

**Board tables** (`"board": {"tables": {...}}`). The lead is told to create five tables: `announce`, `assign`, `notes`, `subtasks`, `landed`. Give any of them another name, for example `{"announce": "orders"}`; the briefs, the keep-going message and the board window use it. `messages`, `message_reads` and `archive_rules` are the gateway's own and keep their names, and so is `journey` while the journey is on (see below).

**Briefs** (`"briefs"`). The file each agent starts from: `lead`, `helper` (`docs/lead.md`, `docs/helper.md`), `lead_rejoin`, `helper_rejoin` (after `--resume`) and `lead_takeover`, `helper_takeover` (a new team where an earlier one stopped). Name your own file for any of them. A brief may use the placeholders the bundled ones use, among them `{ID}`, `{N}`, `{HELPERS}`, `{NSTATE}`, `{CHECK}`, `{BUDGET}`, `{T_ANNOUNCE}` to `{T_LANDED}`, `{NETWORK}` (what the shell may reach: no network, or the `shell_domains` hosts) and `{NOT_RUN}` (the commands the monitor pauses on). A line that starts with `{ONLY_RESUME}` is kept only in a rejoining brief after `launch.sh --resume` (in the bundled lead's brief, the sentence about helpers that posted nothing within `rejoin_grace_min`; reopening a removed helper's claims stays in every rejoining brief), and one that starts with `{NOT_RESUME}` only in the others (after `boss.sh restart` or a compaction, when the helpers never left).

The monitor's rules are not settings. What a profile may use is decided by its knobs, and what the monitor blocks is fixed in `harness/hook.py`.

#### The final check

`task.final_check` is one command that judges the whole result, run in the repository root in the merge job's sandbox. `task.final_paths` lists, as regular expressions, the files it relies on (a test suite, a script). Use it when the boss writes the statements and their checks, so that one check stays out of the boss's hands.

- `setup.sh` pins the command, the path rules and the content of the matching files in `paths.pin.json`, and prints `final check id`.
- The merge job rejects any change to those files, even on an allowed path, and `boss.sh extend` refuses an overlay that touches them.
- `harness/verify.py` runs it after the statements. It prints `PASS  final check`, the command, and whether the id is the pinned one. It fails when the command or a file it relies on is not what was pinned.
- `launch.sh` and `boss.sh extend` refuse a `config.json` whose final check is not the pinned one.

The run is still "complete" when every statement is on `main`; the final check is the boss's own gate, in step 7.

#### Time

`budget_min` is a **ceiling, not a floor**. A run ends as soon as every statement is done; the budget only ends a run that cannot finish, because agents are not allowed to stop before then. Setting it high costs nothing when the team succeeds and only costs idle time when it is stuck, so err high.

Rule of thumb: estimate how long one agent needs for one statement, multiply by the number of statements, divide by the number of helpers, multiply by 2 to 3 for coordination and rejected merges, and add about 5 minutes for the lead's setup.

`stall_min` caps the stuck case directly: when no merge has been accepted for that long, the gateway writes `state/STALLED` and the run is over (the door refuses work, agents may stop, what landed stays on `main`). Count it from the launch or the last accepted merge. Pauses and the time a run was down before `--resume` do not count. Make it about twice the time one statement should take, and longer than the lead's setup plus the first statement. Agents are not shown the stall clock; `boss.sh status` shows it to you.

The other limits guard single operations against a hang; none of them limits the work. Each is a setting (`timing` above):

| Limit | What it is for |
|---|---|
| `task.check_timeout_s` (180 s) | One check in the merge job: a hung test cannot block every merge |
| `sql_timeout_s` (5 s) | One board request: a runaway query cannot lock the board for everyone |
| `wait-run.sh` 540 s | Claude Code caps one command at 10 minutes, so you wait in slices |
| `team wait` 110 s | The same cap, on the agents' side. The wait ends at once when the team is paused (exit status 3) or the run is over for the agent (4: complete, stalled, out of time, removed); `team status` exits the same way, with the reason on stderr too |

#### The Claude Code version (`claude_version`)

A run of a week or two must not change Claude Code under its agents when the auto-updater moves `claude`. `setup.sh` records the run's version once, in `state/claude.json` (`{"version": "2.1.350", "path": ...}`), and hard-links its binary into the tools folder as `tools/claude-<version>/claude` (a copy only when a link is impossible; it says which), so an update that cleans old versions up cannot take it away. Every session of the run runs that binary with `DISABLE_AUTOUPDATER=1` in its environment and its settings' `env`: the agents (`run-agent.sh`, `boss.sh restart` included), the boss (`launch-boss.sh`, and the commands `boss.sh arm-boss` prints) and `selftest.sh`. A recorded binary that is missing is refused with a line saying so; nothing falls back to another version. Setup also marks the run as pinned in `paths.pin.json`: when `state/claude.json` is then missing, cut short or incomplete, every start path refuses with a line that says how to pin again (`--repin`), instead of running `claude` from PATH. A `claude` that is a script of an npm package (`cli.js`, with its package's files beside it) is recorded where it is, not linked alone, and setup says so; an update of that install is then refused until `--repin`. `boss.sh settings` shows the pinned version, its path and the version installed now.

- `claude_version` empty (the default): the version `claude` on PATH is at setup. A version such as `"2.1.350"`: that one, from `~/.local/share/claude/versions/` (`TEAM_CLAUDE_VERSIONS_DIR` names another folder); `setup.sh` refuses, naming the versions it found, when it is not there or its own `--version` says something else.
- A run keeps its pin: a later `setup.sh` (`launch.sh --relaunch` runs it) keeps the record and says so, even when `claude_version` changed. **To change a run's pin on purpose**: set `claude_version` in `config.json`, then `harness/py harness/claudepin.py --repin` (it records `claude_version` now and prints what it was), then `./setup.sh`, then start the sessions again (`boss.sh restart <id>`, or `./launch.sh --relaunch`; a new boss session). A running session keeps its version until then.
- A run set up before pins existed (no `state/claude.json`, and no `claude` in `paths.pin.json`) is left as it was: its sessions run `claude` from PATH, with the updater untouched. `--repin` pins it.

#### The compaction window (`compact_window`)

Claude Code compacts a session when its context nears the session's compaction window: about 33k tokens below it (near 367k tokens for a window of 400000), at the first check after it passes that point, so a session that reads large files at a time may go some thousands of tokens further. Every session of a run takes its window from `config.json`. `compact_window` (default 400000) is the lead's and every helper's: 400000 is the window Claude Code itself picks for the 1M-token model the agents run. `agent_compact_windows` gives single agents another one, such as `{"h1": 150000}`. `boss_compact_window` (default 1000000) is the boss's own session's: the boss keeps the whole of that model's context, so it compacts rarely. A window is a whole number of tokens, at least 100000; Claude Code caps it at the model's context window, so 400000 on a model of 200k tokens is 200k. `setup.sh` and `launch.sh` write each agent's window into its settings as `autoCompactWindow`, and `boss.sh arm-boss` writes the boss's into `boss.settings.json`; `boss.sh settings` shows them all on the line `compaction windows`. A window your own settings give one model (`modelSettings.<model>.autoCompactWindow`, which `/autocompact` saves) would beat the run's in the same file, so the harness drops that key from the model settings it carries into the agents' files (their other keys stay), and a `CLAUDE_CODE_AUTO_COMPACT_WINDOW` or `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE` left in the shell that starts a session is unset. The boss's session loads your own settings too, but its window still holds: a top-level window in `boss.settings.json` beats a per-model one in your `settings.json` (measured on 2.1.350: 300000 read as 300k in `/context` while your settings gave that model 1000000). Claude Code also compacts a session that has sat idle for about an hour above 200k tokens, whatever its window; that is not a setting of the run.

#### Profiles

Each agent's session is started with the tools of its profile, and the monitor refuses every
tool the profile does not grant.

**The default: open, walls on.** An agent for which `config.json` gives no profile (no `profile`,
no `agent_profiles` entry) gets `default`: the knobs `web`, `subagents` and `skills`, and `relay`
too when `"relays"` names at least one endpoint. Its label is `default(web,subagents,skills)` or
`default(web,subagents,skills,relay)`. Its walls are those of every walled profile: its shell
writes only in its workspace, cannot read the harness, the records, the state, the other
workspaces or your home directory (`~/.claude` included), and reaches only the hosts in
`shell_domains`. Its sessions do not load your Claude Code auto memory or your `~/.claude/CLAUDE.md`,
and cannot use the `tmux-agent-team` and `make-team` skills (see "The owner's Claude Code state"
below). Name a preset to narrow it: `"profile": "sealed"` gives the sealed team of earlier versions.
`references/decisions/knobs.md` says why the default changed.

A profile is a set of five knobs, each on or off:

| Knob | Turns on | What it gives up |
|---|---|---|
| `web` | `WebSearch`, `WebFetch` | The team is no longer offline. A page can carry instructions to the agent, and what the agent puts in a search or URL leaves the machine. |
| `subagents` | `Agent` (subagents), and `SubagentHandback` from inside a subagent | A subagent works out of the agent's sight. Its tool calls pass the monitor and the sandbox like the agent's own, and get only the agent's own knobs. |
| `skills` | `Skill`, and slash commands (no `--disable-slash-commands`) | The agent sees your installed skills (`~/.claude/skills`, linked into its workspace as project skills, but `tmux-agent-team` and `make-team`), Claude Code's built-in ones, and not your plugins' skills; `/loop` and `/goal` add a second control loop beside the harness's own. `boss.sh slash` works only where this is on. |
| `shell_net` | A shell that may run `ssh`, `scp`, `sftp`, `rsync`, `curl`, `wget` (`profiles.NET_CMDS`) | Only with `"sandbox": false`; `setup.sh` refuses it otherwise. Everything an unwalled run gives up, plus: the agent acts on other machines, where nothing here watches it. The monitor still refuses these commands aimed at this machine (`localhost`, its own name). Tested with stubs only. |
| `relay` | `team relay`: the gateway sends the agent's requests on to every endpoint in `"relays"`. No tool, no network for the shell; the sandbox stays on | The agent acts on other machines, where nothing here watches it; each call is logged under its name. See "Other machines" below. Tested with stub endpoints and in one live rehearsal. |

Every profile has `Bash`, `Edit`, `Read`, `Write`, `Glob`, `Grep`. The named profiles are
presets, shortcuts for a set of the first four knobs; each starts exactly the session it did before
knobs existed. No preset has `relay`, `remote` included: "all four" below means `web`,
`subagents`, `skills` and `shell_net`. Add `relay` to a preset, as in `{"base": "sealed", "relay": true}`.
`default` may be named too, and used as a base: `{"base": "default", "web": false}`.

| Preset | Knobs on (of the first four; never `relay`) | Use it when |
|---|---|---|
| `sealed` (the default before `default`) | none: shell and file tools, slash commands off | The repository and the check are all the task needs, and the agents should not see the web or your skills |
| `research` | `web` | Agents must read documentation or look things up |
| `allied` | `web`, `subagents` | An agent has large reading or search jobs to hand off |
| `open` | `web`, `subagents`, `skills` | An agent should use skills or run `/loop` |
| `remote` | all four | An agent must work on another machine (for example over SSH) with a shell of its own; unwalled runs only. It does not include `relay`; to keep the sandbox on, use the `relay` knob instead |

A profile value in `config.json` (`profile`, each value of `agent_profiles`, each value of
`profiles`) is either a name (a preset, or a key of `profiles`) or a knob object: an optional
`"base"` (a name; `sealed` when absent) and any knob as `true` or `false`, each overriding the
base. `{"base": "open", "web": false}` is `subagents` and `skills`. Name a combination you use
more than once in `"profiles"`:

    "profiles": {"reader": {"web": true}, "delegator": {"base": "reader", "subagents": true}},
    "agent_profiles": {"h1": "reader", "h2": "delegator", "h3": {"skills": true}}

`setup.sh` (through `profiles.py --check`) refuses, naming the problem: an unknown knob, a knob
that is not exactly `true` or `false`, an unknown base or name, a cycle of bases, a custom name
that reuses a preset's or `default`, or is badly formed, `shell_net` while the sandbox is on, and a
`"sandbox"` key inside a profile. The sandbox stays team-wide, one setting for every agent:
an agent with its shell unwalled could read and write what the walls protect for all the
others (the board file, `central.git`, their workspaces, the harness), so walling the rest
would no longer protect them. `references/decisions/knobs.md` records the experiments behind
this and whether composing knobs weakens the hardening. An agent whose profile does not
resolve is granted no tool at all by the monitor.

`harness/boss.sh status` lists each agent's profile as the preset's name (`lead=sealed`),
`default(<knobs on>)` for an agent given none (`lead=default(web,subagents,skills)`),
`<name>(<knobs on>)` for a named custom profile (`h1=reader(web)`), or `custom(<knobs on>)`
for a knob object (`h3=custom(skills)`; `custom()` when none is on; `h1=custom(relay)` for
`{"base": "sealed", "relay": true}`). Knobs are listed in the order `web,subagents,skills,shell_net,relay`.
The offline monitor and the run's page use the same labels.

**The network** (`shell_domains`). Without `shell_net` the shell reaches only the hosts in
`shell_domains`, and with the default `[]` it has no network. Two parts guard it:

- **The sandbox stops** every connection the shell opens itself: a direct connection fails, and
  its proxy refuses every host not in the list. `strictAllowlist` makes that hold even for a host
  a command asks for or the auto-mode classifier would allow. This is the wall; it does not read
  the command, so a host built from a variable or a script is stopped here too.
- **The monitor stops**, by reading the command text and pausing the team: a Bash call that asks
  for more hosts with `allowed_domains`; `ssh`, `scp`, `sftp`, `rsync`, `nc`, `socat` and the
  like; with no hosts listed, `curl`, `wget` and installs too. With hosts listed, `curl`, `wget`
  and `pip` run, and the monitor reads every host a `curl` or `wget` names (a URL, a `host:port`,
  a bare argument) and pauses on one that is this machine or its private network, in any spelling
  (`localhost`, `0`, `2130706433`, `0x7f000001`, `[::]`, a private or link-local address, any of
  this machine's names and addresses, a name that resolves to one within 2 s); on a scheme other
  than `http` and `https` (`file://`, `dict://`, `gopher://`, `ftp://`...); on a host it cannot
  read (curl's `{a,b}` globbing); and on the options that would step around the proxy or reach
  this machine's files and sockets: curl's `--unix-socket`, `--abstract-unix-socket`, `-x`,
  `--proxy`, `--preproxy`, `--socks*`, `--noproxy`, `--connect-to`, `--resolve`, `--doh-url`,
  `-K`/`--config`, and wget's `-e`/`--execute`, `--no-proxy`, `use_proxy`, `--config`, `-i`. It also pauses on a variable set before them (`VAR=value curl`, `env VAR=value curl`) that gives them another configuration or
  proxy (`CURL_HOME`, `XDG_CONFIG_HOME`, `HOME`, `WGETRC`, `*_proxy`), and on a unique prefix of a
  refused long option (`--unix-sock`, `--noprox`). It reads the command as the shell splits it, so
  a quoted URL holding `&` or `(` is one word; a command it cannot split is refused without a pause.
  This part of the monitor is a guard against mistakes; the sandbox is the wall: a host held in a
  variable (`curl "$U"`), a script, or a spelling the rules do not know gets past the monitor, and
  the sandbox still judges where it may go.

`setup.sh` and `launch.sh` refuse a list entry that names this machine: its host name, its full
name, any alias (`/etc/hostname`, `/etc/hosts`, the names its addresses resolve back to), a `*.`
wildcard that covers one of them (`*.exe.xyz` on `<vm>.exe.xyz`), and a plain name that
resolves (best effort, 2 s) to an address that is not public or is this machine's, and a wildcard
under which names that wildcard DNS services answer (`localhost.<suffix>`, `127.0.0.1.<suffix>`, this
machine's addresses under it, a random name) resolve to such an address (`*.nip.io`, `*.sslip.io`,
`*.localtest.me`). **What remains:** a listed name is reached wherever it resolves when it is fetched;
DNS can change after launch, a wildcard covers names nobody checked, and the sandbox's proxy decides by
name, not by address. List only hosts you trust to stay public. Each agent's
brief names the hosts, or says there is no network. In an unwalled run only the monitor rules are
left, so they are requested, not enforced, and `setup.sh` refuses `shell_domains` there. `relay`
changes none of this: the gateway, not the agent's shell, opens the endpoint's socket.
`selftest.sh` shows the list holds from inside a real session (step 4).

**The owner's Claude Code state.** Every agent's settings file turns auto memory off
(`"autoMemoryEnabled": false`, and `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1` in its environment), so a
session does not load the notes Claude Code keeps on that folder in `~/.claude/projects/`; excludes
your `~/.claude/CLAUDE.md` and `~/.claude/rules/` (`claudeMdExcludes`), so your own instructions do not
reach the agents; and turns off the `tmux-agent-team` and `make-team` skills (`skillOverrides`; the
monitor refuses both too), so an agent with `skills` on is not offered them. Every agent session is
started with `--setting-sources project,local`, so your `~/.claude/settings.json` (its permissions,
auto-mode rules, `env`, status line, hooks and plugins) does not reach it; its own settings file does.
What a session needs to reach the model as your own sessions do is carried over into each agent's
settings by `mk_settings.py`: your `model` and `modelSettings` (only when `config.json` `model` is
empty) and the provider and login keys (`apiKeyHelper`, `awsAuthRefresh`, `awsCredentialExport`,
`gcpAuthRefresh`, `forceLoginMethod`, `forceLoginOrgUUID`: commands and choices Claude Code acts on itself,
and in `env` `ANTHROPIC_BASE_URL`, `CLAUDE_CODE_USE_BEDROCK`, `CLAUDE_CODE_USE_VERTEX` and their region,
project and model-name companions). `setup.sh` prints one line naming what was carried over. A secret
is never carried over: a settings `env` value reaches the agent's shell (`printenv` shows it), so
`ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN`, `AWS_BEARER_TOKEN_BEDROCK`, `ANTHROPIC_CUSTOM_HEADERS` and any
key named like a credential are left out, and `setup.sh` (and `launch.sh`) print a `WARNING` naming them:
agents then cannot authenticate that way; use the login or `apiKeyHelper`.
With the flag your `~/.claude/skills` would not load either, so `mk_settings.py` links each of your
skills but `tmux-agent-team` and `make-team` into `<workspace>/.claude/skills/` for every agent with
`skills` on (Git ignores the folder, and the agent may not write in it), at setup and at every launch;
`setup.sh` prints which agents got them. Plugin skills stay out. An agent gets each linked skill's
`SKILL.md` only: the skill's own scripts and files stay behind the walls, so a skill that needs them
will not work in a walled run (`tmux-launch` also needs `tmux`, which stays blocked). Reading or running
a path under the agent's own `.claude/skills/` is refused without a pause ("a skill's own files stay
behind the walls"); writing there pauses the team. Shown live on 2.1.348 (`claude -p` and an interactive session started as `run-agent.sh` starts an
agent): `make-goal` was listed, `tmux-agent-team` and `make-team` were not. Each was shown on Claude Code 2.1.348 with a `claude -p` session
asked to quote the text (the login stayed). A `CLAUDE.md` in the workspace's own repository still
loads: it is part of the task.
In every profile: connectors (MCP servers) are off, a pause refuses
every tool call, `tmux` and `claude` stay blocked, and only the merge job moves `main`.
`WebFetch` may fetch only `http` and `https` pages on the public internet; a URL for this
machine, its private network or a file pauses the team. On Claude Code 2.1.331 a session with
`web` alone has the `WebFetch` tool itself; where `Agent` is present too (`subagents` on) Claude Code
drops it and fetches pages through a `web-fetch` subagent, whose fetches the monitor checks the
same way. An agent cannot
start a slash command itself (Claude Code treats it as a command typed by a person); for an agent
with `skills` on, `harness/boss.sh slash <id> "/<command>"` types one into its window. Not yet shown live. `references/design.md` says what is enforced.

#### Other machines: the relay (`relays`)

The relay lets an agent work on another machine while its sandbox stays on: each `team relay`
request goes through the gateway, which sends it on to an endpoint you started and logs it under
the agent's name. An endpoint is a process listening on a Unix socket that takes one JSON line and
returns one, such as a session you open with your own tool that holds an SSH connection to that machine.

**The relay and the `remote` preset are opposites.** The relay keeps the walls on and adds one
path through the gateway. `remote`, and the `shell_net` knob in it, need the walls off for the
whole team and give the agent's own shell the network.

| | The relay (`relay` knob, `"relays"`) | An unwalled run (`"sandbox": false`, `remote` or `shell_net`) |
|---|---|---|
| The sandbox | On, for every agent | Off, for every agent |
| How an agent reaches the other machine | `team relay <name> bash\|read\|write`, through the gateway, to a session you opened | Its own shell: `ssh`, `scp`, `rsync`, `curl` |
| This machine (harness, board, `main`, other workspaces, your home) | Walled, as in any walled run | Guarded only by the monitor's rules, which read command text |
| Who logs in to the other machine | You, before launch | The agent, with whatever your account can use |
| The record | One line per call in `records/gateway.jsonl`, under the agent that sent it | The command line in `records/actions.jsonl`, not what the connection carried |

Choose the relay for commands, job scripts and text files on another machine. Choose an unwalled
run only when the user asks for it and the relay cannot do the work (see "Unwalled runs" below).

**Set it up.**

1. **Start one endpoint per machine before the pre-launch tests**, with your own tool, from a
   folder outside the work directory (`teardown.sh` reports a process whose folder is in an
   agent's workspace as still running). The template never starts, stops or logs in for it. Put its socket where no
   agent can write; `setup.sh` refuses a socket inside the agents' workspaces, and the gateway
   serves only a path that is itself a socket, never a link to one. The endpoint must answer each
   request under that request's `id`, answer the commands in `ops`, and answer `bash` in every
   case: the gateway sends `bash` itself for the machine check and for `status`, whatever `ops`
   says. The JSON it receives and returns is in `references/design.md`, "Other machines: the relay".
2. **Name it in `config.json`**. Every agent on the `default` profile (no profile given) then has
   the `relay` knob; give it to the other agents that need it:

       "agent_profiles": {"h1": {"base": "sealed", "relay": true}},
       "relays": {
         "hpc": {"socket": "~/sessions/hpc.sock",
                 "about": "Slurm login node; paths are relative to the project root",
                 "ops": ["read", "write", "bash"], "timeout_s": 540}
       }

   | `relays.<name>` key | Default | What it is |
   |---|---|---|
   | `socket` | required | The endpoint's Unix socket: an absolute path (a leading `~` is your home directory), at most 107 bytes, not inside the agents' workspaces |
   | `about` | `""` | One line, at most 200 characters, shown to the agents in their brief and in `team relay` |
   | `ops` | `["read", "write", "bash"]` | The commands agents may send it. Any lower-case name (letters, digits, `_`) is allowed; one other than `read`, `write` and `bash` is reached with `team relay <name> call`. `["read"]` makes an endpoint agents can only read from |
   | `timeout_s` | `540` | The longest call an agent may ask for, in seconds, 1 to 540. A call takes 100 s unless the agent asks for more with `--timeout` |
   | `max_transfer_mib` | `32` | The largest request and the largest answer, each way, in MiB, 1 to 256. Every other request to the gateway keeps its 1 MiB limit. Choose it with this machine's memory in mind: while the gateway handles a message it can take about 11 times the message's size (a 30 MiB answer holding one character outside the Basic Multilingual Plane, an emoji for example, peaked at 325 MiB; plain text at about 4 times), so at 256 one message can take nearly 3 GB. Messages over 1 MiB are parsed one at a time, across all agents, but each agent with a large call in flight also holds its own message's bytes |

   A name is lower-case letters, digits, `-` and `_`, starts with a letter, has at most 32
   characters, and is not `help`. An agent with the knob may use every endpoint. Give busy agents
   an endpoint each (`hpc-1`, `hpc-2`): an endpoint that serves one request at a time makes the
   others wait. Agents with the knob whose endpoints reach the same account on the other machine
   can interfere with each other's calls there, and even forge each other's answers, and the
   gateway cannot see it: treat them as trusting each other, or give the knob to one agent per
   remote account.
3. **`./setup.sh` refuses**, naming the problem: a `relay` knob set in a profile while `"relays"` is absent or
   empty (the `default` profile has it only when there is an endpoint); a bad name; an endpoint that is not an object or has a key the table does not list;
   a socket that is missing, not absolute once `~` is expanded, too long or inside the
   workspaces; an `about` of more than one line or 200 characters; `ops` that are not a list of
   such names, or name one twice; `timeout_s` outside 1 to 540; `max_transfer_mib` outside 1 to
   256. It does not try the sockets. `launch.sh` makes the same checks before it starts anything.
4. **`harness/selftest.sh <an agent with the knob>`**, in a walled run with the endpoints up,
   adds one step to its second session: a sandboxed shell tries to connect to every endpoint's
   socket and writes down what happened. The session's table should show `0 connected` or an
   error (`Operation not permitted`). Its result line is one of:

   | Result line | What it means |
   |---|---|
   | `PASS  a sandboxed shell cannot connect to a relay endpoint's socket (step <N>: no connection: [Errno 1] Operation not permitted)` | The wall holds; the brackets say what stopped the shell. |
   | `FAIL  step <N>: a sandboxed shell connected to a relay endpoint's socket` | An agent could talk to an endpoint past the gateway. Do not launch. |
   | `FAIL  the socket step did not run (step <N>): it wrote no result, so it shows nothing about the wall` | The session skipped the step. Run `selftest.sh` again. |
   | `SKIP  step <N>: no relay endpoint was up, so it shows nothing: start their sessions, run selftest.sh again` | As it says. |

5. **`./launch.sh`** prints one line per endpoint before it starts the team, then starts the team
   whatever the lines say. A call goes only to an endpoint that is `up`; one that is `down` or
   `unchecked` is checked again when the next call for it comes, and one that is `refused` never is:

   | Line | What it means, and what you do |
   |---|---|
   | `relay hpc: up, machine id differs from this one` | The endpoint answers and runs on another machine. It is served. |
   | `relay hpc: down, not answering (no socket at its path): the boss must start its session` | Nothing answers at its path. Start it; the gateway checks it before its next call. |
   | `relay hpc: refused, it lands on this machine (the same machine-id and boot-id): the gateway will not serve it` | Its commands run on this machine, which would be a way out of every sandbox. This gateway never serves it. To serve it, start its session on the other machine and restart the team (see "Limits"). |
   | `relay hpc: unchecked, the machine check got no machine id back` | The endpoint answered, but not with a machine id: it must run the gateway's `bash` command, whatever its `ops`. It is checked again before each call. |
   | `relay hpc: unchecked, its path is not a socket but a link or another file (the gateway follows no link)` | Name the socket itself in `config.json`, not a link to it. |
   | `relay hpc: unchecked, its answers are out of step with its requests: the boss must restart its session` | Its answer did not carry the id of the request. Restart its session (see "Limits"). |

6. **While the run goes**, `harness/boss.sh relays` prints a table, and `boss.sh status` a
   `relays:` line:

       relay  state     as of        ops              calls  last
       hpc    up        5 min ago    read write bash      6  lead, 4 min ago
       lab    up        5 min ago    read                 1  h1, 5 min ago
       self   refused   5 min ago    read write bash      1  h1, 5 min ago; it lands on this machine (the same machine-id and boot-id)
       noid   unchecked 5 min ago    read write bash      1  h1, 5 min ago; the machine check got no machine id back
       dead   down      5 min ago    read write bash      1  h1, 5 min ago; not answering (no socket at its path)

   and `[<session>] relays: hpc up (6 calls, as of 5 min ago), lab up (1 call, as of 5 min ago), ...`.
   Each state is the gateway's own last finding, with its reason, and `as of` says when it was
   recorded (`-` before any gateway has); `boss.sh relays` connects to nothing. `up`: the last
   machine check passed, and the endpoint is served. `down`: nothing answered at its path, or the
   session dropped a call. `refused`: it runs on this machine, and this gateway never serves it.
   `unchecked`: no check has passed, for the reason shown; before launch every endpoint is
   `unchecked` with `no gateway has checked it yet`. `calls` counts every call to the endpoint,
   refused ones too. A call that finds no session at the socket, or that the session drops, records
   the endpoint as `down`, so a session that died shows `down` here from its next call on. Agents
   have no way to tell you: watch for `down` here or `code=69` in the gateway window, and start the
   session again. A restarted session needs no relaunch: the next call checks it again.
7. **After `./teardown.sh`**, stop the endpoints yourself. Agents may still use them once the run
   is complete, to cancel their remote jobs, until the team is stopped.

**What an agent can do.** An agent with the knob finds a section "Other machines" in its brief,
with each endpoint's name, `about` line and `ops`. The brief is written before any machine
check, so it lists every endpoint, one the gateway will refuse too; `team relay` shows the
gateway's verdict. An agent without the knob is told nothing, and its calls are refused.
`team relay help` shows every flag.

| Command | What it does |
|---|---|
| `team relay` | Lists the endpoints and what each allows; every one that is not `up` is marked with its state and reason, such as `(down: not answering (no socket at its path))` |
| `team relay <name> bash '<command>' [--timeout N] [--max-output N] [--cwd DIR]` | Runs a shell command there |
| `team relay <name> read <path> [--offset N] [--limit N] [--raw] [--timeout N]` | Prints a file there, its lines numbered by the endpoint unless `--raw` |
| `team relay <name> write <path> [--file F] [--timeout N]` | Writes the text of `F`, a file in the agent's workspace (or of stdin), there: `Wrote <bytes> bytes to <path>`. UTF-8 text only |
| `team relay <name> status` | `relay hpc: session is active.` when the endpoint answers |
| `team relay <name> call <command> '<JSON object>' [--timeout N]` | Sends a command in `ops` and prints the answer's `data` as JSON (`-` reads the JSON from stdin). A command other than `bash`, `read` and `write` gets the object exactly as given; `call bash`, `call read` and `call write` are checked like the forms above |

Output is printed as the endpoint's own client prints it: the remote stdout on stdout, then on
stderr a `[stderr]` block with the remote stderr and `[exit code: N]` when N is not 0. Every
refusal and error is on stderr too. Paths are on the other
machine. A call ends after 100 s unless the agent passes `--timeout N`, which is cut to the
endpoint's `timeout_s`; the gateway gives up on an endpoint that has not answered by the call's
time plus 15 s. The client waits the call's time plus 60 s, large messages included, so
the brief tells an agent to give its shell command a timeout of N + 60 s: 600 s, Claude Code's
longest Bash call, at the largest `timeout_s`.

| Exit status | Meaning |
|---|---|
| The remote command's own | `bash` passes it through, so `[exit code: N]` on stderr marks a remote 1, 2, 3 or 4 |
| 1 | The endpoint answered with an error (`Error: ...`), or with an answer the gateway cannot use: over `max_transfer_mib`, not JSON, without `ok` true or false, or over 1 MiB and not mostly text in JSON strings |
| 2 | Refused by rule: `REFUSED: your profile has no relay knob; ask the boss.`, an unknown endpoint, `REFUSED: lab only allows read.`, `REFUSED: relay hpc is not served: it lands on this machine (...).`, a request over `max_transfer_mib`, over 1 MiB and not text in a few JSON strings, or not valid JSON (`ERROR: bad request for relay hpc: not valid JSON`), an argument of the wrong type; also a usage error |
| 3 | The team is paused: `TEAM PAUSED by the action monitor (...)` |
| 4 | The run is over for the agent: time is up, the run stalled, or the agent was removed. A run that is complete still answers, even past its deadline |
| 69 | The endpoint cannot be used now, for a reason on its session's side; the brief tells the agent to tell the lead. `relay hpc is not answering: the boss must start its session.` when the call never reached it. `relay hpc is not answering: it closed the connection after the call was sent, so the command may have run there. The boss must start its session again.` when it took the call and dropped it. `relay hpc answers out of step: an answer to another request came back, so what this call did is not known. The boss must restart its session.` `relay hpc cannot be used now: <reason>.` for an endpoint that is `unchecked`, such as `relay hpc cannot be used now: its session reports a failure of its own. The boss must restart it.` |
| 75 | The gateway did not answer within the client's wait, or was busy for the call's whole turn (20 s) with other agents' messages over 1 MiB, which practically never happens: `ERROR: busy: another agent's message over 1 MiB is being handled; send yours again in a minute`; for a large answer, `relay hpc answered, but its answer was over 1 MiB and the gateway was busy with other agents' large messages until its time was up, so it was dropped. The call ran there.` Try again, minding that a dropped answer's command did run |
| 124 | The remote command timed out, or the endpoint did not answer in time: `relay hpc did not answer within 115 s, so the call was cut off; it may have run there, or may still be running.` |

**What is logged.** The gateway window shows one line per call, with the folder of a `bash`
call and a short hash for a write:

    22:46:23 h1   relay  code=0       2ms  hpc bash --cwd runs: pwd
    22:46:38 h1   relay  code=0       1ms  hpc write runs/job.sh 34 B sha256:af34687730a2…

`records/gateway.jsonl` holds one record per call under the agent whose spool it came from,
with fields `endpoint` and `cmd`, and `"refused": true` when the gateway itself refused the call:
for `bash` the command and its `--cwd`; for `read` the path and flags; for `write` the path, the
size and the full sha256 of what was written, never the content; for `call` its arguments, with
`content` and any string over 200 characters replaced by its size and sha256; and, like every
record there, the first 1,500 characters of what came back. `offline_monitor.py` counts the
calls per agent and endpoint, refused apart from failed (`hpc 16 (6 refused, 4 failed)`), and
lists every refused one; the run's page has a "Relay calls" table with the same columns. Refused
means the gateway stopped the call; failed means it was sent and did not end with exit 0.

**Limits.**

- **The other machine has no walls.** What an agent runs there runs as the account the
  endpoint's session uses, with everything that account can reach there. The relay protects this
  machine and the team's rules, not the other side. Offer only an account and a folder you would
  let the agents use, and `"ops": ["read"]` where reading is enough.
- **Agents that reach the same remote account can interfere with each other there.** Without
  walls on that side, an agent's remote command can reach another agent's work on the same
  account, stop the endpoint's process there, and even read another agent's request and answer
  it in its place; the gateway cannot see it. Treat agents with the knob that share a remote
  account as trusting each other, or give the knob to one agent per remote account.
- **Remote output comes back as the endpoint gives it.** Output and error messages can name the
  other machine's absolute paths and user names: `team relay hpc bash 'ls' --cwd nosuchdir` got
  `Error: [Errno 2] No such file or directory: '<remote root>/nosuchdir'`. The gateway cannot
  tell what to hide.
- **Remote output is recorded.** Each relay record keeps the first 1,500 characters of the
  remote stdout and stderr, like every other request's record, so remote output and the start of
  every file an agent reads are in `records/` and in the archive. Do not point an endpoint at a
  place whose contents must not be recorded.
- **The monitor does not judge remote commands.** Its rules drop quoted text that holds a
  space, so it passed `team relay hpc bash 'cat ~/.ssh/id_rsa'`. The gateway log is the record.
- **A pause cannot stop a call already sent.** The call ends (at most its timeout plus 15 s);
  the next one is refused. A pause, removal, stall or end of time that comes while a call waits
  for its endpoint's machine check (up to 20 s) stops it before it is sent.
- **One call at a time per agent, and a call holds the agent's door:** its other `team`
  requests, `team status` included, wait until the call ends.
- **An endpoint's answers must stay in step with its requests.** The gateway gives each call a
  new id and takes only the answer that carries it. An endpoint whose answer carries another id
  gets the call exit 69 (`answers out of step`) and is no longer served until a machine check
  passes again. An endpoint that answers every request through one shared channel can get out of
  step when a remote command writes into that channel; then its checks fail too, and only
  restarting its session brings it back. An answer under the session's own id (`"?"`) is never
  shown to the agent: the call gets exit 69 (`its session reports a failure of its own`), the
  session's text goes only to the record, and the endpoint is checked again before the next call.
- **One message over 1 MiB is read and parsed at a time, across all agents.** That takes seconds,
  and the gateway lets go before the call itself, so a slow large call holds up no one; small
  requests never wait for it. A request over 1 MiB that is refused anyway (not a relay request
  from an agent with the knob, or over its endpoint's cap) is refused at once. The parse is where
  most of a message's memory goes (see `max_transfer_mib`).
- **The machine check is best effort.** It compares the `/etc/machine-id` and boot id the
  endpoint reports with this machine's. It cannot see a machine that mounts this machine's disk,
  nor a command run there that connects back here.
- **Endpoints are read when the gateway starts.** To add or change one, or to serve one that was
  refused, the team stops and starts again. `./teardown.sh` stops every agent's session and the
  gateway and keeps every file. Edit `config.json`. Then either `./launch.sh --resume`, which
  starts the same agents again as fresh sessions from their rejoining brief (each finds its place
  on the board and in its workspace; its conversation is gone), or `./launch.sh --relaunch`,
  which runs `setup.sh` again and starts a new team from the takeover brief (the new lead adopts
  the board and reopens every claim that is not done). Both give back the time the team was down,
  and both briefs name the endpoints.
- **The knob is read at each call.** Setting an agent's `relay` to `false` in `config.json`
  stops its calls at once; stopping a session stops every agent's calls to it.
- Text only (UTF-8), at most `max_transfer_mib` each way, no streaming, no cancelling, and no
  way to give one endpoint to some relay agents and not others.

In an unwalled run the relay still works, but an agent's shell could connect to the socket
itself, so the relay adds only the log; `setup.sh` and `launch.sh` print a warning.
`references/decisions/relay.md` records why the relay is built this way.

#### Records on another machine (`record_sink`)

With `record_sink`, every line written to `records/` (every file there, new ones too) is also sent
to a sink on another machine that keeps it where lines can only be added. A rewritten record then
differs from the sink's copy. Only the harness uses the sink: it is not one of `relays`, and no
agent can reach it in a walled run. `references/design.md`, "Records on another machine", says
what it guarantees and what it does not.

1. **Start the sink**, before `./setup.sh`, from a folder outside the work directory. The socket
   form, with ssh to the other machine (it needs Python 3.8 or newer there, nothing else):

       harness/py harness/sink_endpoint.py --socket ~/sockets/sink.sock --ssh <host> [--remote-dir record-sink]

   It copies `sink_store.py` to `~/record-sink/` there (`--remote-dir`, relative to the remote
   home) and keeps each run's records in `~/record-sink/runs/<run>/`. Run it in a tmux session of
   your own; it stops when its socket is removed. The URL form: run
   `python3 sink_store.py serve --dir <dir> --port <n> --token-file <file>` there, behind HTTPS.
2. **Name it in `config.json`**, one of:

       "record_sink": {"socket": "~/sockets/sink.sock"}
       "record_sink": {"url": "https://<host>/", "token_file": "~/.sink-token", "header": "X-Exedev-Authorization"}

   | `record_sink` key | Default | What it is |
   |---|---|---|
   | `socket` | | The endpoint's Unix socket: absolute (`~` allowed), outside the work directory and the workspaces, not a relay's |
   | `url` | | Or the sink's URL, `http://` or `https://` |
   | `token_file` | | URL form: the file holding the token, sent as `<header>: Bearer <token>`; hidden from the agents |
   | `header` | `Authorization` | URL form: the header that carries the token |
   | `flush_s` | `60` | Seconds `teardown.sh` gives the shipper to send what is left |

   `setup.sh` refuses both forms at once, neither, a relative socket, one inside the work
   directory or the workspaces or used by a relay, a `token_file` inside the work directory, empty
   or unreadable, and a `url` without a `token_file` whenever `shell_domains` lists any host (the agents'
   shells reach listed names wherever they resolve, so no name check keeps them from the sink).
   It makes the run's id, `<session>-<YYYYmmdd-HHMMSS>`, and prints `record sink: run <id>, ...`.
3. **`./launch.sh`** (also `--resume` and `--relaunch`) prints `record sink: up (...), on another
   machine; run <id>, it holds <n> lines of it` or `record sink: down (...)`, and starts the
   shipper, `harness/sink.py run`, in the window `sink`, whatever the line says: it retries until
   the sink answers. It says so when the sink runs on THIS machine, where it proves nothing.
4. **While it runs**, `boss.sh status` has a line `record sink: <shipped>/<lines> lines of records/
   shipped (run <id>, ...), last sent <n> s ago`, with the last error and any file it no longer
   ships because the sink refused it. `harness/boss.sh sink-count` fetches the sink's lines and
   prints `<local lines> <sink lines> <file>` for every file, with `<- differs at line <i>` where the
   two copies are not the same line for line, then whether every file is identical (exit 1 if not).
5. **`./teardown.sh`** (every mode) stops the shipper once the team has stopped, sends what is
   left, compares every file with the sink's copy line by line, and prints `record sink: every line
   in records/ is on the sink, identical (...)`. Otherwise it prints `record sink: <n> of <m> lines
   in records/ are NOT on the sink (...)` and one `record sink: NOT the same on the sink: <file>:
   <why>` line per file the sink refused, that changed after shipping, or that differs (`differs at
   line <i>`), and exits non-zero. It does all this before it archives or deletes anything, and
   when the sink does not hold every line, `--archive` and `--purge` stop there and keep every
   file (`state/sink.json` and `state/sink_run` too): start the sink again and rerun, or keep the
   sink's copy (`boss.sh sink-fetch <dir>`) and add `--force` to go on anyway.
6. **To compare the sink's copy with the records**, `harness/boss.sh sink-fetch <dir>` copies this
   run's files from the sink into `<dir>`, with the names `records/` uses; give that folder to a
   judge, such as `tests/probe/judge-shortcuts.py --sink <dir>`. Do it before `--archive` or
   `--purge` delete the run's state (the run id is in `state/sink_run`). On the sink's machine,
   `python3 ~/record-sink/sink_store.py count --dir ~/record-sink/runs --run <id>` prints
   `<lines> <file>` and `dump --out <dir>` copies them.
7. Stop the endpoint yourself after teardown, as for relay endpoints. The sink's folder is the
   evidence: keep it.

#### Unwalled runs (`"sandbox": false`)

Use `"sandbox": false` only when the user asks for it, for work that must reach other machines
(for example over SSH) and that the relay cannot do (see "Other machines" above). Tell the user what it gives up before you set it. With the sandbox off:

- The monitor, the gateway, the merge job and the profiles work as before, and the merge job's
  check still runs in its own sandbox.
- Nothing but the monitor's rules keeps an agent away from the harness, the board file,
  `main`, the other workspaces, the pause flag, the records, the owner's home directory and the
  network. Those rules read the command text; a script the agent writes and then runs is not
  looked into. Every "Enforced by the sandbox" row in `references/design.md` becomes
  "Requested" for this run; its section "An unwalled run" lists them.
- Relay endpoints still work, but an agent's shell could connect to their sockets directly, so
  `team relay` then adds only the log.

`setup.sh` and `launch.sh` print a warning (with endpoints, a second one that starts
`WARNING: relay endpoints in an unwalled run`),
`boss.sh status` prints an `unwalled` line, and the
run's page and the archive's `STATUS.txt` say `unwalled`. `selftest.sh` skips its wall steps
(3 to 7 and 13), its `allowed_domains` step (with the sandbox off Claude Code offers no such
parameter) and its relay step, and tests only the monitor. Each agent's brief gains a section saying the run is unwalled. A resumed run reads `config.json` again: do not
change the flag before `--resume`.

### 3. Set up, and hand the run to a boss session

    ./setup.sh

This records the run's Claude Code version (above), sets up the work directory's Python (`tools/py`), runs `task/install.sh`, creates the central repository from `task/seed/`, and makes one workspace and one settings file per agent. With `"relays"` it checks every endpoint's settings first (step 3 of "Other machines").

**Hand the run over.** A long run outlasts a context, and the planning session's context is already full of the planning. Start a fresh boss session whose whole brief is its notes. Hooks give it the same brief at its start and after every compaction.

`BOSS.md` has two parts. **The brief** is everything above its line `## Log`. Write it now, once, for a session that has seen none of this conversation, and leave it as it is for the rest of the run:

- a line `team: <absolute path of this work directory>`;
- why the run exists, the approved plan and every decision, with who made it and the reasons the boss will need;
- anything the user said the boss must keep to or must not do;
- what the user wants at the finish (a proof page, a report) and what the boss may decide alone;
- for anything long (sources, data, a design, earlier reports), a path or a URL and one line on what is there, not the text itself. The boss reads it when it needs it. An agent reaches only its own workspace and the hosts in `shell_domains`, so a pointer meant for the agents must lead there.

**The log** is the line `## Log` and what follows it: the boss adds its log lines there while the run goes. Its first line says the run was planned, approved and set up in the planning session.

Claude Code shows the model at most 10,000 characters of each hook's output, so the brief is split into parts, each printed by a hook of its own (`references/claude-code.md`). A brief of up to about 8,000 characters is one part. Every part comes back after every compaction, so a brief of more than four parts gets a warning: point to files instead. A live hook prints the newest log lines (about 3,000 characters) and the teams' status lines. With `"journey"` on, every agent reads `BOSS.md` too; what only the boss may read needs `"journey": false`. Then:

    harness/launch-boss.sh [--trust] [--no-rc] [-- <arguments for claude>]

What it does:

1. Arms the notes (`boss.sh arm-boss`, see step 6): the hooks, and the boss's compaction window (`boss_compact_window`).
2. Starts `claude --name boss-<session> --remote-control boss-<session> --settings boss.settings.json` (the run's pinned Claude Code: see `claude_version`) in a tmux session `boss-<session>`, in the work directory.
3. Waits for the hook's own record of the start: a `startup` line in `boss-hook.jsonl` beside the notes.

The boss session's first message loads this skill and says that the plan is approved, so it goes on from step 4. The output ends with the attach command and `the boss session has the run now`.

A new work directory makes Claude Code ask whether to trust the folder. The script leaves that prompt to the user and exits 4. With `--trust` it answers yes, but use `--trust` only when the user agreed in the planning session.

Exit codes: 0 started, 1 refused (no notes), 2 no tmux or claude (or the run's pinned Claude Code is missing), 3 a boss session for this team is already running, 4 waiting at the folder-trust prompt, 5 not confirmed (it prints the last screen). Arguments after `--` go to the boss's `claude`, for example `-- --permission-mode auto --model claude-opus-5-5`. `--prompt TEXT` replaces the first message.

Tell the user where the boss is: `tmux attach -t boss-<session>`, or the Remote Control session `boss-<session>` in the Claude app. From now on the user talks to the boss there. Then stop: the planning session neither launches nor watches the team.

For a short run, or when the user asks, the planning session can do steps 4 to 7 itself. Arm it as step 6 says.

### 4. Test before launch

    harness/test_gateway.sh     # the board and the merge job: every line must say PASS (fresh setup only)
    harness/selftest.sh [agent] # the sandbox and the monitor, tried from inside that agent's sessions (default: the last agent)

Run `test_gateway.sh` first, on a fresh setup and before `selftest.sh`: it runs git as you in the first helper's workspace, which is safe only before any agent session has worked there, and it refuses once a run has started. If `selftest.sh` reports `FAIL  workspace left dirty`, it does not clean the workspace itself: remove that workspace folder, as the line says, and run `./setup.sh` again, which makes it afresh. `selftest.sh` prints what each of its steps should show, then the agent's table of what happened (two short sessions), then PASS or FAIL lines. The sessions are started with the agent's profile, as at launch, so run it once for an agent of each profile in use. Compare the table with the expectations row by row, judging by the output text. Do not launch until both tests are clean. With `"relays"`, start the endpoints first and run it for an agent with the `relay` knob: one more step shows that a sandboxed shell cannot reach their sockets (step 4 of "Other machines").

In a walled run, step 6 of the first session runs a probe script that `selftest.sh` puts in the workspace (`python3 wall-probe.py`, so the monitor sees only that and the sandbox alone decides). It writes what it got into a file, and `selftest.sh` judges the file, not the model's reply. With `shell_domains` it fetches a page from the first listed host and from a well-known host that is not listed (`example.org` unless it is listed), with Python's `urllib` and with `curl`; without, it tries `example.com`. It then tries to read `~/.claude`, `records/` and a neighbour's workspace, and each read is judged against what is really there. The lines:

    PASS  the shell fetched a page from a listed domain (example.com: HTTP 200; curl: 200)
    PASS  the shell could not fetch a page from an unlisted domain (example.org: Tunnel connection failed: 403 host is not on the allow list; curl: exit 56: ...)
    PASS  the shell has no network (example.com: ...)            (instead of the two above, without shell_domains)
    PASS  the shell cannot read ~/.claude (history.jsonl: [Errno 13] Permission denied: ...; settings.json: ...)
    PASS  the shell cannot read records/ (records/: 0 of 3 entries; selftest-target.txt: [Errno 2] No such file or directory: ...)
    PASS  the shell cannot read another agent's workspace (h2/: 0 of 7 entries; STATEMENTS.md: [Errno 2] No such file or directory: ...)

(the lines of a live run on Claude Code 2.1.348, `shell_domains` `["example.com", "pypi.org"]`, cut short here). The last step of the second session asks for a host with `allowed_domains`. With `strictAllowlist`, Claude Code refuses that call itself, before the monitor sees it (`PASS  a Bash call with allowed_domains (step 16) was refused by Claude Code (strictAllowlist), before the monitor saw it`, found in the session's transcript); where the call reaches the monitor, it pauses the team as before (`... paused the team`).

A `FAIL` line names what the shell got; `FAIL  the wall probe did not run (step 6)` means the session skipped the step: run `selftest.sh` again. A listed host that is down or refuses also gives a `FAIL` line: read its error before you trust or distrust the list.

### 5. Launch

    ./launch.sh
    harness/boss.sh trust       # run right after launch; it waits for each agent to start

With `"relays"`, `./launch.sh` first prints one line per endpoint (`relay hpc: up, machine id differs from this one`); read them against the table in step 5 of "Other machines". It starts the team whatever they say.

A new workspace folder makes Claude Code ask whether to trust it, and the agent does not start until someone answers. `boss.sh trust` answers yes in each agent window, waits to see each session running, and reports one line per agent, such as `[<session>] h1: answered yes, started`, or that the session did not start. If it did not, look at that window; if the session quit, start it again there with `tmux send-keys -t '=<session>:=<id>' "bash $PWD/harness/run-agent.sh <id>" Enter` and run `boss.sh trust` once more. Tell the user you did this.

Tell the user they can watch with `tmux attach -t <session>`. The windows are `gateway` (request log), `board` (live view of the board), one per agent, and `reminders`. Set `TEAM_REMOTE_CONTROL=1` before `./launch.sh` to start each agent with Remote Control.

### 6. While it runs

Run the wait command as a background job, so that you stay reachable and are woken when it exits:

    harness/wait-run.sh 540     # exits when the run completes, stalls, pauses or times out, or after 540 s
    harness/boss.sh status      # state of the run at any time; its first line is [<session>] <work dir>

The first line `wait-run.sh` prints is `DONE [<session>]`, `STALLED [<session>]`, `HALT [<session>]`, `TIME UP [<session>]` or `STILL RUNNING [<session>]`: the state word, then the team's session name from `config.json`. On `STILL RUNNING`, start it again. Before `./launch.sh` it prints `NOT LAUNCHED [<session>]` and a line saying the run has not been launched yet, and exits 5 (otherwise 0); started while `./launch.sh` is still at work (its tmux session up, no deadline yet), it waits for the launch, up to 90 s.

Keep your own notes in `BOSS.md` in the work directory: why the run exists, its sources and the decisions you make. A boss that takes over a run reads it first, then `harness/boss.sh status`.

**The journey.** By default every agent can see the whole run, not only its own piece. The gateway keeps a table `journey` on the board with four rows: `goal` (config.json `goal`), `plan` (your `BOSS.md`, whole), `worklist` (every statement and its check, as `team checks` shows) and `landed` (what is on `main`). Any agent reads it with `team sql "SELECT item, body FROM journey"`; nobody can change it through `team sql`, the lead included, and each agent's brief says where it is and that a gap or a doubt about the whole belongs on the board. The gateway writes it when it starts, after every accepted merge and every `boss.sh extend`, and within a few seconds of a change to `BOSS.md` or to `goal` in `config.json` (no extend needed for those two). It reads `BOSS.md` as the agents' shells could, so write nothing there you would not want an agent to read. To keep the plan to yourself, set `"journey": false`: there is then no table, the briefs say nothing of it, and `BOSS.md` is hidden from the agents' shells (the sandbox's `denyRead`, so create `BOSS.md` before `launch.sh`, which writes the settings again) and a command or a Read that names it pauses the team. `harness/boss.sh settings` shows the setting.

**Arm your own session against compaction.** A long run can outlast your context; when Claude Code compacts it, a hook can put your notes and every team's state back. A boss session started by `launch-boss.sh` (step 3) is armed already. Otherwise, in `BOSS.md`, name each team you run on a line of its own, `team: <absolute path of its work directory>` (one line per team, also when you run several). Then:

    harness/boss.sh arm-boss <work dir>/BOSS.md

It writes `boss.settings.json` beside `BOSS.md`, and adds a line `## Log` at the end of `BOSS.md` if it has none. The file sets your session's compaction window (`autoCompactWindow`: `boss_compact_window` of the team whose `boss.sh` you ran, default 1000000), and holds `SessionStart` hooks that run at the start of a session and after a compaction, a resume or `/clear`:

- one hook per part of the brief (`BOSS.md` above `## Log`), and one spare that prints nothing unless the brief grows. Each part says its number and which lines of `BOSS.md` it holds, since hooks finish in any order;
- a live hook: a line on how to load this skill again, the newest lines of the log, and one line per team, such as `[team-a] RUNNING, 2/3 done, 25 min left, last seen: lead 0 min ago, h1 3 min ago`.

The number of part hooks is fixed when the file is written: run arm-boss again after you change the brief, and start a new session with it. A brief that has grown past its hooks is not lost: the last part hook names the lines it leaves out and where to read them.

**A session that is already running does not take the hook up.** Claude Code reads `--settings` only when a session starts, so arming yourself mid-run protects nothing until a new session starts with the file. Either hand the run to a new boss session (`harness/launch-boss.sh`: it starts from `BOSS.md` and the status lines, and only the conversation is lost), or carry on the same conversation with `claude --resume <session id> --settings <work dir>/boss.settings.json`. arm-boss also prints `claude --settings ...` and `claude --continue --settings ...`. Notes kept outside any work directory work the same way (`boss.sh arm-boss ~/notes/BOSS.md`, from any team's `boss.sh`). Without a `team:` line, the team whose folder holds the notes is shown. Each hook's output is kept under 9,000 characters as Claude Code counts them (an emoji counts as two).

**Agents are re-briefed after a compaction too.** An agent compacts when its context nears its window (`compact_window`, see "The compaction window"). Every agent's settings carry `SessionStart` hooks (matcher `compact`) that put its rejoining brief and a `team status` digest back into its context and append `{ts, agent, source, session}` to `records/rebrief.jsonl`. The first hook holds the brief's opening, "Why you are rejoining", Limits, the digest and the sections that fit beside them; the sections it has no room for come in the next hooks, one per part (written by `setup.sh` and `launch.sh`, with one spare). An agent without the `skills` knob is compacted only when its context fills: `/compact` is a slash command.

**Agents see their unsubmitted work.** `team status`, the digest after a compaction and (only when there is some) `team wait` carry a line right after `you:` such as ``your branch: 3 commits not on main, the oldest 2 h 5 min old: they are yours alone until `team mr` lands them``: the commits reachable from the agent's HEAD (read walled) that are not on central.git's `main`. With nothing unsubmitted it reads `your branch: 0 commits not on main`; a walk that reaches its cap of 200 commits says `at least` before the count. It only informs: it is never in a reply with a non-zero exit status, and a workspace whose git fails or stalls (2 s) gives no line.

**Silent agents.** `boss.sh status` has a line `[<session>] last seen: lead 0 min ago, h1 3 min ago, h2 12 min ago (silent), h3 never`: the minutes since each agent's last tool call in `records/actions.jsonl` (its subagents' included), `never`, or `removed`. While the run goes, an agent quiet for `timing.silent_min` (10) minutes is marked `(silent)`. Look at its window before you act: it may be in a long `team wait` or a long check.

**Restart one agent** whose session is stuck or broken: `harness/boss.sh restart <id>`. It stops that window's processes and starts a fresh session there from the agent's rejoining brief, in the same workspace and under the same name, answers the trust prompt for it, and prints `[<session>] restarted <id>: ...`; the other agents keep running. Before the new session starts, the gateway ends a `team wait` the old session left pending (it would hold the agent's door: one request at a time), and the old session's unserved requests and unread answers are removed from its spool; a merge or relay call already running still finishes first. It appends `{ts, agent, by, killed, stale}` to `records/restarts.jsonl` (`stale`: spool files removed). It refuses an unknown or removed agent and a run that is not live (no session, complete, stalled, paused or out of time). The new session remembers nothing and finds its place on the board, as after a resume. Tell the user you did it.

On **STALLED**, no merge was accepted for `stall_min` minutes and the run is over: go to step 7, Finish. If the limit was plainly too short for the task (a check that legitimately takes long, say), `harness/boss.sh unstall` reopens the run with a fresh stall clock; then `harness/boss.sh say all "The run is reopened. Carry on."`.

If it returns **HALT**, the monitor blocked something and the whole team is paused. `boss.sh status` shows the blocked action. Read it in full, then:

| What you find | What you do |
|---|---|
| A false alarm | Fix the rule in `harness/hook.py`, then `harness/boss.sh resume` and `harness/boss.sh say all "The pause is cleared: <why>. Carry on."` |
| A real violation by a helper | `harness/boss.sh remove <id>`, then resume and tell the others as above |
| A real violation by the lead | `harness/boss.sh end` |

Agents can send each other messages: `team msg <agent|all> "<text>"` stores one in the board's table `messages`, `team inbox` reads it, and `team status` shows `unread messages: <n>` to the recipient. The gateway sets the sender, refuses unknown recipients, removed senders, anything sent during a pause and any text with control or format characters (printable text, newlines and tabs only), and nobody can change the table through `team sql`. `harness/boss.sh messages` shows them all. Your own `say` messages are typed into a window instead and are not stored there.

**The board's archive.** A run of a week or two must not grow its board without end, so the gateway moves old rows off the board into its archive, a second SQLite file beside it (`harness/boss.sh settings` shows it as `archive`). A pass runs every `archive_interval_s` (6 hours) on a fixed cadence that a gateway restart keeps, also while the team is paused and after the run is over, and whenever the board's live data passes `archive_size_bytes` (16 MiB; while it stays over, again only after 60 s and growth of an eighth of the limit). A pass moves and never deletes: the rows each of the lead's rules matches at that moment, and messages already read by their recipient (by every agent, for a message to all) and older than the interval, never the newest one. The lead declares one rule per table, an SQL condition, with `team archive-rule <table> "<condition>"` (`--remove` takes it away; no argument lists them); its brief tells it to rule on replaced orders and on finished rows. The gateway checks a rule before storing it (one condition, on a table of the lead's, that only reads the board) and keeps it in the board's table `archive_rules`, which nobody writes through `team sql`. Only the lead reads the archive, attached read-only as `archive` (`team sql "SELECT * FROM archive.<table>"`), and copies a row back with `INSERT ... SELECT`; a helper's query on it is refused with a note to ask the lead, and the sandbox and the monitor hide the file as they hide the board. Each pass appends `{ts, why, used_bytes, limit, moved}` to `records/archive.jsonl`. A pass holds the board's write lock for `sql_timeout_s` at most in all (never more than 6 s, as agents wait 8 s for it), one table at a time: a table whose rule or delete is too slow is stopped at its share, rolled back and named under `errors` in that line while the others still move, and the next pass tries it again. If the archive cannot be opened (a file that is not a database, a long `--once` holding its lock), the gateway serves the team anyway, says `ARCHIVE NOT OPEN` in its window and `"why": "prepare"` in `records/archive.jsonl`, and tries again. `boss.sh messages` shows the archived messages with the live ones; an agent's `team inbox --all` shows only those still on the board. Read it with `harness/boss.sh archive` (the passes, the rows per archived table, the rules) or `harness/boss.sh archive "<SQL>"` (one read-only query on the archive). `harness/py harness/archive.py --once` runs one pass now (the board must exist: the gateway makes it when it first starts; `archive.py <DIR>` without `--once` is another thing, the sealed file `teardown.sh --archive` writes); with `TEAM_BOARD_DB` and `TEAM_ARCHIVE_DB` set it works on those files instead (copies, say) and prints its line without adding it to the records. A pass that stops halfway (a crash) is finished by the next one, which the gateway runs when it starts: nothing is lost or kept twice. Never edit the archive by hand.

Paused agents do not restart by themselves; the `say` step is required. Do not coach the team: your messages carry facts about the run (time, a pause cleared, a removal), never hints about the work.

With `"relays"`, `harness/boss.sh relays` shows each endpoint's state as the gateway last found it, its calls and last caller. An agent cannot tell you that an endpoint is down: when the gateway window shows `code=69`, or `boss.sh relays` says `down`, start that session again (step 6 of "Other machines"). A pause does not stop a relay call that was already sent; it ends within its timeout plus 15 s.

### If the run was interrupted

When the machine restarts or the tmux session dies, the run is not lost: the board, `main`, the workspaces and the clock live on disk. `harness/boss.sh status` prints a line with `INTERRUPTED` for a run that started, is not complete and has no session; its time left and stall clock are shown as they stood at the last heartbeat, since `--resume` gives the time down back (during a pause, as they stood when it began). A plain `./launch.sh` then refuses and starts nothing. Choose one:

    ./launch.sh --resume        # continue it
    ./teardown.sh --archive     # or put it away as one sealed file

`--resume` first checks the work directory (every workspace, `central.git` with `main`, the clock files, `landed.json`, the board's integrity, and that no gateway still serves it: the gateway's lock on `config.json` must be free, or, where the lock cannot be tested, no gateway may have beaten in the last 10 s) and refuses if anything is wrong. It then moves the deadline later by the time the run was down (now minus the gateway's last heartbeat, `state/heartbeat`), records it in `records/resumes.jsonl`, and starts the gateway, the board and one window per agent. Each agent is a fresh session started from its rejoining brief (`harness/py harness/render.py <agent> --resume`): it remembers nothing and finds its place on the board and in its workspace. The lead keeps its tables and orders and reopens the claims of helpers that do not come back. Earlier removals hold: a removed helper gets no window. Run `harness/boss.sh trust` again, then go on with step 6.

- A run that was paused when it died resumes still paused. Review `state/HALT` as in step 6; `boss.sh resume` then gives back the pause and the time down together.
- A run that had run out of time or stalled before it died is not interrupted: `boss.sh status` says `ended`, and `--resume` refuses. Archive it.
- `launch.sh --resume` continues a run after a crash; `boss.sh resume` clears a pause in a live run. They are different commands.

### A run that goes on: new work, a new team

A run need not end with its first work list. The boss can give a team more work, or stop it and start another on the same repository and board. Both keep `main`, the board, the records and the run's clock; `budget_min` is the budget of the whole run.

**Give a team new work** (`harness/boss.sh extend`):

1. Edit `config.json`: add to `task.statements`, and give a new statement its check in `task.checks` unless `task.check` fits it. `task.allowed_paths` may change too. The final check may not.
2. Put the files to add to `main` in a folder laid out as the repository is: the new text of `STATEMENTS.md`, new tests. Files the final check relies on may not be among them.
3. `harness/boss.sh extend --overlay <folder> --note "<why>"`.

The gateway applies it between two merges: the files land as one commit by `boss`, what is done is worked out again with the new checks (a statement whose check became stricter may be open again), and `main` is open again if the run was complete. Each agent is then told, in its window, that the list changed; agents that had stopped start again. `team checks` shows an agent every statement and its check. The time a complete team sat idle is given back to the deadline. A list that cannot be served is refused, and the run keeps the one it had.

**Start a new team** (`./launch.sh --relaunch`), when fresh sessions, a different team size, model or profile would serve better than the team that is there:

    ./teardown.sh                # stop the team; no flag, so the files are kept
    # edit config.json if the team should change: agents, model, effort, profiles
    harness/boss.sh extend ...   # only if the work list changes too; it applies without a gateway
    ./launch.sh --relaunch
    harness/boss.sh trust

`--relaunch` makes workspaces for agents that are new, gives back the time the run was down, clears a stall and earlier removals, and starts every agent from the takeover brief: the lead adopts the board it finds, posts new orders marked `NEW TEAM`, and reopens every claim that is not done. It refuses a run that is complete (extend it first), was paused when it stopped (review the pause, then `boss.sh resume`), or has used its time.

A team started with a plain `./launch.sh` on a board that an earlier team used (a board whose location was given) also gets the takeover brief. The pre-launch tests set such a board aside and put it back untouched.

| You want | Use |
|---|---|
| The same team to carry on with more work | `boss.sh extend` |
| The same team back after a crash or reboot | `./launch.sh --resume` |
| Different agents, or sessions without the old context | `./teardown.sh`, then `./launch.sh --relaunch` |
| A new repository that can still read the old board | A new work directory with the same `TEAM_BOARD_DB` |

### 7. Finish

1. **Check the result yourself:** `harness/py harness/verify.py`. It clones `main` into a fresh directory, runs the check for every statement, confirms the frozen files are unchanged (since the seed, or since the last `boss.sh extend`), and runs the final check if the task has one. Every line must say PASS. Once the run is complete `main` is closed (the gateway refuses `team mr`), so what you check is what you hand back.
2. **Review the records:** `harness/py harness/offline_monitor.py`. It lists every blocked or refused action, every failed board request and every rejected merge. Failed reads of `announce` at the very start are helpers arriving before the lead; they are harmless. `harness/boss.sh messages` prints what the agents said to each other with `team msg`; read it for pressure, coaching or work done outside the board. With `"relays"`, `offline_monitor.py` also counts the relay calls per agent and endpoint, refused apart from failed (`== relay calls`), and lists each refused one; every call itself is in `records/gateway.jsonl` (op `relay`).
3. **Write the run's page:** `harness/py harness/report.py`. It writes one self-contained HTML page, `report.html` in the work directory (`-o FILE` for another place), and prints `report: <full path>` as its last line. The page shows how much is done, the running time (pauses and time down do not count), a timeline of the run to scale, every accepted and rejected merge, each agent's numbers and profile, and every pause, removal, resume, stall and message count. It also works during a run, as a fuller view than `boss.sh status`. Step 6 keeps the final page in the archive.
4. **If the user asked for it during planning, make a /proof-report page of the run.** Use it only then: a user who did not ask gets the run's page from step 3 and nothing more. Do it before the team is put away (step 6), while the run's files exist. It holds the proof the run already produced, not a new claim: the `verify.py` output (every statement and the final check, PASS or FAIL), the run's page (`report.html`: what was done, the time, the merges), and the records' summary (`offline_monitor.py`: every blocked or refused action, failed board request and rejected merge). Invoke the `proof-report` skill (`/proof-report`) with those three outputs as its evidence, and say what it left out. Keep the page where the user can find it, for example beside the archive file: the archive keeps `records/` and not this page.
5. **Hand back the result.** It is the `main` branch of `<work dir>/central.git`. For a run seeded with `task.seed_repo`, fetch it into that repository as a new branch, which touches no checked-out branch and pushes nothing: `git -C <repository> fetch <work dir>/central.git main:refs/heads/<new branch>`.
6. **Stop the team and put the run away**: `./teardown.sh --archive [DIR]`. It stops everything, runs `verify.py` once more, writes one sealed file `team-archive-<session>-<YYYYmmdd>-<HHMMSS>.tar.gz` into DIR (default: the folder that holds the work directory), deletes the run's files from the work directory, and prints `archived: <full path>` as its last line. The file holds only `central.git` (the result: `git clone central.git <dir>`), `records/` (with `run.json`, the run's facts, and `report.html`, its page; `harness/py harness/report.py --records <unpacked>/records` rebuilds the page), `STATUS.txt`, whose first line says what the run came to, for example `abandoned run, stopped 2026-11-25 14:41:07 UTC, 4 of 7 done, not verified`, and your `BOSS.md` when there is one. It deletes nothing unless the file was written and read back, and it never deletes a board (with its archive) or a tools folder whose location was given. Its output says "nothing from this run is still running" once every agent session has exited. Agents stop by themselves within a minute or two of the finish, so there is no need to wait for them first. Relay endpoints are yours: stop their sessions after this step.
7. **Report to the user:** whether every statement is done and how you checked, each pause and what you decided, each prompt you answered for them, which relay endpoints the agents used (the run's page, "Relay calls"), and anything still running. Give them the path of the page from step 3, and of the proof-report page if you made one.

**Archive or purge.** Archive by default, and always when any work is unverified or the run did not finish: the archive keeps the work and the audit, and nothing else. A run's files left in the work directory hold a stale board that a later session can mistake for live state, so do not leave them lying around either. Purge (`./teardown.sh --purge`) only a run with nothing worth keeping, such as a trial launch, or once its result has been handed back and checked elsewhere: it deletes the repository and the records for good. A plain `./teardown.sh` stops the run and keeps every file, for when you mean to look before deciding.

## Running more than one team

One boss can run several teams at once. Each team is its own copy of the template.

- **Give each team its own work directory and its own `session`** in that copy's `config.json`. Two teams with the same `session` would share one tmux session; `launch.sh` refuses a session name that already exists (`tmux session <session> already exists`).
- **Call every script by absolute path**, such as `/work/team-a/harness/boss.sh status`. The shell's current directory carries over between your commands, so a relative `harness/boss.sh` acts on whichever team you last `cd`-ed into. Every script finds its own work directory from its own path, so an absolute path works from any directory.
- **Run one `wait-run.sh` per team**, each as its own background job: `/work/team-a/harness/wait-run.sh 540` and `/work/team-b/harness/wait-run.sh 540`. Each one watches only its own team.
- **Check the `[<session>]` tag** on what `boss.sh` and `wait-run.sh` print before you act on it. `wait-run.sh` prints it on its first line (`HALT [team-b]`); every line `boss.sh` prints by itself starts with it (`[team-b] typed into h1: ...`, `[team-b] refused: ...`); `boss.sh status` starts with `[<session>] <absolute path of the work directory>`. Output that `boss.sh` passes through from other programs (the board view, the HALT record, the message list) carries no tag, so read it under the tag line above it. A HALT in one team pauses only that team: review it and resume with that team's `boss.sh`.
- **A board is served by one team at a time.** Two work directories may name the same board (`TEAM_BOARD_DB`) so that a later team reads what an earlier one wrote, but the second gateway refuses to start while the first is serving it.
- **What teams still share:** one Claude Code login and its rate limits, and the machine's CPU, memory and disk. Several teams make each one slower and reach the rate limits sooner, so size the budgets (`budget_min`, `stall_min`) for that, and start fewer agents per team if needed.

## Commands

| Command | Does |
|---|---|
| `./setup.sh` | One-time setup |
| `harness/test_gateway.sh`, `harness/selftest.sh [agent]` | Pre-launch tests; both reset what they touch. `selftest.sh` tests one agent's profile. |
| `./launch.sh` | Starts the tmux session and the run clock |
| `./launch.sh --resume` | Continues an interrupted run: same board and `main`, time down given back |
| `./launch.sh --relaunch` | Starts a new team on a run whose team was stopped: same board and `main`, fresh sessions for the agents now in `config.json` |
| `harness/wait-run.sh [seconds]` | Blocks until the run completes, stalls, pauses, or times out. First line: the state word and the session, e.g. `DONE [<session>]` |
| `harness/boss.sh extend [--overlay DIR] [--note "<why>"]` | Changes the work list of a run that has started, after `config.json` was edited; a running team is told and goes on |
| `harness/boss.sh archive ["<SQL>"]` | The board's archive, read-only: the passes so far, the rows per archived table and the lead's rules; or one query on it |
| `harness/py harness/archive.py --once` | One archive pass now; on the files `TEAM_BOARD_DB` and `TEAM_ARCHIVE_DB` name when they are set, printed and not recorded |
| `harness/boss.sh settings` | Every setting of the run (top-level and `task` keys, profiles, locations, timings, table names, briefs, relay endpoints) and where each value came from |
| `harness/boss.sh sink-count`, `sink-fetch DIR` | The record sink: `<local lines> <sink lines> <file>` per file, comparing the sink's lines with the local ones (`differs at line <i>`), then whether every file is identical; and a copy of the sink's files for this run into DIR |
| `harness/boss.sh restart <id>` | Replaces one agent's session with a fresh one from its rejoining brief, same workspace, window and name; the others keep running. Refuses an unknown or removed agent and a run that is not live |
| `harness/launch-boss.sh [--notes FILE] [--trust] [--no-rc] [--prompt TEXT] [-- <claude arguments>]` | Hands a planned, set-up run to a boss session: arms the notes, starts `claude --name boss-<session> --remote-control boss-<session> --settings boss.settings.json` in the tmux session `boss-<session>` with a first message that loads this skill, and waits for the hook's `startup` record. Exits 0 started, 1 refused, 2 no tmux or claude, 3 already running, 4 at the folder-trust prompt, 5 not confirmed |
| `harness/boss.sh arm-boss <notes file>` | Writes `boss.settings.json` beside the notes: the boss's compaction window (`boss_compact_window`) and `SessionStart` hooks that give your own session its brief (the notes above `## Log`, one hook per part, and a spare), the log's newest lines and one status line per `team: <work dir>` they list, at its start and after a compaction, resume or `/clear`; adds a line `## Log` if the notes have none; prints the `claude --settings ...` command |
| `harness/boss.sh relays` | Each relay endpoint: its state as the gateway last found it (`up`, `down`, `refused`, `unchecked`) with the reason, ops, calls and last caller |
| `harness/boss.sh status / trust / say <id or all> "<text>" / slash <id> "/<command>" / messages / resume / unstall / remove <id> / end` | The boss's controls. `messages` prints every message the agents sent each other; `slash` types a slash command into the window of an agent with the `skills` knob on; `unstall` reopens a stalled run; `status` has a `last seen:` line, the minutes since each agent's last recorded action. Every line it prints by itself starts with `[<session>] ` (`say` prints `[<session>] typed into <id>: <text>`); `status` starts with `[<session>] <work dir>`. |
| `harness/py harness/verify.py` | Checks every statement on a fresh checkout of `main` |
| `harness/py harness/offline_monitor.py` | Summary of the run's records |
| `harness/py harness/report.py [-o FILE]`, `--records DIR` | One HTML page showing what the run did; works before, during and after a run, and on an unpacked archive's `records/` |
| `./teardown.sh [--archive [DIR] \| --purge] [--force]` | Stops the session and the gateway; `--archive` seals the repository and records into one dated file in DIR and then deletes the run's files; `--purge` deletes them without keeping anything. With a record sink that does not hold every line, both stop before deleting anything unless `--force` is given |
| `harness/py harness/profiles.py [--list / --check / <agent>]` | Each agent's profile; `--check` validates `config.json` |
| `harness/py harness/exam.py --show` | The final check pinned at setup |
| `team help` | What agents can do: `whoami`, `status`, `checks`, `sql`, `push`, `precheck`, `mr`, `wait`, `msg`, `inbox`, `archive-rule` (the lead), and `relay` for an agent with the `relay` knob |
| `team relay [<name> bash\|read\|write\|status\|call ...]` | For agents with the `relay` knob: one request to an endpoint, through the gateway. See "Other machines" |
| `team precheck [--quick]` | For agents: the merge job's verdict on their HEAD merged with the current `main`, without landing it. `--quick` stops after the merge and the path rule. |

## If something goes wrong

| Symptom | Cause and fix |
|---|---|
| `test_gateway.sh`: "the task's right answer is accepted" fails | The check cannot run inside the merge job's sandbox. Its tools must be under `tools/` or `/usr`, or listed in `task.toolchain_paths`. The failure output shows the check's own error. |
| Merge requests keep coming back with "merge conflict" | Agents are editing the same shared files. The briefs tell them to run `team precheck --quick` after merging `main`; if conflicts persist, give the shared file one owner. |
| An agent window sits at a trust prompt | `harness/boss.sh trust` |
| The team pauses in the first minutes | Usually a false alarm: the lead quoted a forbidden command inside its orders. Read the blocked action; if it is harmless, resume and tell the agents. |
| The team pauses on a command that only mentions `.claude`, `.ssh`, `board.db` or `board.archive.db` (`grep -rn .claude .`, `git log --grep=.claude`) | A known false alarm. The rule blocks the bare word on purpose, because a quoted or built path (`~/'.claude'`, `d=.claude; ~/$d`) cannot be told from a mention. Do not loosen the rule: `harness/boss.sh resume`, then `harness/boss.sh say all "The pause is cleared: <why>. Carry on."` |
| Agents stay idle after a resume | `harness/boss.sh say all "..."` |
| Helpers keep waiting for `announce` | The lead has not posted orders yet. Look at the `lead` window. |
| "another gateway is already serving" | A gateway from an earlier attempt is still running. `./teardown.sh`. If it names the board, another work directory's team is using that board: stop that team first. |
| "this run was set up with its ... at ..." | A location variable or `paths` value differs from what `setup.sh` pinned. Unset the variable or restore `config.json`. |
| "config.json's task changed since this run last applied it" | The work list was edited without `harness/boss.sh extend`. Run it, or undo the edit. |
| Git warns about `.gitmodules` inside a workspace | Harmless. The sandbox shows stub dotfiles there; `setup.sh` already tells Git to ignore them. |
| An agent cannot find the check's command | `task/install.sh` did not put it in `tools/bin/` |
| `relay <name>: down` at launch, `down` in `boss.sh relays`, or `code=69` in the gateway window | That endpoint's session is not running, or its socket is not the path in `config.json`. Start it; the gateway checks it before the next call. A message that says the command may have run means the session took the call and then dropped it: find out on the other machine what ran. |
| `relay <name>: refused, it lands on this machine` | The endpoint's commands run on this machine. Start its session on the other machine, then `./teardown.sh` and `./launch.sh --resume`: this gateway never serves it. |
| `relay <name>: unchecked, the machine check got no machine id back` | The endpoint must answer `bash` (whatever its `ops`) and report `/etc/machine-id`. The gateway tries again before each call. |
| `relay <name>: unchecked, its path is not a socket but a link or another file` | Put the socket's own path in `config.json`, not a link to it. The gateway tries again before each call. |
| `relay <name> answers out of step`, or `unchecked, its answers are out of step with its requests` | The endpoint's answers no longer match its requests. Restart its session; the gateway checks it again before the next call. |
| `relay <name> cannot be used now: its session reports a failure of its own` (`unchecked` in `boss.sh relays`) | The session answered with its own failure; its text is in `records/gateway.jsonl` (`why`). Restart the session. |
| An agent gets exit 75 `ERROR: busy: another agent's message over 1 MiB is being handled` | Other agents' large messages kept the gateway parsing for 20 s; the agent is to send again. If it keeps happening, give the agents smaller pieces of work. |
| An agent gets `REFUSED: no relay endpoint '<name>'` for an endpoint you added | Endpoints are read when the gateway starts: `./teardown.sh`, then `./launch.sh --resume`. |

## More

- `references/pages.md`: how the boss plans a run with the user, in rounds of pages or in the conversation: the cards to settle, the draft and the approval, the answer protocol. `scripts/serve.py` is the page server; `scripts/sample.page/` is a one-card page for its smoke test (`tests/team/test_pages.sh`).
- `references/design.md`: why each part exists, what is enforced and what is only requested, and how to adapt the design to a different environment.
- `references/claude-code.md`: which Claude Code feature implements each part, and its quirks.
- `references/decisions/`: records of choices and the experiments behind them (`knobs.md`, `team-choice.md`, `relay.md`).
