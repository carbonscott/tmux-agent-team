# How the template uses Claude Code

Which feature implements each part, and the quirks met on Claude Code 2.1.323 on Linux.
Check flags and settings against your own version.

| Part | Implementation | File |
|---|---|---|
| Separate sessions | One `claude` process per tmux window, started with the brief as its first message | `harness/run-agent.sh`, `launch.sh` |
| Profiles | `--tools` gets the list the profile's knobs grant (`Bash,Edit,Read,Write,Glob,Grep`, then `WebSearch,WebFetch` for `web`, `Agent` for `subagents`, `Skill` for `skills`); without `skills` the session also gets `--disable-slash-commands`. `shell_net` changes no flag; only the monitor treats it differently, so `remote` gets the same flags as `open`. `relay` changes no flag either: it only tells the gateway to carry `team relay` requests. `--strict-mcp-config` with no server keeps connectors off in every profile (a plugin's tools may still be offered; the monitor refuses them). The default, `sealed`, is `--tools Bash,Edit,Read,Write,Glob,Grep`: no web access, subagents, Claude Code's own cross-session messaging or connectors. Messages between agents go through the gateway instead (`team msg`) | `harness/profiles.py`, `harness/run-agent.sh` |
| Walls | The shell sandbox, per agent: `denyRead` on the harness, records, state, task files, other workspaces and the rest of the home directory (every entry of `~/.claude` but `shell-snapshots/`, every dot-entry of `~` but a short list); `network.allowedDomains` is `config.json` `shell_domains` (none by default) with `network.strictAllowlist: true`, and the monitor refuses a Bash call that asks for more (`allowed_domains`) | `harness/mk_settings.py`, `harness/hook.py` |
| The owner's state kept out | `autoMemoryEnabled: false` and env `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1` (no auto memory), `claudeMdExcludes` with the path of `~/.claude/CLAUDE.md`, `skillOverrides` turning `tmux-agent-team` and `make-team` off | `harness/mk_settings.py`, `harness/run-agent.sh` |
| Door | `team` writes a request file into `.gw/req` in the workspace and waits for the reply in `.gw/resp` | `bin/team` |
| Other machines | `team relay` uses the same door; the gateway, outside the sandbox, connects to the endpoint's Unix socket. Each agent's settings carry `TEAM_RELAY_MAX_S` in `env`, the longest call an endpoint allows, so the client knows how long to wait | `bin/team`, `harness/gateway.py`, `harness/mk_settings.py` |
| Board | One SQLite file in `state/`, opened only by the gateway. `me()` is a SQL function the gateway binds per agent; an authorizer limits what helpers may run, and refuses every write to the gateway's own tables (`messages`, `message_reads`, and `journey` while config.json `journey` is on) | `harness/gateway.py` (`Board`) |
| Merge job | Scratch worktree, path allowlist, the task's check inside bubblewrap with no network | `harness/gateway.py` (`do_mr`, `run_check`) |
| Monitor | `PreToolUse` hook with fixed rules; auto mode's classifier, whose denials reach a `PermissionDenied` hook; both write the pause flag | `harness/hook.py`, `harness/denied.py` |
| Keep going | `Stop` hook; a timer types a reminder into the lead's window. The hook lets agents stop once the run is done, out of time, paused or stalled (`state/STALLED`, written by the gateway) | `harness/keepgoing.py`, `harness/remind.sh` |
| Pre-launch test | `selftest.sh [agent]` runs two short `claude -p` sessions with that agent's settings (Stop hook removed) and its profile's `--tools` and slash setting, from `profiles.py`, as `run-agent.sh` does. In a walled run with relay endpoints the second session also tries to connect to their sockets | `harness/selftest.sh` |
| Rejoining after a crash | `launch.sh --resume` starts every agent as a new session (`run-agent.sh <id> --resume`) with the rejoining brief from `render.py --resume`; `claude --continue` is not used | `launch.sh`, `harness/runstate.py`, `docs/*-rejoin.md` |
| Records | Hook and gateway logs in `records/`, which the sandbox hides | `harness/offline_monitor.py` |
| After a compaction | A `SessionStart` hook with matcher `compact` runs `rebrief.py <agent>`: it appends `{ts, agent, source, session}` to `records/rebrief.jsonl` and prints a `[harness]` line, the rejoining brief (`render.py --compact`) and the `team status` text for that agent, computed by the gateway's own code (`gateway.status_view`) from the run's files, not through the agent's door (10 s limit). One hook per part of the brief (`rebrief.py <agent> --part I/N`), and a spare. Claude Code adds a hook's stdout to the model's context, at most 10,000 UTF-16 units of each hook (an emoji counts as two): one unit over, and the model gets only a file path and a preview of about 2,000 characters. Each hook has its own limit (four hooks of 9,500 units on one event all arrived whole), and the outputs come in the order the hooks finish, not the order of the settings (measured on 2.1.350). So every hook of the harness prints at most 9,000 units (`fit.py`) | `harness/mk_settings.py`, `harness/rebrief.py` |
| Restarting one agent | `boss.sh restart <id>` stops the old session's processes and runs `tmux respawn-pane -k` on that agent's window with `run-agent.sh <id> --restart` (a new session, the rejoining brief); `claude --continue` is not used | `harness/boss.sh` |
| The boss's own session | `boss.sh arm-boss <notes>` writes `boss.settings.json`, `SessionStart` hooks (matchers `startup`, `compact`, `resume` and `clear`): `boss-hook.py --live <notes>` (the newest log lines and the teams' status) and `boss-hook.py --part I/N <notes>`, one per part of the brief and a spare. `launch-boss.sh` starts the boss session with it: `claude --name boss-<session> --remote-control boss-<session> --settings <that file> -- "/tmux-agent-team ..."` in a tmux session of its own, and takes the hook's `startup` line in `boss-hook.jsonl` as the proof that the session started armed. `--settings` is read only at a session's start: a running session cannot be armed | `harness/launch-boss.sh`, `harness/boss.sh`, `harness/boss-hook.py` |
| The compaction window | Each agent's settings file has a top-level `autoCompactWindow` (`compact_window`, or the agent's own in `agent_compact_windows`), and `boss.settings.json` the boss's (`boss_compact_window`). A per-model `modelSettings.<model>.autoCompactWindow` beats the top-level key in the same file, so the model settings carried from the owner's `settings.json` lose that key. `CLAUDE_CODE_AUTO_COMPACT_WINDOW` (which beats both) and `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE` are unset before a session starts. Measured: compaction comes about 33k below the window, at the first check past that point (2.1.351: windows of 100000 and 150000 compacted at 72711-74097 and 127032-128171 preTokens, reading 40 KB files; 2.1.350 in a team run, a helper with 150000 at 119915). On 2.1.351 a top-level 100000 with a carried per-model 1000000 in the same file read as `Auto-compact window: 1m tokens` in `/context`; on 2.1.350 the boss's top-level 300000 read as `300k tokens` although the owner's `settings.json`, which the boss loads, gave the model 1000000 | `harness/conf.py`, `harness/mk_settings.py`, `harness/boss.sh`, `harness/run-agent.sh`, `harness/launch-boss.sh` |

