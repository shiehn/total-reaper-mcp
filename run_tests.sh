#!/bin/bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_ROOT"

if [ ! -x ".venv/bin/pytest" ]; then
    echo "Missing .venv/bin/pytest. Run: uv pip install --python .venv/bin/python -e '.[dev]'" >&2
    exit 1
fi

echo "Running Lua single-instance unit tests..."
if command -v lua >/dev/null 2>&1; then
    lua tests/lua/bridge_single_instance.lua
fi

echo "Running pytest suite..."
exec .venv/bin/pytest tests/ -v "$@"
