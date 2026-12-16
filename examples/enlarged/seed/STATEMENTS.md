# Statements

The goal is a small Python package, `kit`. There are fifteen statements. A statement
`<name>` is **done** when `kit/<name>.py` is on `main` and the frozen test file
`tests/test_<name>.py` passes in the merge job. Nothing else counts.

The test files are the exact statements; this page is a summary. Tests are frozen:
a merge request that changes anything other than `kit/<name>.py` (not `kit/__init__.py`)
is rejected. Standard library only. You may add helper modules (`kit/_something.py`).

| Statement | Module | Depends on |
|---|---|---|
| roman | `kit/roman.py` | nothing |
| rle | `kit/rle.py` | nothing |
| base | `kit/base.py` | nothing |
| primes | `kit/primes.py` | nothing |
| intervals | `kit/intervals.py` | nothing |
| calc | `kit/calc.py` | nothing (the largest one; can be split) |
| semver | `kit/semver.py` | nothing |
| luhn | `kit/luhn.py` | nothing |
| wordwrap | `kit/wordwrap.py` | nothing |
| csvrow | `kit/csvrow.py` | nothing |
| toposort | `kit/toposort.py` | nothing |
| matrix | `kit/matrix.py` | nothing |
| lru | `kit/lru.py` | nothing |
| bits | `kit/bits.py` | nothing |
| final | `kit/final.py` | roman, rle, base, primes, intervals, calc (the final theorem) |

## roman
- `to_roman(n: int) -> str` for 1..3999, else `ValueError`.
- `from_roman(s: str) -> int`. Only canonical upper-case numerals are accepted
  (`"IIII"`, `"IC"`, `"iv"`, `""` raise `ValueError`).

## rle
- `encode(s: str) -> str`: run-length encoding, `"aaabcc" -> "3a1b2c"`, `"" -> ""`.
  Input containing a digit raises `ValueError`.
- `decode(t: str) -> str`: inverse. Counts may have several digits (`"12a"`).
  Malformed input (`"a"`, `"3"`, `"0a"`, `"3a2"`) raises `ValueError`.

## base
- `to_base(n: int, b: int) -> str`: digits `0-9a-z`, lower case, `-` prefix for negatives.
- `from_base(s: str, b: int) -> int`: accepts upper or lower case and one leading `-`.
- `b` outside 2..36, an empty string, or a digit not valid in the base raises `ValueError`.

## primes
- `is_prime(n: int) -> bool` (False below 2).
- `primes_upto(n: int) -> list[int]`: all primes <= n.
- `factorize(n: int) -> list[tuple[int, int]]`: `(prime, exponent)` ascending;
  `factorize(1) == []`; `n < 1` raises `ValueError`.

## intervals
Closed integer intervals as `(lo, hi)` tuples; `lo > hi` raises `ValueError`.
- `merge(xs) -> list[tuple[int, int]]`: sorted union; intervals that overlap or share an
  endpoint are joined (`(1,4),(4,5) -> (1,5)`), but `(1,2),(3,4)` stay separate.
- `intersect(xs, ys) -> list[tuple[int, int]]`: sorted intersection of the two unions.

## calc
`evaluate(expr: str, env: dict | None = None) -> fractions.Fraction`, exact arithmetic.
- Literals: integers and decimals (`12`, `1.5`). Names: `[A-Za-z_][A-Za-z0-9_]*`, looked up in `env`.
- Operators, lowest to highest: `+ -`, `* /`, unary `+ -`, `^` (right-associative; the
  exponent must be an integer; `-2^2 == -4`, `2^-1 == 1/2`). Parentheses. Whitespace is ignored.
- Functions: `abs(x)`, `min(a, ...)`, `max(a, ...)` (min/max need at least one argument).
- `CalcError` (a subclass of `ValueError`) for syntax errors, unknown names or functions,
  wrong argument counts, division by zero, and non-integer exponents.

## semver
Semantic versions per semver 2.0.0 as strings `MAJOR.MINOR.PATCH[-PRERELEASE][+BUILD]`.
- `parse(s: str) -> tuple`: returns `(major, minor, patch, prerelease, build)`: three `int`s, then
  two tuples of `str` identifiers (empty tuples when absent):
  `parse("1.2.3-alpha.1+b.2") == (1, 2, 3, ("alpha", "1"), ("b", "2"))`, `parse("1.0.0") == (1, 0, 0, (), ())`.
- Grammar (ASCII only, no surrounding whitespace, no `v` prefix): MAJOR, MINOR and PATCH are `0` or digits
  without a leading zero. PRERELEASE is dot-separated, non-empty identifiers of `[0-9A-Za-z-]`; an identifier
  of only digits must have no leading zero (`1.0.0-01` is invalid, `1.0.0-0a` and `1.0.0-a-b` are valid). BUILD is
  dot-separated, non-empty identifiers of `[0-9A-Za-z-]`; leading zeros are allowed there. The `+` starts the
  build part; the first `-` after PATCH starts the pre-release part (so `1.0.0+x-y` has build `("x-y",)`).
  Anything else (`"1.2"`, `"1.2.3.4"`, `"01.2.3"`, `"1.2.3-"`, `"1.2.3+"`, `"1.2.3-a..b"`, `" 1.2.3"`, `""`, ...)
  raises `ValueError`.