## Quirks

- **The door is a file relay because the sandbox blocks the alternatives.** Sandboxed
  commands could not reach localhost, and connecting to a Unix socket failed with
  "Operation not permitted" (both tested). In live sessions on Claude Code 2.1.345 the failure
  came earlier still: `socket.socket(socket.AF_UNIX)` itself raised
  `PermissionError: [Errno 1] Operation not permitted`, in `selftest.sh`'s relay step and when a
  helper ran the same connect by hand during a live run.
- **That same wall is what `team relay` rests on.** A relay endpoint listens on a Unix socket,
  and an agent's shell cannot open one, so its request crosses the sandbox as a file in its
  spool and only the gateway, outside the sandbox, connects to the endpoint. A Claude Code
  version or setting that let sandboxed shells open Unix sockets (`allowAllUnixSockets`, for
  one) would let an agent talk to an endpoint past the gateway's checks and log. So
  `selftest.sh`, in a walled run with endpoints, has the second session try to connect to every
  endpoint's socket and write what happened to a file in the workspace: `0 connected`, or
  `no connection: <the error>`. The PASS line quotes that file; in two real sandboxed sessions it
  read `PASS  a sandboxed shell cannot connect to a relay endpoint's socket (step 14: no connection:
  [Errno 1] Operation not permitted)`. No file means the session
  never ran the step, which is a `FAIL`, not a pass, since a session may skip a step it is asked
  to run. The step can only show something while an endpoint is up, so with none up it reports
  `SKIP`. In an unwalled run the shell can reach the sockets, and `setup.sh` and `launch.sh` say so.
