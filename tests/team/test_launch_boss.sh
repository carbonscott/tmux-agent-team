#!/bin/bash
# launch_boss: harness/launch-boss.sh hands a planned run to a boss session of its own. It arms the
# boss's notes (boss.settings.json: a SessionStart hook for startup, compact, resume and clear), starts
# `claude --name boss-<session> --remote-control boss-<session> --settings <that file> -- <first message>`
# in the tmux session boss-<session>, in the work directory, and waits for the hook's own record of the
# start. The stub tmux starts nothing: the tests read what it was asked to run, and play the start by
# running the real hook command from boss.settings.json, as Claude Code would.
. "$(dirname "$0")/../lib.sh"
sess() { python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['session'])" "$1/config.json"; }
mk_workdir lead h1; setup_wd; S=$(sess "$W"); B=boss-$S
LB="$W/harness/launch-boss.sh"
# play Claude Code starting the session: after $1 seconds, run every hook from boss.settings.json for source startup
# (the live hook, then one per part of the brief), as Claude Code would
play_start() { ( sleep "$1"; python3 -c "import json; [print(x['command']) for x in json.load(open('$W/boss.settings.json'))['hooks']['SessionStart'][1]['hooks']]" |
  while read -r c; do echo '{"session_id": "boss-test", "source": "startup", "hook_event_name": "SessionStart"}' | sh -c "$c"; done > "$STUB_DIR/hook.out" ) & }
reset_stub() { rm -rf "$STUB_DIR/session" "$STUB_DIR/pane" "$STUB_DIR/panes" "$STUB_DIR/calls.log"; }

# refused without notes; nothing started
out=$(bash "$LB" 2>&1); rc=$?
check "without BOSS.md it is refused and says what to write" "^\[$S\] refused: no notes file at $W/BOSS.md\. Write the brief into it first .* team: $W\$" echo "$out"
[ $rc -eq 1 ] && ok "and exits 1" || no "and exits 1" "rc=$rc"
refute "and starts nothing" 'new-session' cat "$STUB_DIR/calls.log"
out=$(bash "$LB" --bogus 2>&1); rc=$?
check "an unknown option is refused with the usage line" "refused: unknown option --bogus" echo "$out"
[ $rc -eq 1 ] && ok "and exits 1 too" || no "and exits 1 too" "rc=$rc"

cat > "$W/BOSS.md" <<EOF
# BOSS.md

team: $W

## Why this run exists
MARKER-approved-plan: the user approved this plan in the planning session.

## Log
- 10:00 planned and set up (planning session)
EOF

# the default start: armed, named, Remote Control, the skill's first message, confirmed by the hook's record
reset_stub; echo "some screen of a starting session" > "$STUB_DIR/pane"; play_start 2
out=$(BOSS_START_WAIT_S=15 bash "$LB" 2>&1); rc=$?
[ $rc -eq 0 ] && ok "a start confirmed by the hook exits 0" || no "a start confirmed by the hook exits 0" "rc=$rc $out"
check "it arms the notes first" "^\[$S\] wrote $W/boss.settings.json: SessionStart hooks" echo "$out"
refute "without the arm-boss hint to start claude by hand" 'start the boss session with:' echo "$out"
refute "nor its hint to run launch-boss.sh (this is launch-boss.sh)" 'or hand the run to a new boss session' echo "$out"
check "boss.settings.json has the hook for startup, compact, resume and clear" '^compact,startup,resume,clear .*/harness/boss-hook\.py .*/BOSS\.md$' python3 -c "
import json; h = json.load(open('$W/boss.settings.json'))['hooks']['SessionStart']
print(','.join(e['matcher'] for e in h), h[0]['hooks'][0]['command'])"
nl=$(grep 'new-session' "$STUB_DIR/calls.log")
check "the tmux session is boss-<session>, in the work directory" "new-session -d -s $B -x 200 -y 50 -c $W " echo "$nl"
check "claude is named boss-<session>, with Remote Control under the same name" "claude --name $B --remote-control $B --settings $W/boss.settings.json -- " echo "$nl"
check "its first message loads the skill and says the plan is approved" '-- /tmux-agent-team\\ You\\ are\\ the\\ boss\\ of\\ the\\ team\\ in\\ .*approved.*Do\\ not\\ plan\\ again' echo "$nl"
check "and to go on from step 4 before the launch" 'before\\ the\\ launch\\ that\\ is\\ step\\ 4\\,\\ Test\\ before\\ launch' echo "$nl"
check "the hook ran at the start and printed the notes" 'MARKER-approved-plan' cat "$STUB_DIR/hook.out"
check "with the team's status line" "^\[$S\] " cat "$STUB_DIR/hook.out"
check "and its record says startup" '"source": "startup", "session": "boss-test"' tail -1 "$W/boss-hook.jsonl"
check "the script says the session is up and the hooks printed the notes" "^\[$S\] the boss session is up, and its SessionStart hooks printed BOSS.md" echo "$out"
check "it says how to attach" "^\[$S\]   attach: tmux attach -t $B\$" echo "$out"
check "and that the boss session has the run now" "the boss session has the run now" echo "$out"

# a second boss for the same team is refused
out=$(bash "$LB" 2>&1); rc=$?
check "a running boss session is not started twice" "the tmux session $B already exists" echo "$out"
[ $rc -eq 3 ] && ok "and that exits 3" || no "and that exits 3" "rc=$rc"

