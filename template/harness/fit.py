"""What Claude Code shows of one hook's output, and how a long brief is split to fit it.
Shared by boss-hook.py (the boss) and rebrief.py (the agents).

Claude Code adds a SessionStart hook's plain stdout to the model's context up to 10,000 characters,
counted as JavaScript counts them: in UTF-16 code units, so a character outside the Basic
Multilingual Plane (most emoji) counts as two, an em dash as one. One unit over, and the model gets
none of it: only the path of a file that holds it and a preview of about 2,000 characters. The limit
holds for each hook on its own: four hooks of 9,500 units each, on one event, all arrived whole, in
the order they finished, not the order of the settings file (measured on Claude Code 2.1.350).

So a hook of the harness prints at most BUDGET units, and a brief longer than that is split into
parts, each printed by a hook of its own and labelled with its number.
"""
import re

LIMIT = 10000    # Claude Code's limit for one hook's output, in UTF-16 code units
BUDGET = 9000    # what a hook of the harness prints at most


def units(s):
    """s's length as Claude Code counts it: UTF-16 code units."""
    return len(s.encode("utf-16-le", "surrogatepass")) // 2


def head(s, room):
    """The longest start of s that is at most room units."""
    n = 0
    for i, ch in enumerate(s):
        n += 2 if ord(ch) > 0xFFFF else 1
        if n > room:
            return s[:i]
    return s


def clip(s, room, note):
    """s whole if it is at most room units; else its start, cut at a line end, then note: at most room units."""
    if units(s) <= room:
        return s
    h = head(s, max(0, room - units(note)))
    if "\n" in h:
        h = h[:h.rfind("\n") + 1]
    return h + note


def sections(text):
    """text split before each line that starts with "## ": joined, the pieces are text."""
    return [p for p in re.split(r"(?m)^(?=## )", text) if p]


def split(text, room):
    """text in parts of at most room units each; joined, the parts are text. A part ends before a
    "## " heading where the next section fits in a part of its own, else at a line end, else inside a
    line (one line longer than a part)."""
    room = max(2, room)
    parts, cur, n = [], "", 0

    def add(p, u):
        nonlocal cur, n
        if cur and n + u > room:
            parts.append(cur)
            cur, n = "", 0
        cur, n = cur + p, n + u

    for sec in sections(text):
        u = units(sec)
        if u <= room:               # a section that fits in a part is never split
            add(sec, u)
            continue
        for ln in sec.splitlines(True):
            u = units(ln)
            if u <= room:
                add(ln, u)
                continue
            while ln:               # a line longer than a part: fill the part, then go on in the next
                h = head(ln, room - n) if room - n > 1 else ""
                if not h:
                    parts.append(cur) if cur else None
                    cur, n = "", 0
                    h = head(ln, room)
                cur, n = cur + h, n + units(h)
                ln = ln[len(h):]
    if cur:
        parts.append(cur)
    return parts


def lines_of(parts, i, first=1):
    """(a, b): the lines of the whole text that parts[i] holds, counted from first."""
    a = first + sum(p.count("\n") for p in parts[:i])
    return a, a + parts[i].rstrip("\n").count("\n")
