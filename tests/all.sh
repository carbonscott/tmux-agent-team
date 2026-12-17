#!/bin/bash
# The whole suite, one run per file: tests/regress.sh, then every file under tests/team and
# tests/accept.   usage: tests/all.sh [name-pattern]
# Prints one line per run and, last, the summary: "suite: N runs, M with a failure (commit <sha>)".
# With a pattern (a grep -E expression) only the runs whose path matches it are made.
# Each run's output is kept in .check-cache/all/<run>.log. The exit status is 0 only if no run failed.
set -u
cd "$(dirname "$0")/.." || exit 1
pat=${1:-.}
mkdir -p .check-cache/all
runs=0; bad=0; failed=""
for f in tests/regress.sh tests/team/test_*.sh tests/accept/*.sh; do
  [ -f "$f" ] || continue
  grep -qE -- "$pat" <<<"$f" || continue
  case "$f" in tests/regress.sh) limit=600;; tests/accept/*) limit=600;; *) limit=1800;; esac
  name=$(sed 's#^tests/##; s#/#-#g; s#\.sh$##' <<<"$f"); log=.check-cache/all/$name.log
  start=$(date +%s)
  timeout "$limit" bash "$f" > "$log" 2>&1; rc=$?
  runs=$((runs + 1)); took=$(( $(date +%s) - start ))
  last=$(tail -1 "$log")
  if [ $rc -eq 0 ] && grep -qE '^[0-9]+ passed, 0 failed$' <<<"$last"; then
    printf 'ok    %-34s %s (%d s)\n' "$f" "$last" "$took"
  else
    bad=$((bad + 1)); failed="$failed $f"
    printf 'FAIL  %-34s exit %s: %s (%d s)\n' "$f" "$rc" "$last" "$took"
    grep -A4 '^FAIL' "$log" | head -20 | sed 's/^/        /'
  fi
done
sha=$(git rev-parse --short HEAD 2>/dev/null || echo unknown)
[ -z "$(git status --porcelain 2>/dev/null)" ] || sha="$sha, with uncommitted changes"
[ $bad -eq 0 ] || echo "failed:$failed"
echo "suite: $runs runs, $bad with a failure (commit $sha)"
[ $bad -eq 0 ]
