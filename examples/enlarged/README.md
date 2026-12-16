# Enlarged example task: 15 statements

The template's example task (seven statements: roman, rle, base, primes, intervals, calc,
final) enlarged to fifteen, for a run with one lead and three helpers. Eight statements are
added; `final` stays last and still depends only on the six original ones. Each new statement
is a small standard-library module of the size of `rle` or `primes` (`semver` is the largest,
still smaller than `calc`, and can be split), with its own frozen test file. The check command, `attempted_if` and `allowed_paths` are the template's, unchanged.

## Use

```
cp -r template W
examples/enlarged/apply.sh W      # refuses if W/config.json is missing or W/central.git exists
```

Then edit `W/config.json`: set `agents` (suggested `["lead","h1","h2","h3"]`) and `budget_min`
(about 120), and go on with the normal setup steps. `apply.sh` only replaces `task/seed/`,
copies `install.sh` and `probe/` into `task/`, and sets the `task` block of `config.json`
from `config.task.json`.

## Files

- `seed/`: `STATEMENTS.md`, `kit/__init__.py`, `pytest.ini`, `.gitignore`, `tests/test_<name>.py` x 15
- `config.task.json`: the `task` block (all 15 statements, `final` last)
- `install.sh`, `probe/good|bad/kit/roman.py`: copies of the template's
- `apply.sh`: lays this task over a fresh copy of the template

## Statements

Original: roman, rle, base, primes, intervals, calc (the largest), then new ones, then final.

| Statement | Module | What |
|---|---|---|
| roman | `kit/roman.py` | Roman numerals, 1..3999, canonical only |
| rle | `kit/rle.py` | run-length encode / decode |
| base | `kit/base.py` | integer to / from base 2..36 |
| primes | `kit/primes.py` | primality, sieve, factorization |
| intervals | `kit/intervals.py` | merge and intersect closed integer intervals |
| calc | `kit/calc.py` | exact expression evaluator |
| semver | `kit/semver.py` | parse and compare semantic versions; `satisfies` for `~ ^ > >= < <= =` ranges with `||` |
| luhn | `kit/luhn.py` | Luhn check digit and test; ISBN-10 / ISBN-13 validation and conversion |
| wordwrap | `kit/wordwrap.py` | greedy word wrap, long words split |
| csvrow | `kit/csvrow.py` | parse and format one CSV line with quotes |
| toposort | `kit/toposort.py` | lexicographically smallest topological order, cycle detection |
| matrix | `kit/matrix.py` | exact determinant and inverse of square matrices |
| lru | `kit/lru.py` | `LRUCache` with eviction order |
| bits | `kit/bits.py` | popcount, Gray code, reverse bits in a width |
| final | `kit/final.py` | command language over the six original modules |
