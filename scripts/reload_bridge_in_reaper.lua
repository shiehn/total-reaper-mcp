-- Script to hot-reload the MCP bridge in REAPER.
-- Run via a separate loader/action (not by re-launching mcp_bridge_file_v2.lua directly,
-- which REAPER terminates as a duplicate running ReaScript instead of restarting).

local bridge_path = reaper.GetResourcePath() .. "/Scripts/mcp_bridge_file_v2.lua"
local file = io.open(bridge_path, "r")
if not file then
    reaper.ShowConsoleMsg("Error: Bridge file not found at " .. bridge_path .. "\n")
    return
end
file:close()

reaper.SetExtState("mcp_bridge", "reload_requested", "1", false)
local ok, err = pcall(dofile, bridge_path)
if ok then
    reaper.ShowConsoleMsg("MCP Bridge hot-reloaded successfully!\n")
else
    reaper.ShowConsoleMsg("Error reloading bridge: " .. tostring(err) .. "\n")
end
