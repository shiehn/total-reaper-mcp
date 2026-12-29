-- Two runs of the bridge in separate environments sharing one ExtState, like two ReaScript
-- instances in one REAPER process.
local ext, clock, log = {}, 100.0, {}
local function make_reaper()
  local r = {
    GetExtState = function(s, k) return ext[s .. "/" .. k] or "" end,
    SetExtState = function(s, k, v) ext[s .. "/" .. k] = tostring(v) end,
    time_precise = function() return clock end,
    ShowConsoleMsg = function(m) log[#log + 1] = m end,
    GetResourcePath = function() return "/tmp/fake-reaper" end,
    GetAppVersion = function() return "7.86/test" end,
    defer = function() end,            -- one iteration is enough
    RecursiveCreateDirectory = function() return 1 end,
    EnumerateFiles = function() return nil end,
  }
  return setmetatable(r, { __index = function() return function() end end })
end
local function run()
  local env = setmetatable({ reaper = make_reaper() }, { __index = _G })
  local chunk = assert(loadfile("lua/mcp_bridge.lua", "t", env))
  chunk()
end

-- 1. First start: must start and beat
run()
local started1 = #log > 0 and not log[1]:find("already running")
assert(started1, "expected first bridge start to succeed")

-- 2. Second start 0.5 s later with same version: must refuse
clock = clock + 0.5
run()
local refused = log[#log]:find("already running") ~= nil
assert(refused, "expected duplicate bridge start within 2s to be refused")

-- 3. After 10 s without beats (bridge died): must start again
clock = clock + 10
run()
local restarted = log[#log]:find("already running") == nil
assert(restarted, "expected bridge start after 10s silence to succeed")

-- 4. Explicit reload_requested while beating: must hot-reload and bump generation
local gen_before = tonumber(ext["mcp_bridge/generation"]) or 0
ext["mcp_bridge/reload_requested"] = "1"
clock = clock + 0.1
run()
local gen_after = tonumber(ext["mcp_bridge/generation"]) or 0
assert(gen_after > gen_before, "expected reload_requested to bump generation")
assert(ext["mcp_bridge/reload_requested"] == "", "expected reload_requested flag to be cleared")

print("PASS: first started:", started1)
print("PASS: duplicate refused:", refused)
print("PASS: restart after silence:", restarted)
print("PASS: hot-reload bumped generation:", gen_before, "->", gen_after)
