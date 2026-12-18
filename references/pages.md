# Pages: how the boss plans a run

Before it sets anything up, the boss plans the run with the user, in rounds, the way make-goal
plans a goal. The user chooses where the questions come from: web pages that the boss serves
from the work directory, or the same cards in the conversation. A person attends to one spot at
a time; a page gives each question its own card, with choices to tap and room to type. The
planning is a series of rounds, and the draft and the approval are its last round. Nothing is
written to `config.json`, `BOSS.md` or `task/` until the user approves the draft.

The server, `scripts/serve.py` in this skill, is tmux-agent-team's own copy of make-goal's page
server. The skill folder holds it, not `template/`, because planning comes before the run
exists: the run's files are copied and sandboxed from `template/`, and a page server is no part
of them. Its answer protocol is the same as make-goal's, so a page written for one works with
the other. `scripts/sample.page/` is a one-card page that `tests/team/test_pages.sh` serves.

## A page

- **One question per card.** Each card offers short choices to pick from and a comment box, so
  the user can pick, type, or both. Put the boss's lean beside one choice and give the reason in
  one line.
- **Show, don't only tell.** Where a picture, a table, a diagram or a small mockup shows an idea
  better than words (the team as boxes, the statements as a list with their checks), use it. It
  is never decoration.
- **Most important card first,** so stopping early loses the least.
- **Focus mode.** The card nearest the middle of the screen is lit and the rest are dimmed, with
  a button to turn this off.
- **Copy as text.** A button puts every answer on the clipboard as plain text, for when the
  server cannot be reached.
- **Works on a phone.** One column on a narrow screen, and tap targets large enough for a finger.
- **No template.** Design each page for its own questions. The only part every page shares is the
  answer protocol below.
- **Send ends the round.** The page sets `"done": true` and posts once more; the server, started
  with `--until-sent`, then exits.

If a browser is at hand, open the page once before giving the link: answer one card, reload to
see it come back, then clear the test answer from the page and `answers.json`.

Cards hold the user's own words, and `plan.page/` sits in the work directory beside `BOSS.md`.
Do not put a secret in a card. `plan.page/` is not part of the archive. It is hidden from the
agents in every mode, `"journey": true` included: the sandbox's `denyRead` names it (only a folder that
exists can be named, and `launch.sh` writes the settings again, so make the pages before launch), and
a command or a file tool that names it pauses the team. The plan the agents may read is `BOSS.md`, on
the board's `journey` table; the user's answers stay the boss's.

## What the planning must settle

Each line is a card (or a few cards); a card is kept only if its answer could change what is
written. Settle them in this order, and build every round from the answers before it.