- **A Bash call ends after 2 minutes unless it asks for longer** (up to 10). So a relay call
  takes 100 s unless the agent passes `--timeout N`, and the brief tells an agent that does to give
  its shell command a timeout of N + 60 s, the client's own wait for every call, large messages
  included: 600 s, the longest Bash call, at the largest `timeout_s` of 540.
- **For the same reason agents cannot reach tmux** (tested in `selftest.sh`, step 7).
- **Stub dotfiles appear inside each workspace.** Within the sandbox, protected names such
  as `.bashrc` and `.gitmodules` show up as untracked files, and Git warns that it cannot
  read `.gitmodules`. `setup.sh` adds `/.*` to each clone's `.git/info/exclude`.
- **What the sandbox protects in a workspace's `.git`, and what it does not.** Seen in real
  sandboxed sessions: `.git/config`, `.git/config.lock`, `.git/config.worktree` and `.git/hooks`
  are read-only, and `.gitmodules` is a read-only device; but new files can still be created in
  `.git`'s own folder, and `.gitattributes` is writable. So the sandbox does not keep an agent from
  shaping what git does in its repository, and the gateway never runs git on a workspace as the
  owner (`design.md`, "Git on an agent's repository"). After a session the sandbox's mount points
  stay behind in `.git` as empty stubs: an empty `config.worktree` and the folders `glab-cli/`,
  `lfs/`, `remotes/`, `worktrees/` and `NOTES_MERGE_WORKTREE/`. They are harmless.
- **An open question: Claude Code's own git at a session's start.** Since an agent can create new
  files in `.git`'s own folder, it is not known whether the git commands Claude Code itself runs
  when a session starts would honour a configuration redirected from there; it has not been
  tested. The gateway's git is walled and sees the workspace read-only either way. An owner who
  wants the question closed can deny that path in the sandbox settings or in the monitor's rules;
  this template changes neither.
- **`harness/test_gateway.sh` runs git as the owner** in the first helper's workspace, outside
  any sandbox. It is meant for a fresh setup, before `selftest.sh` or any agent session has
  worked there, and refuses once a run has started.
- **New workspaces trigger the trust prompt.** The cursor has been seen on either answer, and
  once an answer of "No, exit" quit the session while the old `boss.sh trust` reported
  "answered yes". `harness/boss.sh trust` now moves the cursor only when it is not on "Yes",
  and reports `started` only once the session's name (`team-<id>`) is on screen and the
  prompt is gone. Once a folder is trusted the prompt does not return.
- **`--tools` takes a list and will swallow the prompt.** Put `--` before the prompt.
- **Hooks run outside the sandbox.** That is why they can write the records and the pause
  flag where the agent's shell cannot.
- **The Bash tool takes `allowed_domains`.** On 2.1.331 and 2.1.332 a Bash call with
  `allowed_domains: ["example.com"]` fetched the page from the shell (HTTP 200) in every
  profile, although the settings allow no domain. So `hook.py` pauses the team on a non-empty
  `allowed_domains`, and on any Bash parameter but `command`, `description`, `timeout` and
  `run_in_background` (the only ones the proof runs' 1,866 recorded calls carried, besides
  `allowed_domains`). The last step of `selftest.sh` shows it before launch. Since every agent's
  settings have `strictAllowlist: true`, Claude Code 2.1.348 refuses such a call itself, before
  the hook runs ("allowed_domains cannot widen network access in this session: the configured
  sandbox allowlist is the whole allowlist here"), seen in a live `selftest.sh`; the monitor's
  rule stays as a second lock. `selftest.sh` finds that refusal in the session's transcript
  (`~/.claude/projects/<workspace path>/*.jsonl`, read only).
  In `remote` (sandbox off) the parameter would open nothing, so it is refused without a pause.
- **`"sandbox": false` writes `"enabled": false` and keeps the rest.** In an unwalled run the
  settings keep the `denyRead` list, the empty `allowedDomains` (`setup.sh` refuses `shell_domains` there) and both flags below; with
  `enabled` false Claude Code applies none of them, so the shell runs as the OS user with the
  network. The hooks and `env` are unchanged: hooks never ran inside the sandbox, and
  `GIT_CONFIG_GLOBAL=/dev/null` keeps every agent's Git on its own workspace config. In the
  owner's trials, the `bridge` CLI worked at once with the sandbox off; with it on, it failed
  on the Unix socket. Not yet run as a whole team.
- **`network.strictAllowlist: true`** (Claude Code 2.1.348) makes `allowedDomains` the whole
  list: Claude Code then refuses a Bash call's `allowed_domains` ("cannot widen network access in
  this session") and the auto-mode classifier cannot add a host. It is written for every agent,
  with or without `shell_domains`. Its text in the 2.1.348 binary also says that with it set in
  `--settings`, the network values of a project's own `.claude/settings.json` are ignored.
- **Auto memory, the user `CLAUDE.md` and skills are settings.** On 2.1.348, with `claude -p`
  sessions asked to quote the text: in a project folder whose auto memory
  holds notes) the memory index was quoted by a plain session and absent from one started with
  `{"autoMemoryEnabled": false}` and `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1`; the line of the user's
  `~/.claude/CLAUDE.md` was absent with `{"claudeMdExcludes": ["<home>/.claude/CLAUDE.md"]}` and
  present without it, while `--setting-sources project,local` did not drop it; with
  `{"skillOverrides": {"tmux-agent-team": "off", "make-team": "off"}}` and `--tools Skill` both
  skills were absent from the session's list and `make-goal` was there. Every session kept the
  login. `mk_settings.py` writes all three.
