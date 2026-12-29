#!/bin/bash
set -euo pipefail

# Install the unified REAPER MCP file bridge (macOS / Linux)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

if [[ "$(uname -s)" == "Darwin" ]]; then
    REAPER_SCRIPTS_DIR="$HOME/Library/Application Support/REAPER/Scripts"
else
    REAPER_SCRIPTS_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/REAPER/Scripts"
fi

BRIDGE_FILE="$REPO_ROOT/lua/mcp_bridge.lua"
TARGET_NAME="mcp_bridge_file_v2.lua"

echo "Installing REAPER MCP Bridge to $REAPER_SCRIPTS_DIR..."

if [ ! -f "$BRIDGE_FILE" ]; then
    echo "Error: Bridge file not found at $BRIDGE_FILE" >&2
    exit 1
fi

mkdir -p "$REAPER_SCRIPTS_DIR"

if [ -f "$REAPER_SCRIPTS_DIR/$TARGET_NAME" ]; then
    cp "$REAPER_SCRIPTS_DIR/$TARGET_NAME" "$REAPER_SCRIPTS_DIR/${TARGET_NAME}.backup"
    echo "Backed up existing bridge to ${TARGET_NAME}.backup"
fi

cp "$BRIDGE_FILE" "$REAPER_SCRIPTS_DIR/$TARGET_NAME"
echo "Installed $REAPER_SCRIPTS_DIR/$TARGET_NAME"

# Auto-start hook: never overwrite an existing custom __startup.lua
STARTUP="$REAPER_SCRIPTS_DIR/__startup.lua"
if [ ! -f "$STARTUP" ]; then
    cp "$REPO_ROOT/scripts/startup/__startup.lua" "$STARTUP"
    echo "Installed auto-start hook at $STARTUP"
elif grep -q "$TARGET_NAME" "$STARTUP"; then
    echo "Auto-start already configured in $STARTUP"
else
    echo "NOTE: Existing $STARTUP was left untouched."
    echo "To auto-start the bridge on REAPER launch, append:"
    echo "  dofile(reaper.GetResourcePath() .. '/Scripts/$TARGET_NAME')"
fi

echo "Done. Restart REAPER or run $TARGET_NAME from Actions -> Show action list."
