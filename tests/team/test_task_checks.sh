#!/bin/bash
# Team tests for `task_checks`: what tests/accept/task_checks.sh does not cover. test_fixes.sh
# sections T and L3, the boss.sh slash docs, and test_gateway.sh's handling of attempted_if.
. "$(dirname "$0")/../lib.sh"
cd "$REPO" || exit 1

# test_fixes.sh: sections T and L3 pass
out=$(bash tests/team/test_fixes.sh T L3 2>&1); rc=$?
[ $rc -eq 0 ] && ok "test_fixes.sh T L3 exits 0" || no "test_fixes.sh T L3 exits 0" "$out"
refute "test_fixes.sh T L3 has no FAIL line" '^FAIL' echo "$out"
check "test_fixes.sh T runs T1 and T2" 'PASS  T1 .*' echo "$out"
check "and T2" 'PASS  T2 .*' echo "$out"
check "and L3" 'PASS  L3 .*' echo "$out"

# SKILL.md
check "SKILL.md documents boss.sh slash" 'boss\.sh slash <id>' cat SKILL.md

# test_gateway.sh: the comment, and its logic
check "test_gateway.sh's comment says what happens without task.attempted_if" 'Without it, every statement' cat template/harness/test_gateway.sh
check "test_gateway.sh reads attempted_if" "get\('attempted_if'\)" cat template/harness/test_gateway.sh
finish
