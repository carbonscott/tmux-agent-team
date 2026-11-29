#!/bin/bash
# Team tests for `nogoal`: what tests/accept/nogoal.sh does not cover. The sections of
# test_fixes.sh that held the converter's tests, the parts of references/goal.md that go and
# stay, and the pointers in SKILL.md, design.md, claude-code.md and test_gateway.sh.
. "$(dirname "$0")/../lib.sh"
cd "$REPO" || exit 1

# test_fixes.sh: sections T, V and L3 pass, and nothing in it builds a task from a contract
out=$(bash tests/team/test_fixes.sh T V L3 2>&1); rc=$?
[ $rc -eq 0 ] && ok "test_fixes.sh T V L3 exits 0" || no "test_fixes.sh T V L3 exits 0" "$out"
refute "test_fixes.sh T V L3 has no FAIL line" '^FAIL' echo "$out"
check "test_fixes.sh T runs T1 and T2" 'PASS  T1 .*' echo "$out"
check "and T2" 'PASS  T2 .*' echo "$out"
check "and V and L3" 'PASS  L3 .*' echo "$out"
refute "test_fixes.sh has no T3 and no section U" '"T3 |"U |want U' cat tests/team/test_fixes.sh
refute "test_fixes.sh names no contract fixture" 'contract\.json|accept/fixtures' cat tests/team/test_fixes.sh

# references/goal.md is removed
[ -e references/goal.md ] && no "references/goal.md is removed" || ok "references/goal.md is removed"

# SKILL.md and the other docs
refute "SKILL.md's Commands table has no converter row" -i 'turns a make-goal contract' cat SKILL.md
refute "nothing points to references/goal.md" 'references/goal\.md' cat SKILL.md README.md references/design.md references/claude-code.md
check "SKILL.md still documents boss.sh slash" 'boss\.sh slash <id>' cat SKILL.md
check "SKILL.md asks the boss to keep notes in BOSS.md" 'BOSS\.md' cat SKILL.md
refute "nothing says the converter was removed" -i 'no longer (converts|writes a task)|used to (convert|write)' cat SKILL.md README.md references/design.md references/claude-code.md

# test_gateway.sh: the comment, and its logic unchanged
check "test_gateway.sh's comment says what happens without task.attempted_if" 'Without it, every statement' cat template/harness/test_gateway.sh
check "test_gateway.sh still reads attempted_if" "get\('attempted_if'\)" cat template/harness/test_gateway.sh
finish