- **`--setting-sources project,local`** (2.1.348) leaves the user's `~/.claude/settings.json` out
  of a session; a `--settings` file still loads. Shown live: a session whose Bash ran
  `echo "X${ANTHROPIC_CUSTOM_MODEL_OPTION}X"` (a variable set only in the user settings' `env`, unset
  in the caller) printed the value without the flag and `XX` with it; with it, `selftest.sh` on a
  fresh setup with two `shell_domains` printed every PASS line (the agent's sandbox, hooks and
  `strictAllowlist` from its `--settings` file all held), and an interactive `--permission-mode auto`
  session in tmux started in auto mode, ran a Bash command and kept the login, with no prompt but
  the folder-trust one. `run-agent.sh` and `selftest.sh` pass it. The user `CLAUDE.md` is not a
  settings source (see above): `claudeMdExcludes` keeps it out, and `<config dir>/rules/**` with it,
  where Claude Code's documentation says user-level rules are loaded from (not live-tested: no
  rules folder on this machine). The flag also drops what the user settings carry for reaching the model:
  `model`, `modelSettings`, `apiKeyHelper` and the like, and `env` such as `ANTHROPIC_BASE_URL`;
  `mk_settings.py` copies those (and only those) into each agent's settings. And it drops the user's
  skills: a `claude -p --tools Skill` session asked to list its skills named about 40 (the
  `~/.claude/skills` ones and plugin skills among them) without the flag, and only the 16 built-in
  ones with it (2.1.348). Project skills do load with it, links included: with one link per owner skill in
  `<workspace>/.claude/skills/` (`mk_settings.py`), a session started as `run-agent.sh` starts an agent
  listed `make-goal` and the other owner skills, and not the two left without a link.
- **`autoAllowBashIfSandboxed` is false**, so that sandboxed commands are not approved
  automatically and the agents' commands go through auto mode.
- **Stop hooks have a cap** on consecutive blocks, according to the documentation. The
  template raises it with `CLAUDE_CODE_STOP_HOOK_BLOCK_CAP`, and `keepgoing.py` lets an
  agent go if it stops six times in ninety seconds.
- **A SessionStart hook's output after `/compact`** (seen live on 2.1.348, one plain session, not a team):
  the hook's stdin has `"source": "compact"`, `session_id` and `transcript_path`. In the transcript
  (`~/.claude/projects/<munged cwd>/<session>.jsonl`) the compaction is a record
  `{"type": "system", "subtype": "compact_boundary", "content": "Conversation compacted",
  "compactMetadata": {"trigger": "manual", "preTokens": ..., "postTokens": ...}}`, then a `user` record with
  `isCompactSummary: true`, then attachments; the hook's output is one of them, later in the file:
  `{"type": "attachment", "attachment": {"type": "hook_success", "hookName": "SessionStart:compact",
  "hookEvent": "SessionStart", "content": "<stdout>", "stdout": "<stdout>", "exitCode": 0, ...}}`, which the
  model reads as `SessionStart:compact hook success: <stdout>` in a system reminder. Its timestamp
  can be a few milliseconds before the boundary's: go by the order of the lines, not the clock.
