#!/bin/bash
# Smoke test of the planning page server (scripts/serve.py, the skill's own copy of make-goal's):
# it serves the sample page from a temp dir on a free port, takes one answer posted the way the
# page's JavaScript posts it, saves answers.json, and exits when Send (done: true) comes.
# Needs no network (the server listens on this machine only) and no tmux or claude.
. "$(dirname "$0")/../lib.sh"
SERVE=$REPO/scripts/serve.py SAMPLE=$REPO/scripts/sample.page/index.html
T=$(mktemp -d "${TMPDIR:-/tmp}/tat-pages.XXXXXX"); TOPS+=("$T"); trap cleanup EXIT
SRV=
stop_server() { [ -n "$SRV" ] && kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null; SRV=; }
cleanup() { stop_server; local t; for t in "${TOPS[@]}"; do rm -rf "$t"; done; }

mkdir -p "$T/plan.page"; cp "$SAMPLE" "$T/plan.page/index.html"
PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
python3 "$SERVE" "$T/plan.page" --local --until-sent --port "$PORT" > "$T/serve.out" 2>&1 & SRV=$!
wait_for 10 grep -q '^PORT ' "$T/serve.out"
PORT=$(sed -n 's/^PORT \([0-9]*\).*/\1/p' "$T/serve.out")
check "the server prints its banner with the port and the answers file" "^PORT $PORT +serving .*plan.page" cat "$T/serve.out"
check "the banner gives a port-forward line" 'ssh -L [0-9]+:localhost:[0-9]+' cat "$T/serve.out"
check "the banner says where answers go" 'answers go to +.*plan.page/answers.json' cat "$T/serve.out"
check "the page is served" 'data-page="sample-r1"' curl -s "http://localhost:$PORT/"
check "the page posts to the relative URL the server takes" "fetch\('answers', *\{ *method: 'POST'" cat "$SAMPLE"

# One answer, built and posted exactly as the page's script does: POST /answers, JSON body of the
# whole state (page, round, updated_at, done, answers, readable), Content-Type application/json,
# and the Origin header a browser adds to a same-origin POST. readable has the page's own format.
post() { python3 - "$PORT" "$SAMPLE" "$1" <<'PY'
import json, re, sys, urllib.request
port, sample, done = sys.argv[1], open(sys.argv[2]).read(), sys.argv[3] == "true"
card = re.search(r'<section class="card" data-id="([^"]+)" data-title="([^"]+)"', sample)
cid, title = card.groups()
label = re.search(r'<button data-choice="lean">([^<]*)</button>', sample).group(1).strip()
comment = "the list is short"
state = {"page": "sample-r1", "round": 1, "updated_at": "2026-12-16T10:00:00.000Z", "done": done,
         "answers": {cid: {"choice": "lean", "comment": comment}},
         "readable": f"## 1. {title}\n- answer: {label}\n- comment: {comment}"}
req = urllib.request.Request(f"http://localhost:{port}/answers", data=json.dumps(state).encode(),
                             headers={"Content-Type": "application/json", "Origin": f"http://localhost:{port}"})
print(urllib.request.urlopen(req).read().decode())
PY
}
REPLY=$(post false); echo "reply: $REPLY"
check "the server says it saved the answer and the round is not done" '"saved": true, "done": false' echo "$REPLY"
echo "--- $T/plan.page/answers.json ---"; cat "$T/plan.page/answers.json"; echo
check "answers.json holds the round" '"round": 1' cat "$T/plan.page/answers.json"
python3 - "$T/plan.page/answers.json" > "$T/fields.out" 2>&1 <<'PY' && ok "answers.json has page, round, updated_at, done false, the card's choice and comment, and readable" || no "answers.json fields" "$(cat "$T/fields.out")"
import json, sys
a = json.load(open(sys.argv[1]))
assert a["page"] == "sample-r1" and a["round"] == 1, a
assert a["updated_at"] and a["done"] is False, a
assert a["answers"]["budget"] == {"choice": "lean", "comment": "the list is short"}, a
r = a["readable"]
assert r.startswith("## 1. How long should the run be allowed to take?"), r
assert "- answer: 45 minutes (my lean)" in r and "- comment: the list is short" in r, r
PY
check "answers.log keeps the line as received" '"received_at": "[0-9T:Z-]+", "body": ' cat "$T/plan.page/answers.log"
kill -0 "$SRV" 2>/dev/null && ok "the server keeps running until Send" || no "the server keeps running until Send"

check "an answer from another origin is refused" '403' curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Origin: http://evil.example' -H 'Content-Type: application/json' -d '{}' "http://localhost:$PORT/answers"
check "a body that is not JSON is refused" '400' curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' -d 'nope' "http://localhost:$PORT/answers"
check "a post anywhere but /answers is refused" '404' curl -s -o /dev/null -w '%{http_code}' -X POST -d '{}' "http://localhost:$PORT/elsewhere"

REPLY=$(post true); echo "reply: $REPLY"
check "Send (done: true) is acknowledged" '"saved": true, "done": true' echo "$REPLY"
check "answers.json now says done" '"done": true' cat "$T/plan.page/answers.json"
check "the server printed SENT" '^SENT ' cat "$T/serve.out"
wait_for 5 sh -c "! kill -0 $SRV 2>/dev/null" && ok "with --until-sent the server exits once Send arrives" || no "with --until-sent the server exits once Send arrives"
stop_server
finish