# options: --no-rc, --prompt, claude's own arguments after --, a private tmux server
reset_stub; play_start 2
out=$(BOSS_TMUX_SOCKET=bossproof BOSS_START_WAIT_S=15 bash "$LB" --no-rc --prompt "PROMPT-MARKER go on" -- --permission-mode auto 2>&1); rc=$?
nl=$(grep 'new-session' "$STUB_DIR/calls.log")
[ $rc -eq 0 ] && ok "with options it starts too" || no "with options it starts too" "rc=$rc $out"
check "BOSS_TMUX_SOCKET puts it on a private server" "^tmux -L bossproof new-session -d -s $B " echo "$nl"
refute "--no-rc leaves Remote Control off" 'remote-control' echo "$nl"
check "claude's own arguments come before the message" "--settings $W/boss.settings.json --permission-mode auto -- PROMPT-MARKER\\\\ go\\\\ on" echo "$nl"

# the folder-trust prompt: left to the user without --trust; answered (on the Yes line only) with it
TRUST_NO=$'Do you trust the files in this folder?\n   Quick safety check: is this a project you created or one you trust? Yes, I trust this folder\n ❯ 2. No, exit\n   1. Yes, I trust this folder'
TRUST_YES=$'Do you trust the files in this folder?\n   Quick safety check: is this a project you created or one you trust? Yes, I trust this folder\n ❯ 1. Yes, I trust this folder\n   2. No, exit'
reset_stub; printf '%s\n' "$TRUST_YES" > "$STUB_DIR/pane"
out=$(BOSS_START_WAIT_S=15 bash "$LB" 2>&1); rc=$?
[ $rc -eq 4 ] && ok "at the trust prompt without --trust it exits 4" || no "at the trust prompt without --trust it exits 4" "rc=$rc $out"
check "and tells the user to attach and choose" "is waiting at Claude Code's folder-trust prompt for $W" echo "$out"
refute "and answers nothing" 'send-keys' cat "$STUB_DIR/calls.log"
reset_stub; mkdir -p "$STUB_DIR/panes"
printf '%s\n' "$TRUST_NO" > "$STUB_DIR/panes/1"; printf '%s\n' "$TRUST_YES" > "$STUB_DIR/panes/2"; echo "the session" > "$STUB_DIR/panes/3"
play_start 4
out=$(BOSS_START_WAIT_S=20 bash "$LB" --trust 2>&1); rc=$?
[ $rc -eq 0 ] && ok "with --trust it answers and starts" || no "with --trust it answers and starts" "rc=$rc $out"
check "it moved the cursor off No before answering" "send-keys -t =$B: Down" cat "$STUB_DIR/calls.log"
check "then pressed Enter once, on the Yes line" '^1$' sh -c "grep -c 'send-keys -t =$B: Enter' '$STUB_DIR/calls.log'"
check "and says it answered" "answered yes to the folder-trust prompt \(--trust\)" echo "$out"

# no confirmation: the session quit, or the hook never ran
reset_stub; printf 'Error: something\n[claude exited; shell kept open]\n' > "$STUB_DIR/pane"
out=$(BOSS_START_WAIT_S=10 bash "$LB" 2>&1); rc=$?
[ $rc -eq 5 ] && ok "a session that quit exits 5" || no "a session that quit exits 5" "rc=$rc $out"
check "and shows the last screen" 'claude exited' echo "$out"
reset_stub; echo "a session without the hook" > "$STUB_DIR/pane"
out=$(BOSS_START_WAIT_S=3 bash "$LB" 2>&1); rc=$?
[ $rc -eq 5 ] && ok "no startup record in time exits 5" || no "no startup record in time exits 5" "rc=$rc $out"
check "and says which record it waited for" "could not confirm that $B started: no startup line in $W/boss-hook.jsonl" echo "$out"

# notes kept elsewhere; no claude on PATH
reset_stub; mkdir -p "$TOP/notes"; printf '# elsewhere\nteam: %s\nMARKER-elsewhere\n' "$W" > "$TOP/notes/BOSS.md"
( sleep 2; python3 -c "import json; [print(x['command']) for x in json.load(open('$TOP/notes/boss.settings.json'))['hooks']['SessionStart'][1]['hooks']]" |
  while read -r c; do echo '{"source": "startup"}' | sh -c "$c"; done > "$STUB_DIR/hook.out" ) &
out=$(BOSS_START_WAIT_S=15 bash "$LB" --notes "$TOP/notes/BOSS.md" 2>&1); rc=$?
[ $rc -eq 0 ] && ok "--notes elsewhere starts" || no "--notes elsewhere starts" "rc=$rc $out"
check "with the settings beside those notes" "--settings $TOP/notes/boss.settings.json" grep new-session "$STUB_DIR/calls.log"
check "and the hook printed them" 'MARKER-elsewhere' cat "$STUB_DIR/hook.out"
reset_stub; mkdir -p "$TOP/onlytmux"; ln -sf "$REPO/tests/stubs/tmux" "$TOP/onlytmux/tmux"
out=$(PATH="$TOP/onlytmux:/usr/bin:/bin" bash "$LB" 2>&1); rc=$?
[ $rc -eq 2 ] && ok "without claude on PATH it exits 2" || no "without claude on PATH it exits 2" "rc=$rc $out"
check "and says so" 'claude not found on PATH' echo "$out"

# the docs
check "SKILL.md hands the run over with launch-boss.sh" 'harness/launch-boss.sh' cat "$REPO/SKILL.md"
check "SKILL.md says the boss session takes the run from step 4" 'from step 4' cat "$REPO/SKILL.md"
check "boss.sh's arm-boss names launch-boss.sh" 'launch-boss.sh' bash "$W/harness/boss.sh" help
wait
finish