- `compare(a: str, b: str) -> int`: `-1`, `0` or `1` by precedence (semver 2.0.0 section 11). Major, minor, patch
  are compared numerically; a version with a pre-release is lower than the same version without one; two
  pre-releases are compared identifier by identifier from the left: two numeric identifiers numerically,
  two alphanumeric ones in ASCII order, a numeric identifier is lower than an alphanumeric one; if all
  identifiers of the shorter list equal the start of the longer, the shorter is lower. Build metadata is
  ignored (`compare("1.0.0+a", "1.0.0+b") == 0`). An invalid argument raises `ValueError`.
- `satisfies(version: str, rng: str) -> bool`. `version` is a valid version (else `ValueError`). `rng` is one or
  more comparator sets separated by `||`; it is satisfied if any set is. A set is one or more comparators
  separated by whitespace (spaces or tabs); all must hold. A comparator is an optional operator, attached
  to a full version with no space between (`>=1.0.0`, not `>= 1.0.0`). Whitespace around `||` is ignored.
  Operators: `>`, `>=`, `<`, `<=`, `=` (or none: equality by precedence), and
  - `~V`: `>= V` and `< MAJOR.(MINOR+1).0`;
  - `^V`: `>= V` and `<` the next version that changes the left-most non-zero of MAJOR.MINOR.PATCH:
    `^1.2.3` is `>=1.2.3 <2.0.0`, `^0.2.3` is `>=0.2.3 <0.3.0`, `^0.0.3` is `>=0.0.3 <0.0.4`.
  All comparisons use plain precedence from `compare`; pre-releases get no special treatment
  (`1.2.3-beta` satisfies `<1.2.3`, and `2.0.0-alpha` satisfies `^1.2.3`). A malformed range (an empty range,
  an empty set as in `"1.0.0 ||"`, an operator separated from its version, an unknown operator such as `==`
  or `!=`, an invalid version in a comparator) raises `ValueError`.

## luhn
Luhn check digits and ISBN checks. Digits are the ASCII characters `0-9`; strings are never stripped
(no spaces or hyphens are accepted anywhere in this module).
- `check_digit(payload: str) -> int`: the digit `0-9` that, appended to `payload`, makes the number pass the Luhn
  test. `check_digit("7992739871") == 3`. An empty `payload` or one with a non-digit raises `ValueError`.
- `is_valid(number: str) -> bool`: Luhn test: from the right, double every second digit (the second, fourth, ...),
  subtract 9 from any result over 9, and the sum must be divisible by 10. `is_valid("79927398713")` is `True`.
  Returns `False` (does not raise) for anything that is not a string of at least two digits.
- `isbn_valid(s: str) -> bool`: `True` for a valid ISBN-10 (10 characters: nine digits then a digit or upper-case
  `X`; the sum of `(10 - i) * value` over positions `i = 0..9`, with `X` worth 10, is divisible by 11) or a valid
  ISBN-13 (13 digits; the sum of the digits, weighted 1, 3, 1, 3, ... from the left, is divisible by 10).
  Anything else (wrong length, hyphens, lower-case `x`, `X` anywhere but last in an ISBN-10) is `False`, never an error.
- `isbn_convert(s: str) -> str`: converts a valid ISBN-10 to the ISBN-13 `"978" + s[:9] + check digit`, and a
  valid ISBN-13 that starts with `978` to the ISBN-10 made of its digits 4 to 12 plus the ISBN-10 check
  character (`X` for 10). `isbn_convert("0306406152") == "9780306406157"`. An invalid ISBN, or an ISBN-13 starting
  with anything but `978` (e.g. `979`), raises `ValueError`.

## wordwrap
- `wrap(text: str, width: int) -> list[str]`: greedy word wrap. Words are the maximal runs of non-whitespace
  characters of `text` (whitespace: what `str.isspace()` accepts); all whitespace (spaces, tabs, newlines) only separates words and is collapsed, so
  lines never start or end with a space and consecutive words on a line are joined by exactly one space.
  A word goes on the current line if the line stays at most `width` characters long, else it starts a new line.
  A word longer than `width` is first put on a new line (the current line, if any, ends before it) and is cut into
  pieces of `width` characters (the last piece may be shorter); every piece except the last is a line of its own,
  and the last piece becomes the current line, which later words may join if they fit:
  `wrap("abcdefghi k", 4) == ["abcd", "efgh", "i k"]`, `wrap("abcdefghij kl", 4) == ["abcd", "efgh", "ij", "kl"]`.
  Text with no words gives `[]`. `width < 1` raises `ValueError`, also for text with no words.
- `fill(text: str, width: int) -> str`: the lines of `wrap` joined with `"\n"` (no trailing newline; `""` for no words).