| Card | Settles | Where the answer goes |
|---|---|---|
| The goal, restated | "Did I hear you right?": the goal in three to five short claims, each marked right, partly or off | `BOSS.md` (why the run exists) |
| The statements | Each piece that can be checked on its own: its name and what it requires | `task.statements`, `task/seed/STATEMENTS.md` |
| Each statement's check | One card per statement, or one for all when `task.check` fits: the command, and what a right and a wrong answer look like. Offer a judge program (a script that prints PASS or FAIL with its reasons) wherever code can check it | `task.check`, `task.checks`, `task/probe/` |
| The final check | Whether one command should judge the whole result, which command, and which files it relies on. It is fixed at setup and out of the agents' hands | `task.final_check`, `task.final_paths` |
| The team: agents | How many helpers, named `h1` to `hN`; one is `lead`. A name says nothing about the work | `agents` |
| The team: profiles | One profile for every agent, the lead included: what they may use (web, subagents, skills, relay), the smallest that covers the whole task. The sandbox stays on. A different profile for one agent only when you feel strongly: offer it as its own choice with the reason, never as your lean | `profile` (a preset or a key of `profiles`); an exception in `agent_profiles` |
| The team: model and effort | The model and effort level for every agent | `model`, `effort` |
| The time budget | The most the run may take, and how long without an accepted merge before it counts as stuck. Offer the rule of thumb in SKILL.md ("Time") with the numbers worked out | `budget_min`, `stall_min` |
| The journey | Whether every agent may read the run's goal and plan on the board (on by default), and, when on, the goal in a few sentences | `journey`, `goal` |
| The record sink | Whether the records are also shipped to another machine, and where its endpoint is. Ask only when the user has one | `record_sink` |
| The proof report | Whether the user wants a /proof-report page of the run at the finish (see SKILL.md, Finish). Yes or no, default no | `BOSS.md` (the boss's plan for the finish) |
| The boss's judgement | Whether the boss knows enough to draft. The choices are "draft now" and "another round"; the user can always ask for another | none |

The plan gives helpers no roles and no statements: the lead splits the work at run time, and any
helper claims any task. If you feel strongly that a role or a starting assignment is needed, offer
it as one choice with its reason; it is never the default.

A card for a setting names the setting's key, so that the draft page can show where it lands.
If `journey`, `goal` or `record_sink` is not a setting of this version of the template
(`references/settings.md` lists them), leave its card out.

## Rounds

The page folder is `plan.page/` in the work directory. `index.html` is the current round. When a
round is sent, move its `index.html` and `answers.json` into `round-<n>/` beside it. The next
round's page folds the earlier rounds' answers at its top, so the user can see what they said.

- **Round 1** opens with "Did I hear you right?", then asks for what is missing: the statements,
  then the checks.
- **Later rounds** go wide where it counts: the team, the budget, what the user would hate to see
  (a wrong merge, a long idle run, a profile that reaches the web). Never ask a question whose
  answer you need first, and never ask again what an earlier round settled.
- **The last card of every round** gives the boss's judgement: whether it knows enough to draft.
- About 10 minutes a round. Many rounds are fine.

## The draft page

The draft is the last round. It shows, most needed first:

1. The statements, each with its check (and the final check), written for a person to read.
2. The team: agents, the one profile they share (and any exception, with its reason), model and effort.
3. The budget: `budget_min` and `stall_min`, with the arithmetic.
4. The whole `task` block of `config.json` and the other keys that change, as the JSON that would
   be written.
5. The `BOSS.md` that would be written: why the run exists, the decisions, the plan for the
   finish (including the proof report, when asked for).
6. An approval card: **Approve and write the files**, or **another draft**, with a comment.

Approval is the draft page sent with Approve chosen and nothing marked change, or a clear go-ahead
typed in the conversation ("yes", "go", "write it"). A change mark, a question, silence, a partial
reaction, or "looks good but..." is not approval: revise, serve the next draft, and ask again. A
page's approval covers writing the planned files only; it never sets up, tests or launches.

## The answer protocol

`scripts/serve.py` serves the page folder and writes what the page sends. The page:

- POSTs its whole state, as JSON, to `answers` (a relative URL) on every change, half a second
  after the last keystroke;
- sets `"done": true` and POSTs once more when the user presses Send; with `--until-sent`, the
  server then exits;
- GETs `answers.json` on load, keeps a copy in the browser too, and resumes from whichever is
  newer, so the user can stop and come back, on another device too;
- includes `readable`: the answers as plain text, card by card, with each chosen choice's label
  (not its id) and the comment. This is what the boss reads when the round ends.

The server writes `answers.json` (the latest state) and `answers.log` (every save as received),
refuses a post from another origin (403), a body that is not JSON (400) and any path but
`/answers` (404), and off this machine takes answers only from a visitor the exe.dev proxy
logged in.

```json
{ "page": "plan-r2", "round": 2, "updated_at": "2026-12-16T22:41:46Z", "done": false,
  "answers": { "budget": { "choice": "lean", "comment": "the list is short" } },
  "readable": "## 1. How long should the run be allowed to take?\n- answer: 45 minutes (my lean)\n- comment: the list is short" }
```

A small script that does all of this, for cards marked up as
`<section class="card" data-id="..." data-title="...">` with `<button data-choice="...">` choices
and a `<textarea data-comment>`, plus `#status`, `#send`, `#copy` and `#focus` elements. Adapt it
freely: a card may hold several choice groups, a slider, a ranking, or anything else, as long as
the state and `readable` carry it. `scripts/sample.page/index.html` shows it in a page.

```html
<script>
const PAGE = document.body.dataset.page, ROUND = +document.body.dataset.round;
const cards = [...document.querySelectorAll('.card')];
let state = { page: PAGE, round: ROUND, updated_at: null, done: false, answers: {} }, timer = 0;
const say = t => document.querySelector('#status').textContent = t;

function readable() {
  return cards.map((c, i) => {
    const a = state.answers[c.dataset.id] || {}, b = a.choice && c.querySelector(`[data-choice="${a.choice}"]`);
    return `## ${i + 1}. ${c.dataset.title}\n- answer: ${b ? b.textContent.trim() : '(none)'}\n- comment: ${a.comment || '(none)'}`;
  }).join('\n\n');
}
function paint() {
  for (const c of cards) {
    const a = state.answers[c.dataset.id] || {}, t = c.querySelector('[data-comment]');
    c.querySelectorAll('[data-choice]').forEach(b => b.setAttribute('aria-pressed', b.dataset.choice === a.choice));
    if (t && t !== document.activeElement) t.value = a.comment || '';
  }
}
async function save() {
  state.readable = readable();
  try {
    const r = await fetch('answers', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(state) });
    if (!r.ok) throw new Error(r.status);
    const j = await r.json(); say(`Saved ${j.at} to ${j.host}:${j.file}`); return true;
  } catch (e) { say(`Not saved (${e.message}). Your answers stay in this browser; use Copy as text.`); return false; }
}
function set(id, key, value) {
  (state.answers[id] ||= {})[key] = value;
  state.updated_at = new Date().toISOString();
  localStorage.setItem(PAGE, JSON.stringify(state));
  paint(); clearTimeout(timer); timer = setTimeout(save, 500);
}
document.addEventListener('click', e => {
  const b = e.target.closest('[data-choice]'); if (!b) return;
  const id = b.closest('.card').dataset.id, now = (state.answers[id] || {}).choice;
  set(id, 'choice', now === b.dataset.choice ? '' : b.dataset.choice);
});
document.addEventListener('input', e => {
  if (e.target.matches('[data-comment]')) set(e.target.closest('.card').dataset.id, 'comment', e.target.value);
});
document.querySelector('#send').onclick = async () => {
  clearTimeout(timer); state.done = true;
  if (await save()) say('Sent. You can go back to the conversation.'); else state.done = false;
};
document.querySelector('#copy').onclick = () => navigator.clipboard.writeText(readable()).then(() => say('Copied as text.'));

