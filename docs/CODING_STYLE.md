# Coding style

The applet and its tests are Lua that runs on SqueezePlay's Lua 5.1, which has
a patch for the bitwise operators `&`, `|`, `<<` and `>>`. The code must stay
Lua 5.1 compatible: no `goto`, no integer division `//`, no `utf8` library, no
`string.pack`.

CI enforces two rules on every pull request:

## 1. Formatting: StyLua

All Lua is formatted with [StyLua](https://github.com/JohnnyMorganz/StyLua)
2.0.2 using the repository `stylua.toml`:

- tabs for indentation, 80-column lines;
- double quotes where possible, calls always with parentheses;
- the parser is set to Lua 5.3 only so that it accepts the bitwise operators.

Format before committing:

```sh
sh scripts/format-lua.sh          # rewrite files
sh scripts/format-lua.sh --check  # what CI runs
```

`test/vendor/` holds unmodified third-party code and is excluded.

Tests sometimes read applet source text with string patterns. Write such
patterns so they tolerate whitespace and line breaks (`%s*`), because the
formatter decides where lines break.

## 2. Documentation: LuaLS annotations

Every named function has a documentation block directly above it, in the
[Lua Language Server](https://luals.github.io/wiki/annotations/) annotation
format. VS Code's Lua extension uses it for hover help and type checking.

```lua
--- Resolves a playlist URL to playable stream candidates.
---
--- The callback runs exactly once, also on timeout or cancellation.
---
---@param url string Playlist URL (http or https).
---@param callback fun(candidates: table|nil, err: string|nil) Result handler.
---@return boolean started True when the request was sent.
local function resolve(url, callback)
```

Rules, checked by `python3 scripts/check-lua-docs.py`:

- **Named functions** are function statements (`function M.x()`,
  `function M:x()`, `local function x()`) and functions assigned to a name at
  the start of a line (`M.x = function()`, `local x = function()`).
  Anonymous functions passed inline as arguments are exempt.
- A summary line says what the function does. Further lines describe
  behaviour that matters to a caller: side effects, ownership, when callbacks
  fire, error conventions.
- One `---@param name type description` per parameter, in declaration order.
  `self` is implicit for `:` methods. Varargs are written `---@param ... type`.
- `---@return type [name] description` exactly when the function returns a
  value; one line per returned value. Never on a function that returns nothing.
- Describe real behaviour; no placeholders.

The checker can't verify that a description is *accurate*, only that it is
*complete*. Reviewers check accuracy.