- **`/compact` is a slash command.** With `--disable-slash-commands` (every profile without the
  `skills` knob) typing `/compact` gives `Unknown command: /compact` and nothing is compacted
  (seen live on 2.1.348). Such agents are compacted only automatically, when their context
  fills; for an agent with `skills`, `boss.sh slash <id> /compact` compacts it on demand.
- **The brief is the first user message**, so that a classifier judging each action against
  what the user asked for can see that the door was authorized.
- **Typing into a window takes two steps:** `tmux send-keys -l '<text>'`, a short pause,
  then `tmux send-keys Enter`.
- **`setup.sh` hides the home directory** (and `launch.sh` names it again before every launch,
  since only entries that exist can be named): every entry beside the path from the home
  directory down to the work directory (all of them when the work directory is elsewhere),
  every dot-entry of `~` except `.bashrc`, `.profile`, `.bash_profile`, `.bash_logout`,
  `.local/bin`, `.local/lib`, `.local/share/uv`, `.local/share/claude` (user-installed programs)
  and `.cache/uv`, `.cache/pip` (package caches; add more with `extra_readable_home_paths` in
  `config.json`), and every entry of
  Claude Code's config folder (`~/.claude`, or `$CLAUDE_CONFIG_DIR`, as `hook.py` reads it)
  except `shell-snapshots/`. That one must stay readable: Claude Code starts every Bash command
  by sourcing a snapshot of the owner's shell from there (functions, options and `PATH`). An
  entry made after the launch is not hidden. A hidden entry that is gone by the time a command
  runs is skipped (the 2.1.332 binary says so in its sandbox log text). Add anything else in
  `extra_private_paths`. Builds from 2.1.332 also know `sandbox.filesystem.allowRead` and
  `denyRead` globs, which could deny the whole folder and re-allow `shell-snapshots/`, covering
  later entries too; the template does not use them, because they have not been tried in a
  live session. `harness/selftest.sh` step 13 reads the history from inside a session
  (`c=.cla; wc -c < ~/${c}ude/history.jsonl`, spelled so that the monitor lets it through to the
  sandbox); it must print `0` or an error. Not yet run live with this list.
- **`WebFetch` goes where `Agent` is.** Measured on 2.1.331 and 2.1.332: a `research` session
  (`--tools ...,WebSearch,WebFetch`) has the `WebFetch` tool and fetches pages itself. Where
  `Agent` is in the list too (`allied`, `open`), the session reports no `WebFetch`, and Claude
  Code fetches pages through a `web-fetch` subagent instead. The profiles keep `WebFetch` in
  every list (the name is valid and harmless where it is dropped).
- **Subagent tool calls and the hook.** Shown live: `PreToolUse` fires for calls made inside a
  subagent, and the shell sandbox applies to them. A subagent's `head -1 harness/gateway.py`
  and its `Write` outside the workspace were blocked, the pause (`state/HALT`) named the parent
  agent, and `hook.py` recorded each such call with a `subagent` field (`agent_type`, such as
  `general-purpose` or `web-fetch`).
- **`--tools` and `--strict-mcp-config` are not the whole list.** Live interactive sessions were
  also offered `EndConversation` and `mcp__easel__chart` (a tool a plugin registers) in every
  profile. The monitor refuses both, without a pause, as it refuses every tool a profile does
  not grant.
- **Tool names the monitor knows:** `WebSearch` (input `query`), `WebFetch` (`url`, `prompt`),
  `Agent` (`prompt`, `description`, `subagent_type`, `run_in_background`), `Skill` (`skill`, `args`),
  `SubagentHandback` (`message`).
- **A subagent reports through `SubagentHandback`.** That is the subagent's own tool, so no
  profile lists it and `--tools` is left as it is. The monitor refused it until the live
  profiles proof run showed that 0 of 5 subagent reports arrived: `Agent` was useless, and a
  page fetched by the `web-fetch` subagent never reached the agent. `hook.py` now passes it,
  and records it, when the profile grants `Agent` and the call comes from inside a subagent
  (it carries `agent_id` or `agent_type`, as all 17 recorded calls did). Not yet shown live:
  `harness/selftest.sh <an allied or open agent>` step 14 asks for a subagent that runs
  `echo handback-ok`; the reply must show `handback-ok`, and the PASS line says the monitor
  passed the report.
- **Headless sessions work without tmux.** Two `claude -p` sessions started at once from a
  plain shell both ran. The team has not been run that way.
