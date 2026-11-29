#!/bin/bash
# Team tests for `task_checks`: what tests/accept/task_checks.sh does not cover, test_fixes.sh
# sections T (pre-launch probes) and L3 (boss.sh slash).
. "$(dirname "$0")/../lib.sh"
cd "$REPO" || exit 1

out=$(bash tests/team/test_fixes.sh T L3 2>&1); rc=$?
[ $rc -eq 0 ] && ok "test_fixes.sh T L3 exits 0" || no "test_fixes.sh T L3 exits 0" "$out"
check "and runs both sections" 'PASS  T1 .*' echo "$out"
check "and L3" 'PASS  L3 .*' echo "$out"
finish
