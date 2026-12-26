#!/bin/sh
# Format all Lua with StyLua (stylua.toml), or verify formatting with --check.
#
# Usage: sh scripts/format-lua.sh [--check]
# Requires StyLua 2.0.2 on PATH (https://github.com/JohnnyMorganz/StyLua).
# test/vendor/ is excluded through .styluaignore.
set -eu
cd "$(dirname "$0")/.."
if [ "${1:-}" = "--check" ]; then
	exec stylua --check .
fi
# StyLua can need a second pass to reach a fixed point.
stylua .
stylua .
stylua --check .
