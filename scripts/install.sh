#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

echo "Setting up total-reaper-mcp..."

# 1. Install Lua bridge (safe: never overwrites an existing custom __startup.lua)
bash "$SCRIPT_DIR/install_bridge.sh"

# 2. Create .venv and install package in editable mode
cd "$REPO_ROOT"
if command -v uv >/dev/null 2>&1; then
    uv venv --python 3.12 .venv
    uv pip install --python .venv/bin/python -e ".[dev]"
else
    python3 -m venv .venv
    .venv/bin/pip install --upgrade pip
    .venv/bin/pip install -e ".[dev]"
fi

echo ""
echo "Installation complete!"
echo "  Ping REAPER: .venv/bin/reaper-mcp --ping"
echo "  Start MCP:   .venv/bin/reaper-mcp --profile dsl-production"
