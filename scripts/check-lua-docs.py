#!/usr/bin/env python3
"""Check that every named Lua function is documented with LuaLS annotations.

A named function is a function statement (`function M.x(...)`,
`function M:x(...)`, `local function x(...)`) or a function assigned to a
name at the start of a line (`M.x = function(...)`, `local x = function`).
Anonymous functions passed inline as arguments are exempt.

Every named function must be preceded directly by a block such as:

    --- What the function does.
    ---
    ---@param name type What the parameter is used for.
    ---@return type description   (only when the function returns a value)

Rules: a summary line; one `---@param` per parameter in order of
declaration (`self` is implicit for `:` methods; `...` is documented as
`---@param ... type`); no `---@param` for names that are not parameters;
`---@return` exactly when the function body returns a value.

Usage: check-lua-docs.py [FILE...]   (default: all tracked .lua files)
"""
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEFINITION = re.compile(
    r"^\s*(?:local\s+)?function\s+(?P<name>[A-Za-z_][\w.:]*)\s*\("
    r"|^\s*(?:local\s+)?(?P<target>[A-Za-z_][\w.]*(?:\[[^\]]+\])?)\s*=\s*function\s*\("
)
PLACEHOLDERS = ("TODO", "FIXME", "Description.", "Parameter.")
LONG_OPEN = re.compile(r"\[(=*)\[")
NAME = re.compile(r"[A-Za-z_]\w*")
OPENERS = {"function", "do", "if", "repeat"}
CLOSERS = {"end", "until"}
NO_VALUE_AFTER_RETURN = {"end", "else", "elseif", "until", ";", None}


def tracked():
    out = subprocess.run(["git", "ls-files", "*.lua"], cwd=ROOT, check=True,
                         capture_output=True, text=True).stdout.split()
    # Third-party code under test/vendor keeps its upstream comments.
    return [ROOT / p for p in out if not p.startswith("test/vendor/")]


def tokens(src):
    """Yield (line, kind, text) for code tokens; comments are skipped."""
    i, line, n = 0, 1, len(src)
    while i < n:
        c = src[i]
        if c == "\n":
            line += 1
            i += 1
        elif c.isspace():
            i += 1
        elif src.startswith("--", i):
            m = LONG_OPEN.match(src, i + 2)
            if m:
                end = src.index("]" + m.group(1) + "]", m.end())
                line += src.count("\n", i, end)
                i = end + len(m.group(1)) + 2
            else:
                j = src.find("\n", i)
                i = n if j < 0 else j
        elif c == "[" and LONG_OPEN.match(src, i):
            m = LONG_OPEN.match(src, i)
            end = src.index("]" + m.group(1) + "]", m.end())
            yield line, "str", ""
            line += src.count("\n", i, end)
            i = end + len(m.group(1)) + 2
        elif c in "\"'":
            j = i + 1
            while src[j] != c:
                if src[j] == "\\":
                    if src[j + 1] == "\n":
                        line += 1
                    j += 1
                j += 1
            yield line, "str", ""
            i = j + 1
        elif NAME.match(src, i):
            m = NAME.match(src, i)
            yield line, "name", m.group()
            i = m.end()
        else:
            yield line, "op", c
            i += 1


def returns_value(toks, start):
    """Whether the function whose parameter list closes at toks[start]
    returns a value from its own body (not from nested functions)."""
    depth, i = 1, start + 1
    while i < len(toks) and depth:
        _, kind, text = toks[i]
        if kind == "name" and text in OPENERS:
            if text == "function":
                # skip the nested function entirely
                nested, i = 1, i + 1
                while i < len(toks) and nested:
                    k2, t2 = toks[i][1], toks[i][2]
                    if k2 == "name" and t2 in OPENERS:
                        nested += 1
                    elif k2 == "name" and t2 in CLOSERS:
                        nested -= 1
                    i += 1
                continue
            depth += 1
        elif kind == "name" and text in CLOSERS:
            depth -= 1
        elif kind == "name" and text == "return" and depth >= 1:
            nxt = toks[i + 1][2] if i + 1 < len(toks) else None
            if nxt not in NO_VALUE_AFTER_RETURN:
                return True
        i += 1
    return False


def check_file(path):
    problems = []
    src = path.read_text(encoding="utf-8", errors="replace")
    lines = src.splitlines()
    toks = list(tokens(src))
    by_line = {}
    for index, (line, kind, text) in enumerate(toks):
        if kind == "name" and text == "function":
            by_line.setdefault(line, index)
    for number, text in enumerate(lines, 1):
        m = DEFINITION.match(text)
        if not m or number not in by_line:
            continue
        name = m.group("name") or m.group("target")
        where = f"{path.relative_to(ROOT).as_posix()}:{number}: {name}()"
        # parameters: tokens between '(' and ')' after 'function'
        k = by_line[number] + 1
        while toks[k][2] != "(":
            k += 1
        params, k = [], k + 1
        while toks[k][2] != ")":
            if toks[k][1] == "name":
                params.append(toks[k][2])
            elif toks[k][2] == ".":
                params.append("...")
                k += 2
            k += 1
        has_value = returns_value(toks, k)

        doc, j = [], number - 2
        while j >= 0 and lines[j].lstrip().startswith("---"):
            doc.insert(0, lines[j].strip())
            j -= 1
        if not doc:
            problems.append(f"{where}: missing --- documentation block")
            continue
        summary = [d for d in doc if not d.startswith("---@") and d.strip("- ")]
        if not summary:
            problems.append(f"{where}: missing summary line")
        documented = [re.match(r"---@param\s+(\.\.\.|\w+)", d).group(1)
                      for d in doc if re.match(r"---@param\s+(\.\.\.|\w+)", d)]
        for p in params:
            if p not in documented:
                problems.append(f"{where}: missing ---@param {p}")
        for p in documented:
            if p not in params:
                problems.append(f"{where}: ---@param {p} does not name a parameter")
        if [p for p in documented if p in params] != [p for p in params if p in documented]:
            problems.append(f"{where}: ---@param order differs from the declaration")
        has_return = any(d.startswith("---@return") for d in doc)
        if has_value and not has_return:
            problems.append(f"{where}: missing ---@return")
        if has_return and not has_value:
            problems.append(f"{where}: ---@return on a function that returns nothing")
        for phrase in PLACEHOLDERS:
            if any(phrase in d for d in doc):
                problems.append(f"{where}: placeholder text '{phrase}'")
    return problems


def main(argv):
    files = [Path(a).resolve() for a in argv] if argv else tracked()
    problems = []
    for path in files:
        problems.extend(check_file(path))
    for problem in problems:
        print(problem)
    print(f"{len(problems)} documentation problem(s) in {len(files)} file(s)",
          file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
