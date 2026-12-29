#!/bin/bash
set -euo pipefail

if [[ "$(uname -s)" == "Darwin" ]]; then
    REAPER_SCRIPTS_DIR="$HOME/Library/Application Support/REAPER/Scripts"
else
    REAPER_SCRIPTS_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/REAPER/Scripts"
fi

TARGET="$REAPER_SCRIPTS_DIR/mcp_bridge_file_v2.lua"
if [ -f "$TARGET" ]; then
    rm -f "$TARGET"
    echo "Removed $TARGET"
else
    echo "Bridge not found at $TARGET"
fi

STARTUP="$REAPER_SCRIPTS_DIR/__startup.lua"
if [ -f "$STARTUP" ] && grep -q "Auto-start the total-reaper-mcp bridge" "$STARTUP"; then
    rm -f "$STARTUP"
    echo "Removed total-reaper-mcp auto-start hook at $STARTUP"
elif [ -f "$STARTUP" ] && grep -q "mcp_bridge_file_v2.lua" "$STARTUP"; then
    echo "NOTE: $STARTUP contains custom code referencing mcp_bridge_file_v2.lua — remove that line manually."
fi