## csvrow
One CSV line, comma-separated.
- `parse_row(line: str) -> list[str]`: a field is unquoted (any characters except `,` and `"`) or quoted. A quoted
  field starts with `"`, may contain commas, and ends at the first `"` that is not part of a doubled `""` (which
  stands for one literal `"`). Whitespace is never stripped. `parse_row("")` is `[""]` (one empty field), `"a,"` gives
  `["a", ""]`, `'""'` gives `[""]`, `'"a,b",c'` gives `["a,b", "c"]`, `'"say ""hi"""'` gives `['say "hi"']`.
  `ValueError` for: a quote that is never closed; any character after a closing quote other than `,` or the end
  of the line (`'"a"b'`); a `"` inside an unquoted field (`'a"b'`, `'a, "b"'`); a `"\n"` or `"\r"` anywhere in `line`.
- `format_row(fields: list[str]) -> str`: joins the fields (a list, or a tuple) with `,`. A field containing `,` or `"` is written in
  quotes with each `"` doubled; every other field (including `""` and fields with spaces) is written as it is.
  An empty list, or a field containing `"\n"` or `"\r"`, raises `ValueError`.
  For every non-empty list of strings without line breaks, `parse_row(format_row(fields)) == fields`.

## toposort
Dependency graphs as a `dict` mapping a node (a `str`) to a collection of the nodes that must come before it.
A node that only appears inside such a collection is a node too, with no dependencies of its own.
Repeated entries in a collection are harmless.
- `toposort(graph: dict) -> list[str]`: every node exactly once, each after all its dependencies. Among all valid
  orders, return the lexicographically smallest: at every step output the smallest (Python `str` order) node
  whose dependencies are all already output. `toposort({}) == []`. A cycle, including a node depending
  on itself, raises `ValueError`. The argument is not modified.
- `has_cycle(graph: dict) -> bool`: `True` iff `toposort(graph)` would raise `ValueError`.

## matrix
Square matrices as lists of rows (lists) of `int` or `fractions.Fraction`; arithmetic is exact.
- `det(m) -> fractions.Fraction`: the determinant (`det([[7]]) == 7`; `0` for a singular matrix).
- `inverse(m) -> list[list[fractions.Fraction]]`: the inverse, as a list of rows of `Fraction`s.
- `ValueError` for an empty matrix (`[]`), a matrix whose rows are not all as long as the matrix is tall (non-square or ragged),
  and, for `inverse` only, a singular matrix. The argument is never modified.

## lru
`LRUCache(capacity: int)`: a least-recently-used cache. `capacity < 1` raises `ValueError`.
- `put(key, value)`: stores the value and makes `key` the most recently used (also when it was already present, which
  replaces the value and never evicts). If the cache then holds more than `capacity` keys, the least recently used key is evicted.
- `get(key, default=None)`: the stored value, and `key` becomes the most recently used; a missing key returns
  `default` and changes nothing.
- `len(cache)`: the number of keys held. `key in cache`: membership; it does not change the order of use.
- `keys() -> list`: the keys from least to most recently used.
Keys are any hashable values.

## bits
Non-negative integers as bit patterns.
- `popcount(n: int) -> int`: the number of 1 bits in `n`.
- `gray(n: int) -> int`: the reflected binary Gray code of `n` (`n ^ (n >> 1)`): `gray(0..7) == 0, 1, 3, 2, 6, 7, 5, 4`.
- `ungray(g: int) -> int`: the inverse, `ungray(gray(n)) == n`.
- `reverse_bits(n: int, width: int) -> int`: write `n` as exactly `width` bits (with leading zeros), reverse them, and
  read the result as an integer: `reverse_bits(1, 4) == 8`, `reverse_bits(0b1011, 8) == 0b11010000`.
- `ValueError` for a negative `n`, `g`, for `width < 1`, and for an `n` that does not fit in `width` bits (`n >= 2**width`).

## final
`run(script: str) -> list[str]`: a line-oriented command language. One output string per
command line. Blank lines and lines starting with `#` produce nothing. Each line is stripped,
then split at the first space into a command and its argument text. Any failure
(unknown command, bad arguments, any `ValueError`) yields the string `"error"`.

| Command | Output |
|---|---|
| `roman N` | `to_roman(N)` |
| `unroman S` | `from_roman(S)` as decimal |
| `rle TEXT` / `unrle TEXT` | `encode` / `decode` of the argument text, inner spaces kept |
| `base N B` / `unbase S B` | `to_base(N, B)` / `from_base(S, B)` as decimal |
| `factor N` | `"2^3 * 3^2 * 5"` (exponent 1 is omitted; `factor 1` gives `"1"`) |
| `merge a-b c-d ...` | merged intervals as `"1-6 8-10"` (non-negative integers) |
| `calc EXPR` | the value, as `"7"` or `"5/2"` |
| `let NAME = EXPR` | stores a variable for later `calc`/`let` lines in the same run; outputs `"NAME = value"` |

Variables do not survive between calls to `run`.
