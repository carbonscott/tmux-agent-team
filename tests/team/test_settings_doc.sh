#!/bin/bash
# Team tests for the settings reference: references/settings.md is exactly what conf.py
# generates, the registry's defaults are the ones the code falls back to, every key the
# template or the docs use is in the registry, boss.sh settings shows every key, and a key
# that is not in the registry is refused.
. "$(dirname "$0")/../lib.sh"
H=$REPO/template/harness

# --- the reference page is generated, never hand-edited
gen=$(cd "$REPO/template" && python3 harness/conf.py --reference)
[ "$gen" = "$(cat "$REPO/references/settings.md")" ] && ok "references/settings.md is what conf.py --reference prints" \
  || no "references/settings.md is what conf.py --reference prints (run: harness/py harness/conf.py --reference > ../references/settings.md)" \
        "$(diff <(echo "$gen") "$REPO/references/settings.md" | head -8)"
check "SKILL.md points to the reference"               'references/settings\.md'      cat "$REPO/SKILL.md"
check "README.md points to the reference"              'references/settings\.md'      cat "$REPO/README.md"

# --- every literal default in the code is the registry's: .get("<key>", <literal>) on a key of RUN or TASK
out=$(cd "$H" && python3 - <<'PY'
import ast, glob, os, conf
reg = {**{k: d for k, (d, _) in conf.RUN.items()}, **{k: d for k, (d, _) in conf.TASK.items()}}
# fields that share a setting's name but are not settings: a STALLED file's stall_min, and an
# archive's STATUS.txt line "sandbox: on|off"
skip = {("gateway.py", "stall_min"), ("report.py", "sandbox")}
seen, bad = 0, []
for f in sorted(glob.glob("*.py")):
    for n in ast.walk(ast.parse(open(f).read())):
        if (isinstance(n, ast.Call) and isinstance(n.func, ast.Attribute) and n.func.attr == "get"
                and len(n.args) == 2 and isinstance(n.args[0], ast.Constant) and n.args[0].value in reg):
            k = n.args[0].value
            if (f, k) in skip or reg[k] == conf.REQUIRED:
                continue
            try:
                v = ast.literal_eval(n.args[1])
            except ValueError:
                continue
            seen += 1
            if v != reg[k]:
                bad.append("%s:%d %s falls back to %r, the registry says %r" % (f, n.lineno, k, v, reg[k]))
print("checked %d" % seen); print("\n".join(bad))
PY
)
[ "$(sed -n 2,99p <<<"$out" | grep -c .)" = 0 ] && grep -q 'checked [1-9]' <<<"$out" \
  && ok "every literal default in harness/*.py is the registry's ($(head -1 <<<"$out"))" || no "every literal default in harness/*.py is the registry's" "$out"
eff=$(sed -n "s/.*get('effort') or '\([a-z]*\)'.*/\1/p" "$H/run-agent.sh")
ref=$(sed -n "s/.*get('seed_ref') or '\([A-Za-z]*\)'.*/\1/p" "$REPO/template/setup.sh")
reg=$(cd "$H" && python3 -c "import conf; print(conf.RUN['effort'][0], conf.TASK['seed_ref'][0])")
[ "$eff $ref" = "$reg" ] && ok "run-agent.sh and setup.sh fall back to the registry's effort and seed_ref ($reg)" \
  || no "run-agent.sh and setup.sh fall back to the registry's effort and seed_ref" "scripts: $eff $ref / registry: $reg"

# --- every key the template and SKILL.md's config table use is in the registry
mk_workdir lead h1
check "the template's config.json passes the check"   '^ok$'  sh -c "cd '$W' && python3 harness/conf.py --check && echo ok"
keys=$(awk '/^Settings in `config.json`/{on=1; next} on && /^#/{on=0} on' "$REPO/SKILL.md" | grep -oE '^\| `(task\.)?[a-z_]+`(, `(task\.)?[a-z_]+`)*' | grep -oE '`[a-z_.]+`' | tr -d '`' | sort -u)
missing=$(cd "$H" && python3 -c "
import conf, sys
known = set(conf.RUN) | set(conf.GROUPS) | {'task.' + k for k in conf.TASK}
print(' '.join(k for k in sys.argv[1].split() if k not in known))" "$keys")
[ "$(wc -w <<<"$keys")" -ge 20 ] && [ -z "$missing" ] && ok "every key in SKILL.md's config table is in the registry ($(wc -w <<<"$keys") keys)" || no "every key in SKILL.md's config table is in the registry" "missing: $missing"

# --- boss.sh settings shows every key, with its source
s=$(cd "$W" && harness/boss.sh settings 2>&1)
miss=$(cd "$H" && python3 -c "
import conf, sys
lines = sys.stdin.read().splitlines()
print(' '.join(k for k in list(conf.RUN) + list(conf.TASK) if not any(l.split()[:1] == [k] for l in lines)))" <<<"$s")
[ -z "$miss" ] && ok "boss.sh settings lists every top-level and task key" || no "boss.sh settings lists every top-level and task key" "missing: $miss"
check "a key left out shows its default, marked so"   'extra_readable_home_paths +\[default\] \[\]' echo "$s"
check "a key in config.json is marked config"         'budget_min +\[config \] '                    echo "$s"
check "each agent's resolved profile is shown"        '^profiles: lead=default\(web,subagents,skills\) h1=default'          echo "$s"

# --- a key not in the registry is refused, with the list
setcfg budgt_min 5
check "a misspelled top-level key is refused"         "no setting 'budgt_min' \(the settings: session, agents" sh -c "cd '$W' && python3 harness/conf.py --check"
check "and setup.sh stops"                            'fix the settings in config.json'             sh -c "cd '$W' && ./setup.sh"
mk_workdir lead h1
setcfg task.chekc '"true"'
check "a misspelled task key is refused"              "\"task\" has no setting 'chekc' \(the settings: statements" sh -c "cd '$W' && python3 harness/conf.py --check"

# --- the defaults now really are defaults: a config without them runs
mk_workdir lead h1
python3 - "$W/config.json" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c.pop("sql_timeout_s"); c.pop("db_cap_bytes"); json.dump(c, open(sys.argv[1], "w"))
PY
setup_wd && ok "setup.sh accepts a config without sql_timeout_s and db_cap_bytes" || no "setup.sh accepts a config without sql_timeout_s and db_cap_bytes"
start_gateway
check "the gateway serves the board with the default limits" '^1$' as lead team sql "SELECT 1"
stop_gateway
check "the briefs carry the default query timeout"   'statement.*5 s|5 s' sh -c "cd '$W' && python3 harness/render.py lead"

finish