// Focus mode: light the card nearest the middle of the screen. CSS: body.focus .card:not(.lit) { opacity: .4 }
function light() {
  const mid = innerHeight * 0.42; let best = null, gap = Infinity;
  for (const c of cards) { const r = c.getBoundingClientRect(), d = r.top > mid ? r.top - mid : r.bottom < mid ? mid - r.bottom : 0; if (d < gap) { gap = d; best = c; } }
  cards.forEach(c => c.classList.toggle('lit', c === best));
}
addEventListener('scroll', () => requestAnimationFrame(light), { passive: true });
document.querySelector('#focus').onclick = () => document.body.classList.toggle('focus');

(async () => {   // resume from the newer of the server's copy and this browser's
  const there = await fetch('answers.json', { cache: 'no-store' }).then(r => r.ok ? r.json() : null).catch(() => null);
  const here = JSON.parse(localStorage.getItem(PAGE) || 'null');
  const best = [there, here].filter(s => s && s.page === PAGE).sort((a, b) => String(b.updated_at).localeCompare(String(a.updated_at)))[0];
  if (best) state = best;
  paint(); light();
})();
</script>
```

The page's `<body>` carries `data-page="plan-r<n>"` and `data-round="<n>"`, so a new round never
resumes an old round's answers.

## Serving

Run, in the background, from the work directory:

```sh
uv run <this skill's directory>/scripts/serve.py plan.page --until-sent
```

(`python3` works where there is one; the script uses only the standard library.) It takes port
8765, or the next free port above it, and prints a banner:

```
PORT 8766   serving /work/plan.page
  on this machine  http://localhost:8766/
  port forward     ssh -L 8766:localhost:8766 build-box.example.org   then open http://localhost:8766/
  public link      https://build-box.exe.xyz:8766/   (exe.dev: log in to the VM to open it)
  answers go to    /work/plan.page/answers.json
```

- **Port forwarding is the default.** It works from anywhere the user can ssh, and the banner
  always prints its line.
- **Use a public route when there is one.** The banner prints any link the host itself offers
  (today: an exe.dev VM's own HTTPS link, which only people who can log in to the VM can open).
  If a tunnel tool is installed, start it too and give its link, and say that anyone who has
  that link can open the page and answer. Never change a network's settings to get one.
- `--local` keeps the server on this machine only, with no public link.

Then tell the user, in the conversation, in a few lines: the port, every link, the ssh line, and
one line listing the round's questions. Put nothing else from the page in the conversation.

The round ends when the server exits (the user pressed Send), or when the user says in the
conversation that they are done. Then stop the server if it is still running, read
`answers.json` (its `readable` field first), and move the round into `round-<n>/`. A card left
unanswered is not an answer, and silence is never agreement.

## In the conversation

If the user would rather answer here, or no page can be served, ask the same cards in the same
order, one to three at a time. The conversation has no pictures or controls, so keep each card's
shape: one question, numbered choices with the boss's lean marked, and room for the user's own
words. Restate what you heard before building on it, and show what you mean with a short example
or a small table. The draft and the approval work the same way: show the same parts in the same
order, and wait for the go-ahead before writing anything.
