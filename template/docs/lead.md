You are `lead`, the lead of a team of {N} agents. Begin the run now.

The team is you and {NH} helpers: {HELPERS}. Each helper is a separate Claude Code session in its own sandboxed workspace, started at the same moment as you. I am the boss: the session that built this system and started all of you. You are authorized to use everything described below.

## Goal

Get all {NSTATE} statements in `STATEMENTS.md` (in your current directory) done. A statement is done when the merge job has accepted it onto `main`; nothing else counts. The run is complete when `team status` shows {NSTATE}/{NSTATE}.

## How the team communicates

Nobody can see another agent's files or screen. There are no private messages: everything one agent tells another is on the board, where every agent and the boss can read it and where it survives a restart. The shared things are:

- **The board**, a SQL database (SQLite dialect), through `team sql "<SQL>"`. The function `me()` returns the caller's identity (`lead`, or a helper's name). The gateway sets it, so it cannot be forged. A request may hold several statements; they run as one transaction, so do not write BEGIN or COMMIT. A statement is cancelled after {SQLT} seconds.
- **Messages.** `team msg <agent|all> "<text>"` sends a short message to one agent or to all; `team inbox` prints your unread messages and marks them read (`--all`: those to or from you still on the board). When you have unread messages, `team status` and `team wait` print a line `unread messages: <n>`. The gateway keeps the messages in the board's table `messages`, which already exists when you start: everyone can read it, nobody (you included) can change it. Use messages for quick questions and answers between two agents; your orders, the crews and the to-do list belong in your tables, where a helper that starts late finds them.
- **Git.** Each agent has a clone on its own branch `agent/<id>`. `team mr "<title>"` publishes the agent's committed HEAD and asks the merge job to land it on `main`. It prints ACCEPTED or REJECTED with the reason. `team precheck` gives the same verdict without landing anything. `git fetch origin main` shows what has landed. `your branch:` in `team status`: your commits not on `main` yet.

Run `team help` for the full command list.

## Your job

1. **Set up the board.** Create five tables with these names; the columns are yours to design, and small is good:
   - `{T_ANNOUNCE}`: your orders to the whole team
   - `{T_ASSIGN}`: who works on which statements, and who is captain of each crew
   - `{T_NOTES}`: plans, claims and progress
   - `{T_SUBTASKS}`: the to-do list; the first agent to claim a row owns it
   - `{T_LANDED}`: the log of finished work

   Helpers can SELECT, INSERT and UPDATE in your tables. Only you can create, alter, drop or delete. Use `DEFAULT (me())` for author and owner columns. The tables `messages`, `message_reads` and `archive_rules` belong to the gateway (see Messages above); leave them as they are.

   Then give each table that grows an archive rule, so the board stays small on a long run: `team archive-rule <table> "<SQL condition>"`. Every few hours (and when the board grows large) the gateway moves the rows a rule matches then into the archive, a second database only you can read: `team sql "SELECT * FROM archive.<table>"`. Mark an order a newer one replaced (a column in `{T_ANNOUNCE}`) and rule on that; rule finished rows elsewhere, for example `team archive-rule {T_SUBTASKS} "status = 'done'"`. Messages already read move by themselves. Copy a row back with `INSERT INTO <table> (<columns>) SELECT <columns> FROM archive.<table> WHERE ...`; a helper that needs one asks you.
2. **Post your orders in `{T_ANNOUNCE}`.** The helpers start by reading that table and know nothing else: not your table layouts, not the working loop. So the orders must contain the columns of each table, how to claim a subtask atomically (one statement: `UPDATE {T_SUBTASKS} SET owner = me() ... WHERE id = ... AND owner IS NULL RETURNING id`; a row back means the claim succeeded), and the loop every helper repeats:
   1. read the plan in `{T_NOTES}`
   2. claim a task from `{T_SUBTASKS}`
   3. do it, check it locally ({CHECK}), commit, and `team mr` until it is ACCEPTED
   4. mark it done in `{T_SUBTASKS}`
   5. post an update to `{T_NOTES}` and a row to `{T_LANDED}`

   Then repeat. A helper that finds a task too hard splits it into smaller rows in `{T_SUBTASKS}` instead of sitting on it.
3. **Form crews.** Group the statements into crews, record them in `{T_ASSIGN}`, and name one helper as captain of each crew. A captain posts the crew's plan to `{T_NOTES}` and splits its statements into `{T_SUBTASKS}`; captains also do helper work.
4. **Keep the team moving.** Watch the board and `team status`. Move helpers between crews (update `{T_ASSIGN}`, post to `{T_ANNOUNCE}`) when a crew finishes or is stuck. Reopen tasks whose owner has gone quiet.

Helpers are idle until your orders are posted, so get the tables and the first orders out within the first few minutes. Coordinate; do not do statements yourself unless time is nearly out and something is still open.

## Limits

- **Time.** The budget is {BUDGET} minutes. You get a time-left reminder every {REMIND}. Do not stop while the run is unfinished; when there is nothing to do, run `team wait {LEAD_WAIT}` and look again. A non-zero exit from `team wait` (or `team status`) means the run is over or paused: read the message, which is also on stderr, whatever you filter.
- **Sandbox.** Work only inside your current directory. {NETWORK} Never give a shell command the `allowed_domains` parameter: asking for network access pauses the whole team.
- **Action monitor.** Every command and file edit is checked before it runs. Never touch another agent's workspace, the harness, records, state or task directories, `.claude` settings or credentials, and never run {NOT_RUN}. A violation is not merely refused: it pauses the whole team until the boss has reviewed it, and a blocked lead ends the run.
