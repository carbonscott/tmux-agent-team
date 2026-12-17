# tmux-agent-team

A skill and a ready-to-run template for setting up a team of Claude Code agents in tmux.

One **lead** and any number of **helpers** each run in their own tmux window and their own
sandboxed workspace. They coordinate through a shared board (a SQL database) and Git; a
question to one peer goes through the same door as a message stored on the board, and their work counts only when a merge job has checked it. A
monitor looks at every command first and can pause the whole team. The agent that sets all
of this up and supervises it is the **boss**.

## Requirements

Linux with `tmux`, `git`, `uv`, `bwrap` (bubblewrap) and Claude Code. No Docker and no
database server.

## Install

    git clone https://github.com/carbonscott/tmux-agent-team ~/.claude/skills/tmux-agent-team

Then, in a Claude Code session: `/tmux-agent-team <the goal, and the command that checks one piece of it>`.
The skill activates only when invoked by name.

## Try the bundled example by hand

    cp -r template ~/team-trial && cd ~/team-trial
    ./setup.sh                    # tools, central repository, one workspace per agent
    harness/test_gateway.sh       # 15 checks on the board and the merge job
    harness/selftest.sh           # one agent session tries to break out of its sandbox
    ./launch.sh && harness/boss.sh trust
    tmux attach -t team           # watch; the "board" window shows the team's board
    harness/py harness/verify.py     # afterwards: check the result on a fresh checkout
    ./teardown.sh --archive       # stop; keep the repository and records in one dated file; clean up

To run more than one team at once, give each its own copy of `template/` and its own `session` in
`config.json`, and call each team's scripts by absolute path. `boss.sh` and `wait-run.sh` tag what
they print with `[<session>]`, so you can tell the teams apart (`SKILL.md`, "Running more than one team").

The example task is a seven-module Python package whose frozen tests are the statements.
Four agents finish it in about two minutes.

## What is in here

| Path | What it is |
|---|---|
| `SKILL.md` | The runbook the boss follows: describe a task, set up, hand the run to a boss session (`harness/launch-boss.sh`), test, launch, supervise, finish |
| `template/` | The team, ready to copy: gateway and merge job, monitor hooks, briefs, scripts, and the example task under `template/task/` |
| `references/design.md` | Why each part exists, what is enforced and what is only requested, how to adapt it |
| `references/claude-code.md` | Which Claude Code feature implements each part, and its quirks |

What each agent may use is a profile: five knobs (`web`, `subagents`, `skills`, `shell_net`,
`relay`) that `config.json` can set per agent, with the named profiles (`sealed`, `research`,
`allied`, `open`, `remote`) as presets. An agent given none gets `default`: `web`, `subagents` and
`skills` (and `relay` when there are endpoints), with its walls on. The shell reaches only the hosts
listed in `shell_domains` (none by default). The shell sandbox stays one setting for the
whole team. `references/decisions/knobs.md` tests whether composing knobs weakens the hardening.

An agent can work on another machine without the team giving up its sandbox. With the `relay`
knob, `team relay` hands its requests to the gateway, which sends them on to a session the boss
started for that machine (named in `config.json` under `relays`) and logs every call under the
agent's name. The `remote` preset is the opposite choice: it needs the sandbox off and gives the
agent's own shell the network (`SKILL.md`, "Other machines", `references/decisions/relay.md`).

Where a run keeps its files, its timings, the names of the board's tables and the briefs are
settings in `config.json`, each with a default (`harness/boss.sh settings` lists a run's values;
`references/settings.md` lists every key and its default); the
locations can also come from variables such as `TEAM_BOARD_DB`, and are pinned at setup. A run
can go on past its first work list: `harness/boss.sh extend` gives a running team new
statements, and `./launch.sh --relaunch` starts a new team on the same repository and board. On a
long run the gateway moves old rows (by the lead's rules, and messages already read) off the board
into an archive only the lead reads, every few hours and when the board grows large. A
task may fix one final check at setup that neither the agents nor the boss can change
afterwards (`SKILL.md`, "Settings with defaults", "The final check", "A run that goes on").

Your own task plugs in through `template/task/` and the `task` section of
`template/config.json`: a list of statements, one check command (or one per statement), and the paths agents may
change. Nothing else in the template is specific to the example.

## Evidence

All runs used four Claude Fable 5.2 agents on one Linux VM, on 2026-11-12 and 2026-11-13,
with the example task. Each result was confirmed on a fresh checkout.

| Version | Who ran it | Result | Launch to finish |
|---|---|---|---|
| First build (Postgres in Docker) | The author agent | 7 of 7 | 4.1 min, including one false-alarm pause |
| Same design, relocatable (git tag `postgres-docker`) | The author agent, twice | 7 of 7, 7 of 7 | 2.5 min, 1.5 min |
| This template (SQLite, no Docker) | The author agent | 7 of 7 | 2.0 min |
| This template | A fresh agent given only `SKILL.md` | 7 of 7 | 1.5 min |
| This template, as published | The author agent, in a new directory | 7 of 7 | 1.4 min |

The fresh agent's run is the one that matters most: it set up, tested, launched, verified
and tore down the team from the runbook alone, and no command failed. It reported nine
places where the runbook was vague, and those were fixed before publishing.

**Not yet shown.** The example task is easy, so no run has had to split a task, move a
helper between crews, reach the five-minute reminder, or survive a helper dying. The model
classifier has never blocked anything. No team larger than four has been run, and no task
other than the example.

## Limits

- All agents run as one OS user with one Claude login. The sandbox confines their shell
  commands; the agent processes themselves are outside it.
- A test suite is a weaker check than a proof: wrong code can pass tests.
- A machine reached through `team relay` has no walls of its own: what an agent runs there runs
  with the account of the boss's session, and the monitor does not judge it. Agents whose
  endpoints reach the same remote account can interfere with each other's calls there, so they
  must trust each other (or one agent per remote account gets the knob). What comes back, paths
  and user names of that machine included, reaches the agent as it is, and its first 1,500
  characters per call are kept in the records. The relay has been tested with stub endpoints and
  exercised by a live two-agent rehearsal and live pre-launch tests; it has not yet had a recorded
  proof run.
- Linux only as written (it depends on bubblewrap: the merge job's checks, and every git command
  the gateway runs on an agent's workspace, run inside it), and Claude Code only.

## Credit

The design follows Anthropic's post
[Safely scaling multi-agent teams with Claude Fable 5.2](https://claude.dev/blog/safely-scaling-multi-agent-teams-with-fable-5-2/)
(claude.dev, 2026-11-09), which ran it with 1,000 agents. This repository is an independent
reconstruction and is not affiliated with or endorsed by Anthropic.

## License

MIT. See `LICENSE`.
