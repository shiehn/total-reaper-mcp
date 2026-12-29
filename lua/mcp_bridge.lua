-- REAPER MCP Bridge
-- Single unified bridge supporting ALL profiles:
-- - Full ReaScript API (with multi-return capture & validated live handle registry)
-- - High-level DSL & Agentic batch functions (snapshot, batch MIDI, FX inspect, sandboxed Lua)
-- Profile selection is handled by the Python MCP server, not this bridge.

local BRIDGE_VERSION = "0.2.0"

-- One poller only, with version/flag-triggered hot-reload.
-- Each ReaScript run has its own Lua state, so we coordinate through the
-- process-wide ExtState using a heartbeat and monotonic generation counter.
local HEARTBEAT_SECTION = "mcp_bridge"
local HEARTBEAT_KEY = "heartbeat"
local VERSION_KEY = "version"
local GENERATION_KEY = "generation"
local RELOAD_KEY = "reload_requested"
local STOP_KEY = "stop"
local DEBUG_KEY = "debug"

local my_generation
do
    local now = reaper.time_precise()
    local last = tonumber(reaper.GetExtState(HEARTBEAT_SECTION, HEARTBEAT_KEY))
    local alive = last and (now - last < 2.0)
    local running_ver = reaper.GetExtState(HEARTBEAT_SECTION, VERSION_KEY) or ""
    local reload_req = reaper.GetExtState(HEARTBEAT_SECTION, RELOAD_KEY) == "1"
    local should_reload = reload_req or (alive and running_ver ~= BRIDGE_VERSION)

    if alive and not should_reload then
        reaper.ShowConsoleMsg("REAPER MCP Bridge already running — ignoring duplicate start\n")
        return
    end

    if should_reload then
        reaper.SetExtState(HEARTBEAT_SECTION, RELOAD_KEY, "", false)
    end
    reaper.SetExtState(HEARTBEAT_SECTION, STOP_KEY, "", false)

    local prev_gen = tonumber(reaper.GetExtState(HEARTBEAT_SECTION, GENERATION_KEY)) or 0
    my_generation = prev_gen + 1
    reaper.SetExtState(HEARTBEAT_SECTION, GENERATION_KEY, tostring(my_generation), false)
    reaper.SetExtState(HEARTBEAT_SECTION, VERSION_KEY, BRIDGE_VERSION, false)
    reaper.SetExtState(HEARTBEAT_SECTION, HEARTBEAT_KEY, tostring(now), false)
end

local bridge_start_time = reaper.time_precise()
local bridge_dir = reaper.GetResourcePath() .. '/Scripts/mcp_bridge_data/'

local function debug_log(msg)
    if reaper.GetExtState(HEARTBEAT_SECTION, DEBUG_KEY) == "1" then
        reaper.ShowConsoleMsg(msg)
    end
end

-- Create bridge directory if it doesn't exist
local function ensure_dir()
    reaper.RecursiveCreateDirectory(bridge_dir, 0)
end

-- ============================================================================
-- JSON ARRAY / NULL MARKERS & VALIDATED LIVE HANDLE REGISTRY
-- ============================================================================

local JSON_NULL = setmetatable({}, { __tostring = function() return "null" end })
local ARRAY_MT = { __is_array = true }
local ARRAY_LEN = setmetatable({}, { __mode = "k" })

local function json_array(t, n)
    t = t or {}
    setmetatable(t, ARRAY_MT)
    if n ~= nil then
        ARRAY_LEN[t] = n
    end
    return t
end

local MAX_HANDLES = 4096
local ptr_registry = {}      -- key -> { ptr = userdata, kind = string|nil }
local ptr_order = {}         -- FIFO keys for bounded eviction
local ptr_order_head = 1
local ptr_count = 0

local PTR_KINDS = {
    "MediaTrack*",
    "MediaItem*",
    "MediaItem_Take*",
    "TrackEnvelope*",
    "PCM_source*",
    "AudioAccessor*",
    "ReaProject*",
}

local function detect_ptr_kind(ud)
    if not reaper.ValidatePtr2 then return nil end
    for _, kind in ipairs(PTR_KINDS) do
        local ok, valid = pcall(reaper.ValidatePtr2, 0, ud, kind)
        if ok and valid then
            return kind
        end
    end
    return nil
end

local function register_ptr(ud)
    local key = tostring(ud)
    local existing = ptr_registry[key]
    if existing then
        existing.ptr = ud
        if not existing.kind then
            existing.kind = detect_ptr_kind(ud)
        end
        return key
    end
    if ptr_count >= MAX_HANDLES then
        local old_key = ptr_order[ptr_order_head]
        ptr_order[ptr_order_head] = nil
        ptr_order_head = ptr_order_head + 1
        if old_key and ptr_registry[old_key] then
            ptr_registry[old_key] = nil
            ptr_count = ptr_count - 1
        end
    end
    ptr_registry[key] = { ptr = ud, kind = detect_ptr_kind(ud) }
    ptr_order[#ptr_order + 1] = key
    ptr_count = ptr_count + 1
    return key
end

local function unregister_ptr_key(key)
    if key and ptr_registry[key] then
        ptr_registry[key] = nil
        ptr_count = math.max(0, ptr_count - 1)
    end
end

local function resolve_ptr_key(key)
    local entry = ptr_registry[key]
    if not entry then
        error("Unknown or expired REAPER handle: " .. tostring(key))
    end
    if entry.kind and reaper.ValidatePtr2 then
        local ok, valid = pcall(reaper.ValidatePtr2, 0, entry.ptr, entry.kind)
        if not (ok and valid) then
            unregister_ptr_key(key)
            error("Stale or destroyed REAPER handle (" .. entry.kind .. "): " .. tostring(key))
        end
    end
    return entry.ptr
end

local function hydrate_value(v)
    if v == JSON_NULL then
        return nil
    elseif type(v) == "table" then
        if type(v.__ptr) == "string" then
            return resolve_ptr_key(v.__ptr)
        end
        local mt = getmetatable(v)
        local is_arr = (mt == ARRAY_MT)
        if is_arr then
            local n = ARRAY_LEN[v] or #v
            local out = {}
            for i = 1, n do
                out[i] = hydrate_value(v[i])
            end
            ARRAY_LEN[out] = n
            setmetatable(out, ARRAY_MT)
            return out
        else
            local out = {}
            for k, item in pairs(v) do
                out[k] = hydrate_value(item)
            end
            return out
        end
    elseif type(v) == "string" and ptr_registry[v] then
        return resolve_ptr_key(v)
    end
    return v
end

local function hydrate_args(raw_args)
    if type(raw_args) ~= "table" then
        return {}, 0
    end
    local n = ARRAY_LEN[raw_args]
    if n == nil then
        n = #raw_args
    end
    local out = {}
    for i = 1, n do
        out[i] = hydrate_value(raw_args[i])
    end
    return out, n
end

local function resolve_track(arg)
    if type(arg) == "userdata" then
        return arg
    elseif type(arg) == "number" then
        if arg == -1 then
            return reaper.GetMasterTrack(0)
        end
        return reaper.GetTrack(0, arg)
    end
    return nil
end

local function resolve_item(arg)
    if type(arg) == "userdata" then
        return arg
    elseif type(arg) == "number" then
        return reaper.GetMediaItem(0, arg)
    end
    return nil
end

local function resolve_take(arg1, arg2)
    if type(arg1) == "userdata" then
        if reaper.ValidatePtr2 and reaper.ValidatePtr2(0, arg1, "MediaItem_Take*") then
            return arg1
        end
        return reaper.GetMediaItemTake(arg1, arg2 or 0)
    elseif type(arg1) == "number" then
        local item = reaper.GetMediaItem(0, arg1)
        if not item then return nil end
        return reaper.GetMediaItemTake(item, arg2 or 0)
    end
    return nil
end

-- ============================================================================
-- RFC-8259 JSON ENCODER & RECURSIVE-DESCENT DECODER
-- ============================================================================

local function escape_json_string(s)
    local out = s:gsub('\\', '\\\\')
                 :gsub('"', '\\"')
                 :gsub('\b', '\\b')
                 :gsub('\f', '\\f')
                 :gsub('\n', '\\n')
                 :gsub('\r', '\\r')
                 :gsub('\t', '\\t')
                 :gsub('[%z\1-\31]', function(c)
                     return string.format('\\u%04x', string.byte(c))
                 end)
    return '"' .. out .. '"'
end

local function is_dense_array(t)
    if getmetatable(t) == ARRAY_MT then
        return true, ARRAY_LEN[t] or #t
    end
    local count = 0
    local max_idx = 0
    for k, _ in pairs(t) do
        if type(k) ~= "number" or k < 1 or k ~= math.floor(k) then
            return false, 0
        end
        count = count + 1
        if k > max_idx then max_idx = k end
    end
    if count == 0 then
        return false, 0
    end
    if count == max_idx then
        return true, max_idx
    end
    return false, 0
end

local function encode_json(v, seen)
    if v == nil or v == JSON_NULL then
        return "null"
    end
    local tv = type(v)
    if tv == "boolean" then
        return tostring(v)
    elseif tv == "number" then
        if v ~= v or v == math.huge or v == -math.huge then
            return "null"
        end
        return tostring(v)
    elseif tv == "string" then
        return escape_json_string(v)
    elseif tv == "table" then
        seen = seen or {}
        if seen[v] then
            return "null"
        end
        seen[v] = true
        local is_arr, arr_n = is_dense_array(v)
        local parts = {}
        if is_arr then
            for i = 1, arr_n do
                parts[i] = encode_json(v[i], seen)
            end
            seen[v] = nil
            return "[" .. table.concat(parts, ",") .. "]"
        else
            for k, item in pairs(v) do
                parts[#parts + 1] = escape_json_string(tostring(k)) .. ":" .. encode_json(item, seen)
            end
            seen[v] = nil
            return "{" .. table.concat(parts, ",") .. "}"
        end
    elseif tv == "userdata" then
        local key = register_ptr(v)
        return '{"__ptr":' .. escape_json_string(key) .. '}'
    else
        return "null"
    end
end

local function codepoint_to_utf8(cp)
    if utf8 and utf8.char then
        local ok, ch = pcall(utf8.char, cp)
        if ok then return ch end
    end
    if cp < 0x80 then
        return string.char(cp)
    elseif cp < 0x800 then
        return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + (cp % 0x40))
    elseif cp < 0x10000 then
        return string.char(
            0xE0 + math.floor(cp / 0x1000),
            0x80 + (math.floor(cp / 0x40) % 0x40),
            0x80 + (cp % 0x40)
        )
    else
        return string.char(
            0xF0 + math.floor(cp / 0x40000),
            0x80 + (math.floor(cp / 0x1000) % 0x40),
            0x80 + (math.floor(cp / 0x40) % 0x40),
            0x80 + (cp % 0x40)
        )
    end
end

local function decode_json(str)
    if type(str) ~= "string" then return nil end
    local len = #str
    local pos = 1

    local function skip_ws()
        local _, e = str:find("^[ \t\r\n]*", pos)
        if e then pos = e + 1 end
    end

    local parse_value

    local function parse_string()
        pos = pos + 1 -- skip opening "
        local chunks = {}
        while pos <= len do
            local b = str:byte(pos)
            if b == 34 then -- "
                pos = pos + 1
                return table.concat(chunks)
            elseif b == 92 then -- \
                local esc = str:sub(pos + 1, pos + 1)
                if esc == '"' then chunks[#chunks + 1] = '"'; pos = pos + 2
                elseif esc == '\\' then chunks[#chunks + 1] = '\\'; pos = pos + 2
                elseif esc == '/' then chunks[#chunks + 1] = '/'; pos = pos + 2
                elseif esc == 'b' then chunks[#chunks + 1] = '\b'; pos = pos + 2
                elseif esc == 'f' then chunks[#chunks + 1] = '\f'; pos = pos + 2
                elseif esc == 'n' then chunks[#chunks + 1] = '\n'; pos = pos + 2
                elseif esc == 'r' then chunks[#chunks + 1] = '\r'; pos = pos + 2
                elseif esc == 't' then chunks[#chunks + 1] = '\t'; pos = pos + 2
                elseif esc == 'u' then
                    local hex = str:sub(pos + 2, pos + 5)
                    local cp = tonumber(hex, 16)
                    if not cp then return nil end
                    pos = pos + 6
                    if cp >= 0xD800 and cp <= 0xDBFF and str:sub(pos, pos + 1) == '\\u' then
                        local low = tonumber(str:sub(pos + 2, pos + 5), 16)
                        if low and low >= 0xDC00 and low <= 0xDFFF then
                            cp = 0x10000 + (cp - 0xD800) * 0x400 + (low - 0xDC00)
                            pos = pos + 6
                        end
                    end
                    chunks[#chunks + 1] = codepoint_to_utf8(cp)
                else
                    chunks[#chunks + 1] = esc
                    pos = pos + 2
                end
            else
                local next_special = str:find('[\\"]', pos)
                if not next_special then return nil end
                chunks[#chunks + 1] = str:sub(pos, next_special - 1)
                pos = next_special
            end
        end
        return nil
    end

    local function parse_number()
        local s, e = str:find("^-?%d+%.?%d*[eE]?[+-]?%d*", pos)
        if not s then return nil end
        local num = tonumber(str:sub(s, e))
        pos = e + 1
        return num
    end

    local function parse_array()
        pos = pos + 1 -- skip [
        local arr = {}
        local count = 0
        skip_ws()
        if str:byte(pos) == 93 then -- ]
            pos = pos + 1
            return json_array(arr, 0)
        end
        while pos <= len do
            local val, ok = parse_value()
            if not ok then return nil end
            count = count + 1
            arr[count] = val
            skip_ws()
            local ch = str:byte(pos)
            if ch == 44 then -- ,
                pos = pos + 1
                skip_ws()
            elseif ch == 93 then -- ]
                pos = pos + 1
                return json_array(arr, count)
            else
                return nil
            end
        end
        return nil
    end

    local function parse_object()
        pos = pos + 1 -- skip {
        local obj = {}
        skip_ws()
        if str:byte(pos) == 125 then -- }
            pos = pos + 1
            return obj
        end
        while pos <= len do
            if str:byte(pos) ~= 34 then return nil end
            local key = parse_string()
            if key == nil then return nil end
            skip_ws()
            if str:byte(pos) ~= 58 then return nil end -- :
            pos = pos + 1
            skip_ws()
            local val, ok = parse_value()
            if not ok then return nil end
            if val == JSON_NULL then
                obj[key] = nil
            else
                obj[key] = val
            end
            skip_ws()
            local ch = str:byte(pos)
            if ch == 44 then -- ,
                pos = pos + 1
                skip_ws()
            elseif ch == 125 then -- }
                pos = pos + 1
                return obj
            else
                return nil
            end
        end
        return nil
    end

    parse_value = function()
        skip_ws()
        local b = str:byte(pos)
        if not b then return nil, false end
        if b == 34 then -- "
            local s = parse_string()
            return s, s ~= nil
        elseif b == 91 then -- [
            local a = parse_array()
            return a, a ~= nil
        elseif b == 123 then -- {
            local o = parse_object()
            return o, o ~= nil
        elseif b == 116 and str:sub(pos, pos + 3) == "true" then
            pos = pos + 4
            return true, true
        elseif b == 102 and str:sub(pos, pos + 4) == "false" then
            pos = pos + 5
            return false, true
        elseif b == 110 and str:sub(pos, pos + 3) == "null" then
            pos = pos + 4
            return JSON_NULL, true
        elseif b == 45 or (b >= 48 and b <= 57) then
            local n = parse_number()
            return n, n ~= nil
        else
            return nil, false
        end
    end

    local result, ok = parse_value()
    if not ok then return nil end
    skip_ws()
    if pos <= len then return nil end
    if result == JSON_NULL then return nil end
    return result
end

-- Read file contents
local function read_file(filepath)
    local file = io.open(filepath, "r")
    if not file then return nil end
    local content = file:read("*all")
    file:close()
    return content
end

-- Atomic write file contents (temp file -> flush -> rename)
local function write_file(filepath, content)
    local tmp_path = filepath .. ".tmp"
    local file = io.open(tmp_path, "w")
    if not file then return false end
    file:write(content)
    file:flush()
    file:close()
    os.remove(filepath)
    local ok = os.rename(tmp_path, filepath)
    if not ok then
        os.remove(tmp_path)
        local direct = io.open(filepath, "w")
        if not direct then return false end
        direct:write(content)
        direct:flush()
        direct:close()
    end
    return true
end

-- Check if file exists
local function file_exists(filepath)
    local file = io.open(filepath, "r")
    if file then
        file:close()
        return true
    end
    return false
end

-- Delete file
local function delete_file(filepath)
    os.remove(filepath)
end


-- -- ============================================================================
-- DSL HELPER FUNCTIONS
-- ============================================================================

-- ============================================================================
-- DSL HELPER FUNCTIONS
-- ============================================================================

-- Get detailed track information including MIDI/audio content and FX
local function GetTrackInfo(track_index)
    local track = nil
    if track_index == -1 then
        track = reaper.GetMasterTrack(0)
    else
        track = reaper.GetTrack(0, track_index)
    end
    
    if not track then
        return {ok = false, error = "Track not found"}
    end
    
    -- Get track info
    local retval, name = reaper.GetTrackName(track)
    local retval, guid = reaper.GetSetMediaTrackInfo_String(track, "GUID", "", false)
    
    -- Check for MIDI and audio items
    local has_midi = false
    local has_audio = false
    local item_count = reaper.CountTrackMediaItems(track)
    
    for i = 0, item_count - 1 do
        local item = reaper.GetTrackMediaItem(track, i)
        if item then
            local take = reaper.GetActiveTake(item)
            if take then
                if reaper.TakeIsMIDI(take) then
                    has_midi = true
                else
                    has_audio = true
                end
            end
        end
    end
    
    -- Get FX names
    local fx_names = json_array({})
    local fx_count = reaper.TrackFX_GetCount(track)
    for i = 0, fx_count - 1 do
        local retval, fx_name = reaper.TrackFX_GetFXName(track, i, "")
        if retval then
            table.insert(fx_names, fx_name)
        end
    end
    
    -- Check for role in track notes
    local retval, notes = reaper.GetSetMediaTrackInfo_String(track, "P_EXT:role", "", false)
    local role = nil
    if notes and notes ~= "" then
        role = notes:gsub("^role:", "")
    end
    
    return {
        ok = true,
        info = {
            guid = guid,
            name = name,
            has_midi = has_midi,
            has_audio = has_audio,
            fx_names = fx_names,
            role = role,
            muted = reaper.GetMediaTrackInfo_Value(track, "B_MUTE") == 1,
            soloed = reaper.GetMediaTrackInfo_Value(track, "I_SOLO") > 0
        }
    }
end

-- Get all tracks with detailed info
local function GetAllTracksInfo()
    local tracks = json_array({})
    local count = reaper.CountTracks(0)
    
    for i = 0, count - 1 do
        local result = GetTrackInfo(i)
        if result.ok then
            local info = result.info
            info.index = i
            table.insert(tracks, info)
        end
    end
    
    return {ok = true, tracks = tracks}
end

-- Get/Set track notes (used for storing role)
local function SetTrackNotes(track_index, notes)
    local track = resolve_track(track_index)
    if not track then
        return {ok = false, error = "Track not found"}
    end
    
    -- Store in extended state
    reaper.GetSetMediaTrackInfo_String(track, "P_EXT:role", notes, true)
    return {ok = true}
end

-- Get current cursor position
local function GetCursorPosition()
    local pos = reaper.GetCursorPosition()
    return {ok = true, ret = pos}
end

-- Get time selection
local function GetTimeSelection()
    local start_time, end_time = reaper.GetSet_LoopTimeRange(false, false, 0, 0, false)
    return {ok = true, start = start_time, ["end"] = end_time}
end

-- Set time selection
local function SetTimeSelection(start_time, end_time)
    reaper.GetSet_LoopTimeRange(true, false, start_time, end_time, false)
    return {ok = true}
end

-- Get loop time range
local function GetLoopTimeRange()
    local start_time, end_time = reaper.GetSet_LoopTimeRange(false, true, 0, 0, false)
    return {ok = true, start = start_time, ["end"] = end_time}
end

-- Convert bars to time duration
local function BarsToTime(bars, start_pos)
    -- Get tempo at position
    local tempo = reaper.Master_GetTempo()
    local num, denom = reaper.TimeMap_GetTimeSigAtTime(0, start_pos or 0)
    
    -- Calculate duration
    local beats_per_bar = num
    local total_beats = bars * beats_per_bar
    local duration = (total_beats / tempo) * 60
    
    return {ok = true, ret = duration}
end

-- Find region by name
local function FindRegion(name)
    local retval, num_markers, num_regions = reaper.CountProjectMarkers(0)
    
    for i = 0, num_markers + num_regions - 1 do
        local retval, isrgn, pos, rgnend, rgn_name, markrgnindexnumber = reaper.EnumProjectMarkers(i)
        if isrgn and rgn_name == name then
            return {ok = true, found = true, start = pos, ["end"] = rgnend}
        end
    end
    
    return {ok = true, found = false}
end

-- Find marker by name
local function FindMarker(name)
    local retval, num_markers, num_regions = reaper.CountProjectMarkers(0)
    
    for i = 0, num_markers + num_regions - 1 do
        local retval, isrgn, pos, rgnend, marker_name, markrgnindexnumber = reaper.EnumProjectMarkers(i)
        if not isrgn and marker_name == name then
            return {ok = true, found = true, position = pos}
        end
    end
    
    return {ok = true, found = false}
end

-- Get selected items
local function GetSelectedItems()
    local items = json_array({})
    local count = reaper.CountSelectedMediaItems(0)
    
    for i = 0, count - 1 do
        local item = reaper.GetSelectedMediaItem(0, i)
        if item then
            local track = reaper.GetMediaItem_Track(item)
            local track_index = -1
            
            -- Find track index
            for j = 0, reaper.CountTracks(0) - 1 do
                if reaper.GetTrack(0, j) == track then
                    track_index = j
                    break
                end
            end
            
            local take = reaper.GetActiveTake(item)
            local is_midi = take and reaper.TakeIsMIDI(take)
            local name = take and reaper.GetTakeName(take) or ""
            
            table.insert(items, {
                index = i,
                track_index = track_index,
                position = reaper.GetMediaItemInfo_Value(item, "D_POSITION"),
                length = reaper.GetMediaItemInfo_Value(item, "D_LENGTH"),
                name = name,
                is_midi = is_midi
            })
        end
    end
    
    return {ok = true, items = items}
end

-- Get all items
local function GetAllItems()
    local items = json_array({})
    local track_count = reaper.CountTracks(0)
    
    for t = 0, track_count - 1 do
        local track = reaper.GetTrack(0, t)
        local item_count = reaper.CountTrackMediaItems(track)
        
        for i = 0, item_count - 1 do
            local item = reaper.GetTrackMediaItem(track, i)
            if item then
                local take = reaper.GetActiveTake(item)
                local is_midi = take and reaper.TakeIsMIDI(take)
                local name = take and reaper.GetTakeName(take) or ""
                
                table.insert(items, {
                    index = i,
                    track_index = t,
                    position = reaper.GetMediaItemInfo_Value(item, "D_POSITION"),
                    length = reaper.GetMediaItemInfo_Value(item, "D_LENGTH"),
                    name = name,
                    is_midi = is_midi
                })
            end
        end
    end
    
    return {ok = true, items = items}
end

-- Get items on specific track
local function GetTrackItems(track_index)
    local track = reaper.GetTrack(0, track_index)
    if not track then
        return {ok = false, error = "Track not found"}
    end
    
    local items = json_array({})
    local item_count = reaper.CountTrackMediaItems(track)
    
    for i = 0, item_count - 1 do
        local item = reaper.GetTrackMediaItem(track, i)
        if item then
            local take = reaper.GetActiveTake(item)
            local is_midi = take and reaper.TakeIsMIDI(take)
            local name = take and reaper.GetTakeName(take) or ""
            
            table.insert(items, {
                index = i,
                track_index = track_index,
                position = reaper.GetMediaItemInfo_Value(item, "D_POSITION"),
                length = reaper.GetMediaItemInfo_Value(item, "D_LENGTH"),
                name = name,
                is_midi = is_midi
            })
        end
    end
    
    return {ok = true, items = items}
end

-- Create MIDI item
local function CreateMIDIItem(track_index, start_pos, end_pos)
    local track = reaper.GetTrack(0, track_index)
    if not track then
        return {ok = false, error = "Track not found"}
    end
    
    local item = reaper.CreateNewMIDIItemInProj(track, start_pos, end_pos, false)
    if not item then
        return {ok = false, error = "Failed to create MIDI item"}
    end
    
    -- Find track-local and project-wide item indices
    local item_index = -1
    for i = 0, reaper.CountTrackMediaItems(track) - 1 do
        if reaper.GetTrackMediaItem(track, i) == item then
            item_index = i
            break
        end
    end
    local project_item_index = -1
    for k = 0, reaper.CountMediaItems(0) - 1 do
        if reaper.GetMediaItem(0, k) == item then
            project_item_index = k
            break
        end
    end
    
    return {ok = true, item_index = item_index, project_item_index = project_item_index}
end

-- Create audio item (empty)
local function CreateAudioItem(track_index, start_pos, end_pos)
    local track = reaper.GetTrack(0, track_index)
    if not track then
        return {ok = false, error = "Track not found"}
    end
    
    -- Create empty item
    local item = reaper.AddMediaItemToTrack(track)
    if not item then
        return {ok = false, error = "Failed to create audio item"}
    end
    
    -- Set position and length
    reaper.SetMediaItemInfo_Value(item, "D_POSITION", start_pos)
    reaper.SetMediaItemInfo_Value(item, "D_LENGTH", end_pos - start_pos)
    
    -- Find track-local and project-wide item indices
    local item_index = -1
    for i = 0, reaper.CountTrackMediaItems(track) - 1 do
        if reaper.GetTrackMediaItem(track, i) == item then
            item_index = i
            break
        end
    end
    local project_item_index = -1
    for k = 0, reaper.CountMediaItems(0) - 1 do
        if reaper.GetMediaItem(0, k) == item then
            project_item_index = k
            break
        end
    end
    
    return {ok = true, item_index = item_index, project_item_index = project_item_index}
end

-- Set item loop source
local function SetItemLoopSource(track_index, item_index, loop_source)
    local track = reaper.GetTrack(0, track_index)
    if not track then
        return {ok = false, error = "Track not found"}
    end
    
    local item = reaper.GetTrackMediaItem(track, item_index)
    if not item then
        return {ok = false, error = "Item not found"}
    end
    
    reaper.SetMediaItemInfo_Value(item, "B_LOOPSRC", loop_source and 1 or 0)
    return {ok = true}
end

-- Insert MIDI note
local function InsertMIDINote(track_index, item_index, pitch, start_ppq, length_ppq, velocity, channel)
    local track = reaper.GetTrack(0, track_index)
    if not track then
        return {ok = false, error = "Track not found"}
    end
    
    local item = reaper.GetTrackMediaItem(track, item_index)
    if not item then
        return {ok = false, error = "Item not found"}
    end
    
    local take = reaper.GetActiveTake(item)
    if not take or not reaper.TakeIsMIDI(take) then
        return {ok = false, error = "Not a MIDI take"}
    end
    
    -- Convert time to PPQ
    local item_pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
    local ppq_start = reaper.MIDI_GetPPQPosFromProjTime(take, item_pos + start_ppq)
    local ppq_end = reaper.MIDI_GetPPQPosFromProjTime(take, item_pos + start_ppq + length_ppq)
    
    reaper.MIDI_InsertNote(take, false, false, ppq_start, ppq_end, channel or 0, pitch, velocity or 100, false)
    reaper.MIDI_Sort(take)
    
    return {ok = true}
end

-- Quantize MIDI item notes in project quarter-note (musical beat) space
local function QuantizeItem(track_index, item_index, strength, grid)
    local track = resolve_track(track_index)
    if not track then
        return {ok = false, error = "Track not found"}
    end

    local item = reaper.GetTrackMediaItem(track, item_index)
    if not item then
        return {ok = false, error = "Item not found"}
    end

    local take = reaper.GetActiveTake(item)
    if not take or not reaper.TakeIsMIDI(take) then
        return {ok = false, error = "Not a MIDI take"}
    end

    local grid_map = {
        ["1/1"] = 4.0,
        ["1/2"] = 2.0,
        ["1/4"] = 1.0,
        ["1/8"] = 0.5,
        ["1/8T"] = 1.0 / 3.0,
        ["1/16"] = 0.25,
        ["1/16T"] = 1.0 / 6.0,
        ["1/32"] = 0.125,
        ["1/64"] = 0.0625,
    }
    local qn_grid = nil
    if type(grid) == "number" and grid > 0 then
        qn_grid = grid
    elseif type(grid) == "string" then
        qn_grid = grid_map[grid] or tonumber(grid)
    end
    if not qn_grid or qn_grid <= 0 then
        qn_grid = 0.25 -- default 1/16
    end

    local s = tonumber(strength)
    if s == nil then s = 1.0 end
    if s > 1.0 and s <= 100.0 then s = s / 100.0 end
    s = math.max(0.0, math.min(1.0, s))

    local _, note_count = reaper.MIDI_CountEvts(take)
    local moved = 0
    for i = 0, note_count - 1 do
        local ok_n, sel, muted, startppq, endppq, chan, pitch, vel = reaper.MIDI_GetNote(take, i)
        if ok_n then
            local start_qn = reaper.MIDI_GetProjQNFromPPQPos(take, startppq)
            local end_qn = reaper.MIDI_GetProjQNFromPPQPos(take, endppq)
            local dur_qn = math.max(end_qn - start_qn, 0.001)
            local target_qn = math.floor(start_qn / qn_grid + 0.5) * qn_grid
            local new_start_qn = start_qn + (target_qn - start_qn) * s
            if math.abs(new_start_qn - start_qn) > 1e-6 then
                local new_start_ppq = reaper.MIDI_GetPPQPosFromProjQN(take, new_start_qn)
                local new_end_ppq = reaper.MIDI_GetPPQPosFromProjQN(take, new_start_qn + dur_qn)
                reaper.MIDI_SetNote(take, i, sel, muted, new_start_ppq, new_end_ppq, chan, pitch, vel, true)
                moved = moved + 1
            end
        end
    end

    reaper.MIDI_Sort(take)
    reaper.UpdateItemInProject(item)
    return {ok = true, notes_total = note_count, notes_moved = moved, grid_qn = qn_grid, strength = s}
end

-- Track operations
local function GetTrackVolume(track_index)
    local track = reaper.GetTrack(0, track_index)
    if not track then
        return {ok = false, error = "Track not found"}
    end
    
    local vol = reaper.GetMediaTrackInfo_Value(track, "D_VOL")
    return {ok = true, ret = vol}
end

local function SetTrackVolume(track_index, volume)
    local track = reaper.GetTrack(0, track_index)
    if not track then
        return {ok = false, error = "Track not found"}
    end
    
    reaper.SetMediaTrackInfo_Value(track, "D_VOL", volume)
    return {ok = true}
end

local function GetTrackPan(track_index)
    local track = reaper.GetTrack(0, track_index)
    if not track then
        return {ok = false, error = "Track not found"}
    end
    
    local pan = reaper.GetMediaTrackInfo_Value(track, "D_PAN")
    return {ok = true, ret = pan}
end

local function SetTrackPan(track_index, pan)
    local track = reaper.GetTrack(0, track_index)
    if not track then
        return {ok = false, error = "Track not found"}
    end
    
    reaper.SetMediaTrackInfo_Value(track, "D_PAN", pan)
    return {ok = true}
end

local function SetTrackMute(track_index, mute)
    local track = reaper.GetTrack(0, track_index)
    if not track then
        return {ok = false, error = "Track not found"}
    end
    
    reaper.SetMediaTrackInfo_Value(track, "B_MUTE", mute and 1 or 0)
    return {ok = true}
end

local function SetTrackSolo(track_index, solo)
    local track = reaper.GetTrack(0, track_index)
    if not track then
        return {ok = false, error = "Track not found"}
    end
    
    reaper.SetMediaTrackInfo_Value(track, "I_SOLO", solo and 1 or 0)
    return {ok = true}
end

-- Transport operations
local function Play()
    reaper.Main_OnCommand(1007, 0) -- Transport: Play
    return {ok = true}
end

local function Stop()
    reaper.Main_OnCommand(1016, 0) -- Transport: Stop
    return {ok = true}
end

local function GetTempo()
    local tempo = reaper.Master_GetTempo()
    return {ok = true, ret = tempo}
end

local function SetTempo(bpm)
    reaper.SetTempoTimeSigMarker(0, -1, -1, -1, -1, bpm, 0, 0, false)
    return {ok = true}
end

local function GetTimeSignature()
    local num, denom = reaper.TimeMap_GetTimeSigAtTime(0, reaper.GetCursorPosition())
    return {ok = true, numerator = num, denominator = denom}
end

local function SelectItemsOnTrackByPosition(track_index, start_pos, end_pos, tolerance)
    tolerance = tolerance or 0.1
    local track = reaper.GetTrack(0, track_index)
    if not track then
        return {ok = false, error = "Track not found at index " .. tostring(track_index)}
    end
    reaper.Main_OnCommand(40289, 0)  -- Unselect all items
    local item_count = reaper.CountTrackMediaItems(track)
    local selected_count = 0
    for i = 0, item_count - 1 do
        local item = reaper.GetTrackMediaItem(track, i)
        if item then
            local pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
            if pos >= (start_pos - tolerance) and pos < (end_pos - tolerance) then
                reaper.SetMediaItemSelected(item, true)
                selected_count = selected_count + 1
            end
        end
    end
    reaper.UpdateArrange()
    return {ok = true, ret = selected_count}
end

local function CopyItemsToPosition(track_index, src_start, src_end, dest_start, tolerance)
    -- Direct MIDI copy: no clipboard, no cursor, no UI state required.
    tolerance = tolerance or 0.1
    local track = reaper.GetTrack(0, track_index)
    if not track then
        return {ok = false, error = "Track not found at index " .. tostring(track_index)}
    end

    -- Snapshot source items before we modify the track
    local src_items = {}
    local item_count = reaper.CountTrackMediaItems(track)
    for i = 0, item_count - 1 do
        local item = reaper.GetTrackMediaItem(track, i)
        if item then
            local pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
            if pos >= (src_start - tolerance) and pos < (src_end - tolerance) then
                table.insert(src_items, item)
            end
        end
    end

    if #src_items == 0 then
        return {ok = false, error = "No items found in range " .. src_start .. "-" .. src_end}
    end

    local copied = 0
    for _, src_item in ipairs(src_items) do
        local src_pos = reaper.GetMediaItemInfo_Value(src_item, "D_POSITION")
        local src_len = reaper.GetMediaItemInfo_Value(src_item, "D_LENGTH")
        -- Preserve relative offset within the block
        local new_pos = dest_start + (src_pos - src_start)

        local src_take = reaper.GetActiveTake(src_item)
        if src_take and reaper.TakeIsMIDI(src_take) then
            -- CreateNewMIDIItemInProj creates a properly initialised MIDI take
            local new_item = reaper.CreateNewMIDIItemInProj(track, new_pos, new_pos + src_len, false)
            local new_take = reaper.GetActiveTake(new_item)
            if not new_take then
                reaper.DeleteTrackMediaItem(track, new_item)
            else
                reaper.GetSetMediaItemTakeInfo_String(new_take, "P_NAME",
                    reaper.GetTakeName(src_take), true)

                -- Copy all MIDI notes (MIDI_CountEvts returns retval, notes, ccs, sysex)
                local _, note_count, cc_count = reaper.MIDI_CountEvts(src_take)
                for j = 0, note_count - 1 do
                    local ok2, sel, muted, startppq, endppq, chan, pitch, vel =
                        reaper.MIDI_GetNote(src_take, j)
                    if ok2 then
                        reaper.MIDI_InsertNote(new_take, sel, muted,
                            startppq, endppq, chan, pitch, vel, true)
                    end
                end
                -- Copy all MIDI CCs
                for j = 0, cc_count - 1 do
                    local ok2, sel, muted, ppqpos, chanmsg, chan, msg2, msg3 =
                        reaper.MIDI_GetCC(src_take, j)
                    if ok2 then
                        reaper.MIDI_InsertCC(new_take, sel, muted,
                            ppqpos, chanmsg, chan, msg2, msg3)
                    end
                end

                reaper.MIDI_Sort(new_take)
                reaper.UpdateItemInProject(new_item)
                copied = copied + 1
            end
        else
            -- Clone audio / empty item via state chunk
            local ok_chunk, chunk = reaper.GetItemStateChunk(src_item, "", false)
            if ok_chunk and chunk then
                local new_item = reaper.AddMediaItemToTrack(track)
                if new_item then
                    -- Strip old GUIDs so REAPER generates fresh unique IDs
                    chunk = chunk:gsub("\nGUID %{.-%}", "")
                    chunk = chunk:gsub("\nIGUID %{.-%}", "")
                    reaper.SetItemStateChunk(new_item, chunk, false)
                    reaper.SetMediaItemInfo_Value(new_item, "D_POSITION", new_pos)
                    reaper.UpdateItemInProject(new_item)
                    copied = copied + 1
                end
            end
        end
    end

    reaper.UpdateArrange()
    return {ok = true, ret = copied}
end


-- ============================================================================
-- HIGH-LEVERAGE AGENTIC & DIAGNOSTIC FUNCTIONS
-- ============================================================================

local NOTE_NAMES = {"C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"}

local function pitch_to_name(pitch)
    local p = math.floor(pitch)
    local name = NOTE_NAMES[(p % 12) + 1]
    local oct = math.floor(p / 12) - 1
    return name .. tostring(oct)
end

local function parse_pitch(val)
    if type(val) == "number" then
        return math.max(0, math.min(127, math.floor(val)))
    elseif type(val) == "string" then
        local letter, accidental, oct = val:match("^([A-Ga-g])([#b]?)(-?%d+)$")
        if letter then
            local base = {C=0, D=2, E=4, F=5, G=7, A=9, B=11}
            local n = base[letter:upper()]
            if accidental == "#" then n = n + 1
            elseif accidental == "b" then n = n - 1 end
            local p = (tonumber(oct) + 1) * 12 + n
            return math.max(0, math.min(127, p))
        end
        local num = tonumber(val)
        if num then
            return math.max(0, math.min(127, math.floor(num)))
        end
    end
    return 60
end

local function linear_to_db(vol)
    if not vol or vol <= 1e-10 then
        return -150.0
    end
    return 20.0 * math.log(vol, 10)
end

local function BridgePing()
    return {
        ok = true,
        version = BRIDGE_VERSION,
        generation = my_generation,
        reaper_version = reaper.GetAppVersion(),
        uptime_s = reaper.time_precise() - bridge_start_time,
        handle_count = ptr_count,
        time_precise = reaper.time_precise(),
    }
end

local function GetProjectLength()
    return {ok = true, ret = reaper.GetProjectLength(0)}
end

local function GetTrackCount()
    return {ok = true, ret = reaper.CountTracks(0)}
end

local function GetTrackByGUID(guid)
    local count = reaper.CountTracks(0)
    for i = 0, count - 1 do
        local track = reaper.GetTrack(0, i)
        if track then
            local _, tg = reaper.GetSetMediaTrackInfo_String(track, "GUID", "", false)
            if tg == guid then
                return {ok = true, ret = track, index = i}
            end
        end
    end
    return {ok = true, ret = nil, index = -1}
end

local function GetMediaItemTrack(item_arg)
    local item = resolve_item(item_arg)
    if not item then
        return {ok = false, error = "Media item not found"}
    end
    local track = reaper.GetMediaItem_Track(item)
    return {ok = true, ret = track}
end

local function GetCurrentProjectIndex()
    local cur = reaper.EnumProjects(-1)
    for i = 0, 64 do
        local p = reaper.EnumProjects(i)
        if not p then break end
        if p == cur then
            return {ok = true, ret = i}
        end
    end
    return {ok = true, ret = 0}
end

local function SetMediaItemInfoValueByIndex(item_index, param_name, value)
    local item = reaper.GetMediaItem(0, item_index)
    if not item then
        return {ok = false, error = "Media item not found at index " .. tostring(item_index)}
    end
    local res = reaper.SetMediaItemInfo_Value(item, param_name, value)
    reaper.UpdateItemInProject(item)
    return {ok = true, ret = res}
end

local function GetMediaItemInfoValueByIndex(item_index, param_name)
    local item = reaper.GetMediaItem(0, item_index)
    if not item then
        return {ok = false, error = "Media item not found at index " .. tostring(item_index)}
    end
    local val = reaper.GetMediaItemInfo_Value(item, param_name)
    return {ok = true, ret = val}
end

local function ResetTestProject()
    reaper.PreventUIRefresh(1)
    reaper.Main_OnCommand(1016, 0) -- Stop transport
    -- Delete all tracks in reverse order
    for i = reaper.CountTracks(0) - 1, 0, -1 do
        local tr = reaper.GetTrack(0, i)
        if tr then reaper.DeleteTrack(tr) end
    end
    -- Delete all markers and regions
    local _, num_m, num_r = reaper.CountProjectMarkers(0)
    for i = (num_m + num_r) - 1, 0, -1 do
        local ret, isrgn, _, _, _, idx = reaper.EnumProjectMarkers(i)
        if ret and ret > 0 then
            reaper.DeleteProjectMarker(0, idx, isrgn)
        end
    end
    -- Delete all tempo/time sig markers
    for i = reaper.CountTempoTimeSigMarkers(0) - 1, 0, -1 do
        reaper.DeleteTempoTimeSigMarker(0, i)
    end
    -- Reset tempo to 120 BPM, time sig 4/4
    reaper.SetCurrentBPM(0, 120.0, false)
    reaper.SetTempoTimeSigMarker(0, -1, 0.0, -1, -1, 120.0, 4, 4, false)
    -- Reset cursor, time selection, loop range
    reaper.SetEditCurPos(0.0, false, false)
    reaper.GetSet_LoopTimeRange(true, false, 0.0, 0.0, false)
    reaper.GetSet_LoopTimeRange(true, true, 0.0, 0.0, false)
    reaper.GetSetRepeat(0)
    -- Route any test recordings to /tmp/reaper_mcp_test_media
    reaper.RecursiveCreateDirectory("/tmp/reaper_mcp_test_media", 0)
    reaper.GetSetProjectInfo_String(0, "RECORD_PATH", "/tmp/reaper_mcp_test_media", true)
    reaper.MarkProjectDirty(0)
    reaper.PreventUIRefresh(-1)
    reaper.UpdateArrange()
    return {ok = true}
end

local function GetProjectSnapshot(include_fx_params, include_midi_notes)
    local proj_name = reaper.GetProjectName(0, "") or ""
    local proj_path = reaper.GetProjectPathEx(0, "") or ""
    local _, proj_file = reaper.EnumProjects(-1)
    local cursor = reaper.GetCursorPosition()
    local _, cur_measures, cur_cml, cur_fullbeats, cur_cdenom = reaper.TimeMap2_timeToBeats(0, cursor)
    local ts_start, ts_end = reaper.GetSet_LoopTimeRange(false, false, 0, 0, false)
    local lp_start, lp_end = reaper.GetSet_LoopTimeRange(false, true, 0, 0, false)
    local ts_num, ts_denom = reaper.TimeMap_GetTimeSigAtTime(0, cursor)

    local markers = json_array({})
    local regions = json_array({})
    local _, nm, nr = reaper.CountProjectMarkers(0)
    for i = 0, (nm + nr) - 1 do
        local ret, isrgn, pos, rgnend, name, idx, color = reaper.EnumProjectMarkers3(0, i)
        if ret and ret > 0 then
            if isrgn then
                regions[#regions + 1] = {index = idx, name = name, start = pos, ["end"] = rgnend, color = color}
            else
                markers[#markers + 1] = {index = idx, name = name, position = pos, color = color}
            end
        end
    end

    local tracks = json_array({})
    local tc = reaper.CountTracks(0)
    for t = 0, tc - 1 do
        local tr = reaper.GetTrack(0, t)
        if tr then
            local _, name = reaper.GetTrackName(tr)
            local _, guid = reaper.GetSetMediaTrackInfo_String(tr, "GUID", "", false)
            local _, role = reaper.GetSetMediaTrackInfo_String(tr, "P_EXT:role", "", false)
            if role and role ~= "" then role = role:gsub("^role:", "") else role = nil end

            local vol = reaper.GetMediaTrackInfo_Value(tr, "D_VOL")
            local pan = reaper.GetMediaTrackInfo_Value(tr, "D_PAN")

            local sends = json_array({})
            local send_cnt = reaper.GetTrackNumSends(tr, 0)
            for s = 0, send_cnt - 1 do
                local dest = reaper.GetTrackSendInfo_Value(tr, 0, s, "P_DESTTRACK")
                local dest_idx = -1
                local dest_name = ""
                if dest then
                    dest_idx = math.floor(reaper.GetMediaTrackInfo_Value(dest, "IP_TRACKNUMBER")) - 1
                    local _, dn = reaper.GetTrackName(dest)
                    dest_name = dn or ""
                end
                local svol = reaper.GetTrackSendInfo_Value(tr, 0, s, "D_VOL")
                sends[#sends + 1] = {
                    index = s,
                    dest_track_index = dest_idx,
                    dest_track_name = dest_name,
                    volume_db = linear_to_db(svol),
                    pan = reaper.GetTrackSendInfo_Value(tr, 0, s, "D_PAN"),
                    muted = reaper.GetTrackSendInfo_Value(tr, 0, s, "B_MUTE") == 1,
                }
            end

            local fx_list = json_array({})
            local fx_cnt = reaper.TrackFX_GetCount(tr)
            for f = 0, fx_cnt - 1 do
                local _, fx_name = reaper.TrackFX_GetFXName(tr, f, "")
                local _, preset = reaper.TrackFX_GetPreset(tr, f, "")
                local fx_entry = {
                    index = f,
                    name = fx_name or "",
                    enabled = reaper.TrackFX_GetEnabled(tr, f),
                    offline = reaper.TrackFX_GetOffline(tr, f),
                    preset = preset or "",
                    num_params = reaper.TrackFX_GetNumParams(tr, f),
                }
                if include_fx_params then
                    local params = json_array({})
                    local limit = math.min(fx_entry.num_params, 128)
                    for p = 0, limit - 1 do
                        local _, pn = reaper.TrackFX_GetParamName(tr, f, p, "")
                        local pv, pmin, pmax = reaper.TrackFX_GetParam(tr, f, p)
                        local norm = reaper.TrackFX_GetParamNormalized(tr, f, p)
                        local _, fmt = reaper.TrackFX_GetFormattedParamValue(tr, f, p, "")
                        params[#params + 1] = {
                            index = p,
                            name = pn or "",
                            value = pv,
                            normalized = norm,
                            formatted = fmt or "",
                            min = pmin,
                            max = pmax,
                        }
                    end
                    fx_entry.params = params
                end
                fx_list[#fx_list + 1] = fx_entry
            end

            local items = json_array({})
            local ic = reaper.CountTrackMediaItems(tr)
            for i = 0, ic - 1 do
                local it = reaper.GetTrackMediaItem(tr, i)
                if it then
                    local ipos = reaper.GetMediaItemInfo_Value(it, "D_POSITION")
                    local ilen = reaper.GetMediaItemInfo_Value(it, "D_LENGTH")
                    local take = reaper.GetActiveTake(it)
                    local is_midi = take and reaper.TakeIsMIDI(take) or false
                    local note_count = 0
                    local notes_out = nil
                    if is_midi and take then
                        local _, nc = reaper.MIDI_CountEvts(take)
                        note_count = nc
                        if include_midi_notes then
                            notes_out = json_array({})
                            local nlim = math.min(nc, 512)
                            for j = 0, nlim - 1 do
                                local ok_n, sel, muted, sp, ep, ch, pitch, vel = reaper.MIDI_GetNote(take, j)
                                if ok_n then
                                    local sqn = reaper.MIDI_GetProjQNFromPPQPos(take, sp)
                                    local eqn = reaper.MIDI_GetProjQNFromPPQPos(take, ep)
                                    notes_out[#notes_out + 1] = {
                                        pitch = pitch,
                                        note = pitch_to_name(pitch),
                                        start_beat = sqn,
                                        duration_beats = eqn - sqn,
                                        velocity = vel,
                                        channel = ch,
                                        muted = muted,
                                    }
                                end
                            end
                        end
                    end
                    local _, sb = reaper.TimeMap2_timeToBeats(0, ipos)
                    local item_entry = {
                        index = i,
                        position = ipos,
                        length = ilen,
                        start_beat = sb,
                        name = take and reaper.GetTakeName(take) or "",
                        is_midi = is_midi,
                        note_count = note_count,
                    }
                    if notes_out then item_entry.notes = notes_out end
                    items[#items + 1] = item_entry
                end
            end

            tracks[#tracks + 1] = {
                index = t,
                name = name or "",
                guid = guid or "",
                role = role,
                folder_depth = reaper.GetMediaTrackInfo_Value(tr, "I_FOLDERDEPTH"),
                volume_linear = vol,
                volume_db = linear_to_db(vol),
                pan = pan,
                muted = reaper.GetMediaTrackInfo_Value(tr, "B_MUTE") == 1,
                soloed = reaper.GetMediaTrackInfo_Value(tr, "I_SOLO") > 0,
                armed = reaper.GetMediaTrackInfo_Value(tr, "I_RECARM") == 1,
                main_send = reaper.GetMediaTrackInfo_Value(tr, "B_MAINSEND") == 1,
                color = reaper.GetTrackColor(tr),
                fx = fx_list,
                sends = sends,
                items = items,
            }
        end
    end

    return {
        ok = true,
        snapshot = {
            project_name = proj_name,
            project_path = proj_path,
            project_file = proj_file or "",
            dirty = reaper.IsProjectDirty(0) ~= 0,
            length_seconds = reaper.GetProjectLength(0),
            tempo = reaper.Master_GetTempo(),
            time_signature = {numerator = ts_num, denominator = ts_denom},
            play_state = reaper.GetPlayState(),
            repeat_enabled = reaper.GetSetRepeat(-1) == 1,
            cursor_seconds = cursor,
            cursor_bar = (cur_measures or 0) + 1,
            cursor_beat = (cur_fullbeats or 0),
            time_selection = {start = ts_start, ["end"] = ts_end},
            loop_range = {start = lp_start, ["end"] = lp_end},
            track_count = tc,
            markers = markers,
            regions = regions,
            tracks = tracks,
        }
    }
end

local function WriteMIDINotesBatch(track_index, notes, start_bar, length_bars, clear_existing, item_index)
    local track = resolve_track(track_index)
    if not track then
        return {ok = false, error = "Track not found at index " .. tostring(track_index)}
    end
    if type(notes) ~= "table" then
        return {ok = false, error = "notes must be an array"}
    end

    reaper.Undo_BeginBlock2(0)
    reaper.PreventUIRefresh(1)

    local s_bar = tonumber(start_bar) or 1
    local l_bars = tonumber(length_bars) or 4
    local item_start_qn = reaper.TimeMap2_beatsToTime and nil or 0
    local start_time = reaper.TimeMap2_beatsToTime(0, 0, s_bar - 1)
    local end_time = reaper.TimeMap2_beatsToTime(0, 0, (s_bar - 1) + l_bars)
    if end_time <= start_time then
        end_time = start_time + 4.0
    end

    local item = nil
    local used_item_index = -1
    if item_index ~= nil and item_index >= 0 then
        item = reaper.GetTrackMediaItem(track, item_index)
        used_item_index = item_index
    end
    if not item then
        item = reaper.CreateNewMIDIItemInProj(track, start_time, end_time, false)
        if not item then
            reaper.PreventUIRefresh(-1)
            reaper.Undo_EndBlock2(0, "Write MIDI notes batch", -1)
            return {ok = false, error = "Failed to create MIDI item"}
        end
        for i = 0, reaper.CountTrackMediaItems(track) - 1 do
            if reaper.GetTrackMediaItem(track, i) == item then
                used_item_index = i
                break
            end
        end
    end

    local take = reaper.GetActiveTake(item)
    if not take or not reaper.TakeIsMIDI(take) then
        reaper.PreventUIRefresh(-1)
        reaper.Undo_EndBlock2(0, "Write MIDI notes batch", -1)
        return {ok = false, error = "Target item is not a MIDI take"}
    end

    if clear_existing then
        local _, nc = reaper.MIDI_CountEvts(take)
        for i = nc - 1, 0, -1 do
            reaper.MIDI_DeleteNote(take, i)
        end
    end

    -- Anchor beat 0 of the note list to the item start in project QN
    local item_pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
    local base_qn = reaper.TimeMap2_timeToQN(0, item_pos)
    local max_end_time = reaper.GetMediaItemInfo_Value(item, "D_POSITION") + reaper.GetMediaItemInfo_Value(item, "D_LENGTH")

    local inserted = 0
    for _, n in ipairs(notes) do
        if type(n) == "table" then
            local pitch = parse_pitch(n.pitch ~= nil and n.pitch or n.note or 60)
            local start_beat = tonumber(n.start_beat or n.beat or n.start or 0) or 0
            local dur_beats = tonumber(n.duration_beats or n.duration or n.length or 0.5) or 0.5
            local vel = math.max(1, math.min(127, math.floor(tonumber(n.velocity or n.vel or 100) or 100)))
            local chan = math.max(0, math.min(15, math.floor(tonumber(n.channel or n.chan or 0) or 0)))
            local muted = n.muted == true
            local selected = n.selected == true

            local sqn = base_qn + start_beat
            local eqn = sqn + math.max(dur_beats, 0.01)
            local sp = reaper.MIDI_GetPPQPosFromProjQN(take, sqn)
            local ep = reaper.MIDI_GetPPQPosFromProjQN(take, eqn)
            local nt_end = reaper.TimeMap2_QNToTime(0, eqn)
            if nt_end > max_end_time then
                max_end_time = nt_end
            end
            if reaper.MIDI_InsertNote(take, selected, muted, sp, ep, chan, pitch, vel, true) then
                inserted = inserted + 1
            end
        end
    end

    -- Extend item length if notes extend past initial length
    if max_end_time > item_pos + reaper.GetMediaItemInfo_Value(item, "D_LENGTH") then
        reaper.SetMediaItemInfo_Value(item, "D_LENGTH", max_end_time - item_pos)
    end

    reaper.MIDI_Sort(take)
    reaper.UpdateItemInProject(item)
    reaper.PreventUIRefresh(-1)
    reaper.UpdateArrange()
    reaper.Undo_EndBlock2(0, "Write MIDI notes batch", -1)

    return {
        ok = true,
        track_index = track_index,
        item_index = used_item_index,
        inserted = inserted,
        start_time = item_pos,
        end_time = max_end_time,
    }
end

local function ReadMIDINotesBatch(track_index, item_index)
    local items_to_read = {}
    if track_index == nil then
        for t = 0, reaper.CountTracks(0) - 1 do
            local tr = reaper.GetTrack(0, t)
            for i = 0, reaper.CountTrackMediaItems(tr) - 1 do
                items_to_read[#items_to_read + 1] = {t = t, i = i, item = reaper.GetTrackMediaItem(tr, i)}
            end
        end
    else
        local tr = resolve_track(track_index)
        if not tr then
            return {ok = false, error = "Track not found at index " .. tostring(track_index)}
        end
        if item_index ~= nil and item_index >= 0 then
            local it = reaper.GetTrackMediaItem(tr, item_index)
            if not it then
                return {ok = false, error = "Item not found at index " .. tostring(item_index)}
            end
            items_to_read[#items_to_read + 1] = {t = track_index, i = item_index, item = it}
        else
            for i = 0, reaper.CountTrackMediaItems(tr) - 1 do
                items_to_read[#items_to_read + 1] = {t = track_index, i = i, item = reaper.GetTrackMediaItem(tr, i)}
            end
        end
    end

    local all_notes = json_array({})
    local min_pitch, max_pitch = nil, nil
    for _, entry in ipairs(items_to_read) do
        local take = reaper.GetActiveTake(entry.item)
        if take and reaper.TakeIsMIDI(take) then
            local _, nc = reaper.MIDI_CountEvts(take)
            local item_pos = reaper.GetMediaItemInfo_Value(entry.item, "D_POSITION")
            local item_qn = reaper.TimeMap2_timeToQN(0, item_pos)
            for j = 0, nc - 1 do
                local ok_n, sel, muted, sp, ep, ch, pitch, vel = reaper.MIDI_GetNote(take, j)
                if ok_n then
                    local sqn = reaper.MIDI_GetProjQNFromPPQPos(take, sp)
                    local eqn = reaper.MIDI_GetProjQNFromPPQPos(take, ep)
                    local st = reaper.MIDI_GetProjTimeFromPPQPos(take, sp)
                    if not min_pitch or pitch < min_pitch then min_pitch = pitch end
                    if not max_pitch or pitch > max_pitch then max_pitch = pitch end
                    all_notes[#all_notes + 1] = {
                        track_index = entry.t,
                        item_index = entry.i,
                        note_index = j,
                        pitch = pitch,
                        note_name = pitch_to_name(pitch),
                        start_beat = sqn - item_qn,
                        project_beat = sqn,
                        duration_beats = eqn - sqn,
                        start_time = st,
                        velocity = vel,
                        channel = ch,
                        selected = sel,
                        muted = muted,
                    }
                end
            end
        end
    end

    return {
        ok = true,
        count = #all_notes,
        min_pitch = min_pitch,
        max_pitch = max_pitch,
        notes = all_notes,
    }
end

local function SplitItemsAtPosition(pos, track_index)
    local split_pos = tonumber(pos)
    if split_pos == nil then
        split_pos = reaper.GetCursorPosition()
    end

    local targets = {}
    if track_index ~= nil then
        local tr = resolve_track(track_index)
        if tr then
            for i = 0, reaper.CountTrackMediaItems(tr) - 1 do
                targets[#targets + 1] = reaper.GetTrackMediaItem(tr, i)
            end
        end
    else
        local sel_cnt = reaper.CountSelectedMediaItems(0)
        if sel_cnt > 0 then
            for i = 0, sel_cnt - 1 do
                targets[#targets + 1] = reaper.GetSelectedMediaItem(0, i)
            end
        else
            for t = 0, reaper.CountTracks(0) - 1 do
                local tr = reaper.GetTrack(0, t)
                for i = 0, reaper.CountTrackMediaItems(tr) - 1 do
                    targets[#targets + 1] = reaper.GetTrackMediaItem(tr, i)
                end
            end
        end
    end

    local splits = 0
    for _, item in ipairs(targets) do
        local ipos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
        local ilen = reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
        if split_pos > ipos + 1e-4 and split_pos < ipos + ilen - 1e-4 then
            local new_item = reaper.SplitMediaItem(item, split_pos)
            if new_item then splits = splits + 1 end
        end
    end
    reaper.UpdateArrange()
    return {ok = true, position = split_pos, splits = splits}
end

local function FadeItems(direction, duration, track_index)
    local dur = math.max(0.0, tonumber(duration) or 0.1)
    local targets = {}
    if track_index ~= nil then
        local tr = resolve_track(track_index)
        if tr then
            for i = 0, reaper.CountTrackMediaItems(tr) - 1 do
                targets[#targets + 1] = reaper.GetTrackMediaItem(tr, i)
            end
        end
    else
        local sel_cnt = reaper.CountSelectedMediaItems(0)
        if sel_cnt > 0 then
            for i = 0, sel_cnt - 1 do
                targets[#targets + 1] = reaper.GetSelectedMediaItem(0, i)
            end
        else
            for t = 0, reaper.CountTracks(0) - 1 do
                local tr = reaper.GetTrack(0, t)
                for i = 0, reaper.CountTrackMediaItems(tr) - 1 do
                    targets[#targets + 1] = reaper.GetTrackMediaItem(tr, i)
                end
            end
        end
    end

    local dir = (direction or "in"):lower()
    local updated = 0
    for _, item in ipairs(targets) do
        local ilen = reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
        local d = math.min(dur, ilen * 0.5)
        if dir == "in" or dir == "both" then
            reaper.SetMediaItemInfo_Value(item, "D_FADEINLEN", d)
        end
        if dir == "out" or dir == "both" then
            reaper.SetMediaItemInfo_Value(item, "D_FADEOUTLEN", d)
        end
        reaper.UpdateItemInProject(item)
        updated = updated + 1
    end
    reaper.UpdateArrange()
    return {ok = true, direction = dir, duration = dur, items_updated = updated}
end

local function ListInstalledFX(query, fx_type, limit)
    local q = (query or ""):lower():match("^%s*(.-)%s*$")
    local kind = (fx_type or "all"):lower()
    local max_n = tonumber(limit) or 50
    local tokens = {}
    if q ~= "" then
        for tok in q:gmatch("%S+") do
            tokens[#tokens + 1] = tok
        end
    end

    local matches = {}
    local total_scanned = 0
    local idx = 0

    while true do
        local ok_fx, name, ident = reaper.EnumInstalledFX(idx)
        if not ok_fx or not name then break end
        total_scanned = total_scanned + 1
        local nl = name:lower()
        local il = (ident or ""):lower()
        local combined = nl .. " " .. il

        local fmt = name:match("^(%w+):") or ""
        local developer = name:match("%(([^()]+)%)%s*$" ) or ""
        local is_inst = nl:find("vsti") ~= nil or nl:find("aui") ~= nil or nl:find("clapi") ~= nil
                        or nl:find("synth") ~= nil or nl:find("sampler") ~= nil or nl:find("dls") ~= nil
        local type_ok = (kind == "all")
                        or (kind == "instrument" and is_inst)
                        or (kind == "effect" and not is_inst)

        local query_ok = true
        for _, tok in ipairs(tokens) do
            if not combined:find(tok, 1, true) then
                query_ok = false
                break
            end
        end

        if type_ok and query_ok then
            -- Strip "VSTi: " etc. prefix for exact/prefix ranking
            local bare = nl:gsub("^%w+:%s*", "")
            local score = 1
            if q == "" then
                score = 1
            elseif bare == q or nl == q then
                score = 100
            elseif bare:sub(1, #q) == q then
                score = 80
            elseif bare:find(q, 1, true) then
                score = 60
            elseif nl:find(q, 1, true) then
                score = 50
            else
                -- Multi-token match score weighted by how early tokens match
                score = 20 + #tokens * 5
                for _, tok in ipairs(tokens) do
                    if bare:find(tok, 1, true) then score = score + 10 end
                end
            end
            matches[#matches + 1] = {
                name = name,
                ident = ident or "",
                format = fmt,
                developer = developer,
                is_instrument = is_inst,
                score = score,
            }
        end
        idx = idx + 1
    end

    table.sort(matches, function(a, b)
        if a.score ~= b.score then return a.score > b.score end
        return a.name:lower() < b.name:lower()
    end)

    local results = json_array({})
    local out_n = math.min(#matches, max_n)
    for i = 1, out_n do
        results[i] = matches[i]
    end

    return {ok = true, total_scanned = total_scanned, count = #results, plugins = results}
end

local function InspectTrackFX(track_index, fx_index)
    local tr = resolve_track(track_index)
    if not tr then
        return {ok = false, error = "Track not found at index " .. tostring(track_index)}
    end
    local fx_idx = tonumber(fx_index) or 0
    local fx_cnt = reaper.TrackFX_GetCount(tr)
    if fx_idx < 0 or fx_idx >= fx_cnt then
        return {ok = false, error = "FX index out of range: " .. tostring(fx_idx) .. " (count=" .. tostring(fx_cnt) .. ")"}
    end
    local _, fx_name = reaper.TrackFX_GetFXName(tr, fx_idx, "")
    local _, preset = reaper.TrackFX_GetPreset(tr, fx_idx, "")
    local num_params = reaper.TrackFX_GetNumParams(tr, fx_idx)
    local params = json_array({})
    for p = 0, num_params - 1 do
        local _, pname = reaper.TrackFX_GetParamName(tr, fx_idx, p, "")
        local pv, pmin, pmax = reaper.TrackFX_GetParam(tr, fx_idx, p)
        local norm = reaper.TrackFX_GetParamNormalized(tr, fx_idx, p)
        local _, fmt = reaper.TrackFX_GetFormattedParamValue(tr, fx_idx, p, "")
        params[#params + 1] = {
            index = p,
            name = pname or "",
            value = pv,
            normalized = norm,
            formatted = fmt or "",
            min = pmin,
            max = pmax,
        }
    end
    return {
        ok = true,
        track_index = track_index,
        fx_index = fx_idx,
        name = fx_name or "",
        enabled = reaper.TrackFX_GetEnabled(tr, fx_idx),
        offline = reaper.TrackFX_GetOffline(tr, fx_idx),
        preset = preset or "",
        num_params = num_params,
        params = params,
    }
end

local function SetTrackFXParams(track_index, fx_index, params, normalized)
    local tr = resolve_track(track_index)
    if not tr then
        return {ok = false, error = "Track not found at index " .. tostring(track_index)}
    end
    local fx_idx = tonumber(fx_index) or 0
    if fx_idx < 0 or fx_idx >= reaper.TrackFX_GetCount(tr) then
        return {ok = false, error = "FX index out of range"}
    end
    local use_norm = (normalized == nil) and true or (normalized == true)
    local num_params = reaper.TrackFX_GetNumParams(tr, fx_idx)
    local names = {}
    for p = 0, num_params - 1 do
        local _, pn = reaper.TrackFX_GetParamName(tr, fx_idx, p, "")
        names[p] = (pn or "")
    end

    local updated = json_array({})
    local missing = json_array({})
    for k, v in pairs(params or {}) do
        local target_p = nil
        local as_num = tonumber(k)
        if as_num and as_num == math.floor(as_num) and as_num >= 0 and as_num < num_params then
            target_p = as_num
        else
            local kl = tostring(k):lower()
            for p = 0, num_params - 1 do
                if names[p]:lower() == kl then
                    target_p = p
                    break
                end
            end
            if target_p == nil then
                for p = 0, num_params - 1 do
                    if names[p]:lower():find(kl, 1, true) then
                        target_p = p
                        break
                    end
                end
            end
        end

        if target_p ~= nil then
            local val = tonumber(v) or 0.0
            if use_norm then
                val = math.max(0.0, math.min(1.0, val))
                reaper.TrackFX_SetParamNormalized(tr, fx_idx, target_p, val)
            else
                reaper.TrackFX_SetParam(tr, fx_idx, target_p, val)
            end
            local _, fmt = reaper.TrackFX_GetFormattedParamValue(tr, fx_idx, target_p, "")
            updated[#updated + 1] = {
                index = target_p,
                name = names[target_p],
                value = val,
                formatted = fmt or "",
            }
        else
            missing[#missing + 1] = tostring(k)
        end
    end

    return {ok = true, updated = updated, missing = missing}
end

local function InsertEnvelopePointsBatch(track_index, envelope_name, points, clear_existing)
    local tr = resolve_track(track_index)
    if not tr then
        return {ok = false, error = "Track not found at index " .. tostring(track_index)}
    end
    local env = reaper.GetTrackEnvelopeByName(tr, envelope_name)
    if not env then
        -- Auto-create/show common envelopes
        reaper.SetOnlyTrackSelected(tr)
        local el = (envelope_name or ""):lower()
        if el == "volume" then
            reaper.Main_OnCommand(40406, 0)
        elseif el == "pan" then
            reaper.Main_OnCommand(40407, 0)
        elseif el == "mute" then
            reaper.Main_OnCommand(40867, 0)
        end
        env = reaper.GetTrackEnvelopeByName(tr, envelope_name)
    end
    if not env then
        return {ok = false, error = "Envelope not found: " .. tostring(envelope_name)}
    end

    if clear_existing then
        local cnt = reaper.CountEnvelopePoints(env)
        for i = cnt - 1, 0, -1 do
            reaper.DeleteEnvelopePointEx(env, -1, i)
        end
    end

    local inserted = 0
    for _, pt in ipairs(points or {}) do
        if type(pt) == "table" then
            local t = tonumber(pt.time or pt[1] or 0) or 0
            local val = tonumber(pt.value or pt[2] or 1.0) or 1.0
            local shape = math.floor(tonumber(pt.shape or pt[3] or 0) or 0)
            local tension = tonumber(pt.tension or pt[4] or 0) or 0
            if reaper.InsertEnvelopePoint(env, t, val, shape, tension, false, true) then
                inserted = inserted + 1
            end
        end
    end
    reaper.Envelope_SortPoints(env)
    reaper.UpdateArrange()
    return {ok = true, envelope = envelope_name, inserted = inserted, total_points = reaper.CountEnvelopePoints(env)}
end

local function SetTrackColorRGB(track_index, r, g, b)
    local tr = resolve_track(track_index)
    if not tr then
        return {ok = false, error = "Track not found at index " .. tostring(track_index)}
    end
    local native = reaper.ColorToNative(math.floor(r), math.floor(g), math.floor(b)) | 0x01000000
    reaper.SetTrackColor(tr, native)
    return {ok = true, color = native}
end

local function GroupTracksIntoFolder(track_indices, folder_name)
    if type(track_indices) ~= "table" or #track_indices == 0 then
        return {ok = false, error = "track_indices must be a non-empty list"}
    end
    local sorted = {}
    for _, idx in ipairs(track_indices) do
        sorted[#sorted + 1] = math.floor(idx)
    end
    table.sort(sorted)
    local first_idx = sorted[1]
    local last_idx = sorted[#sorted]
    if first_idx < 0 or last_idx >= reaper.CountTracks(0) then
        return {ok = false, error = "Track index out of range"}
    end

    reaper.Undo_BeginBlock2(0)
    reaper.InsertTrackAtIndex(first_idx, true)
    local folder_track = reaper.GetTrack(0, first_idx)
    reaper.GetSetMediaTrackInfo_String(folder_track, "P_NAME", folder_name or "Group", true)
    reaper.SetMediaTrackInfo_Value(folder_track, "I_FOLDERDEPTH", 1)

    -- Shift last child index by +1 because folder track was inserted before first_idx
    local shifted_last = last_idx + 1
    local last_child = reaper.GetTrack(0, shifted_last)
    if last_child then
        local cur_depth = reaper.GetMediaTrackInfo_Value(last_child, "I_FOLDERDEPTH")
        reaper.SetMediaTrackInfo_Value(last_child, "I_FOLDERDEPTH", cur_depth - 1)
    end
    reaper.TrackList_AdjustWindows(false)
    reaper.Undo_EndBlock2(0, "Group tracks into folder", -1)
    return {ok = true, folder_track_index = first_idx, folder_name = folder_name or "Group"}
end

local BLOCKED_LUA_REAPER_FUNCS = {
    ShowMessageBox = true,
    MB = true,
    GetUserInputs = true,
    DoActionShortcutDialog = true,
    EditTempoTimeSigMarker = true,
    Main_SaveProject = true,
}

local BLOCKED_MODAL_ACTIONS = {
    [41824] = true, -- File: Render project to disk... (modal)
    [41825] = true, -- File: Render project using most recent settings (if unset)
    [40015] = true, -- File: Render project...
    [40022] = true, -- File: Save project as...
    [40025] = true, -- File: Open project...
}

local function ExecuteLua(code, undo_label)
    if type(code) ~= "string" or code == "" then
        return {ok = false, error = "code must be a non-empty string"}
    end

    -- Build a sandboxed reaper proxy blocking modal dialogs
    local safe_reaper = setmetatable({}, {
        __index = function(_, k)
            if BLOCKED_LUA_REAPER_FUNCS[k] then
                return function()
                    error("REAPER function '" .. tostring(k) .. "' is blocked in execute_lua because it opens a modal dialog or risks hanging the bridge")
                end
            end
            if k == "Main_OnCommand" or k == "Main_OnCommandEx" then
                return function(cmd, flag, proj)
                    if BLOCKED_MODAL_ACTIONS[cmd] then
                        error("Action " .. tostring(cmd) .. " is blocked in execute_lua because it opens a modal dialog")
                    end
                    if k == "Main_OnCommandEx" then
                        return reaper.Main_OnCommandEx(cmd, flag or 0, proj or 0)
                    end
                    return reaper.Main_OnCommand(cmd, flag or 0)
                end
            end
            return reaper[k]
        end,
        __newindex = function()
            error("reaper table is read-only inside execute_lua")
        end
    })

    local env = {
        reaper = safe_reaper,
        math = math,
        string = string,
        table = table,
        utf8 = utf8,
        pairs = pairs,
        ipairs = ipairs,
        next = next,
        select = select,
        tonumber = tonumber,
        tostring = tostring,
        type = type,
        pcall = pcall,
        xpcall = xpcall,
        error = error,
        assert = assert,
        unpack = table.unpack,
        json_array = json_array,
        -- Note: os, io, package, require, dofile, loadfile, debug intentionally omitted
    }

    local chunk, load_err = load(code, "=execute_lua", "t", env)
    if not chunk then
        return {ok = false, error = "Lua compile error: " .. tostring(load_err)}
    end

    reaper.Undo_BeginBlock2(0)
    reaper.PreventUIRefresh(1)
    local ok, res = pcall(chunk)
    reaper.PreventUIRefresh(-1)
    reaper.UpdateArrange()
    reaper.Undo_EndBlock2(0, undo_label or "MCP Lua Script", -1)

    if not ok then
        return {ok = false, error = "Lua runtime error: " .. tostring(res)}
    end
    return {ok = true, ret = res}
end

-- Export function table for DSL
DSL_FUNCTIONS = {
    -- Track info
    GetTrackInfo = GetTrackInfo,
    GetAllTracksInfo = GetAllTracksInfo,
    SetTrackNotes = SetTrackNotes,
    
    -- Time operations
    GetCursorPosition = GetCursorPosition,
    GetTimeSelection = GetTimeSelection,
    SetTimeSelection = SetTimeSelection,
    GetLoopTimeRange = GetLoopTimeRange,
    BarsToTime = BarsToTime,
    FindRegion = FindRegion,
    FindMarker = FindMarker,
    
    -- Item operations
    GetSelectedItems = GetSelectedItems,
    GetAllItems = GetAllItems,
    GetTrackItems = GetTrackItems,
    CreateMIDIItem = CreateMIDIItem,
    CreateAudioItem = CreateAudioItem,
    SetItemLoopSource = SetItemLoopSource,
    InsertMIDINote = InsertMIDINote,
    QuantizeItem = QuantizeItem,
    
    -- Track operations
    GetTrackVolume = GetTrackVolume,
    SetTrackVolume = SetTrackVolume,
    GetTrackPan = GetTrackPan,
    SetTrackPan = SetTrackPan,
    SetTrackMute = SetTrackMute,
    SetTrackSolo = SetTrackSolo,
    
    -- Transport
    Play = Play,
    Stop = Stop,
    GetTempo = GetTempo,
    SetTempo = SetTempo,
    GetTimeSignature = GetTimeSignature,

    -- Item copy/paste
    SelectItemsOnTrackByPosition = SelectItemsOnTrackByPosition,
    CopyItemsToPosition = CopyItemsToPosition,

    -- Agentic & diagnostic helpers
    __bridge_ping = BridgePing,
    GetProjectLength = GetProjectLength,
    GetTrackCount = GetTrackCount,
    GetTrackByGUID = GetTrackByGUID,
    GetMediaItemTrack = GetMediaItemTrack,
    GetCurrentProjectIndex = GetCurrentProjectIndex,
    SetMediaItemInfoValueByIndex = SetMediaItemInfoValueByIndex,
    GetMediaItemInfoValueByIndex = GetMediaItemInfoValueByIndex,
    ResetTestProject = ResetTestProject,
    GetProjectSnapshot = GetProjectSnapshot,
    WriteMIDINotesBatch = WriteMIDINotesBatch,
    ReadMIDINotesBatch = ReadMIDINotesBatch,
    SplitItemsAtPosition = SplitItemsAtPosition,
    FadeItems = FadeItems,
    ListInstalledFX = ListInstalledFX,
    InspectTrackFX = InspectTrackFX,
    SetTrackFXParams = SetTrackFXParams,
    InsertEnvelopePointsBatch = InsertEnvelopePointsBatch,
    SetTrackColorRGB = SetTrackColorRGB,
    GroupTracksIntoFolder = GroupTracksIntoFolder,
    ExecuteLua = ExecuteLua
}

-- Which request files are actually on disk right now.
--
-- This used to be a literal `for i = 1, 1000` probe. Two problems: it cost a
-- thousand file_exists() calls on every defer tick whether or not anything was
-- pending, and -- the one that bites -- it silently ignored any id outside that
-- window. A client writing request_7000.json got no reply, no error and no log
-- line; the requests just piled up in the directory forever.
local function pending_request_ids()
    local ids = {}
    local idx = 0
    while true do
        local name = reaper.EnumerateFiles(bridge_dir, idx)
        if not name then break end
        local id_str = name:match('^request_(%d+)%.json$')
        if id_str then
            ids[#ids + 1] = {num = tonumber(id_str) or 0, str = id_str}
        end
        idx = idx + 1
    end
    table.sort(ids, function(a, b) return a.num < b.num end)
    return ids
end

-- Main processing function
local function process_request()
    -- Only the requests that exist -- see pending_request_ids above.
    for _, req_entry in ipairs(pending_request_ids()) do
        local i = req_entry.str
        local numbered_request_file = bridge_dir .. 'request_' .. i .. '.json'
        local numbered_response_file = bridge_dir .. 'response_' .. i .. '.json'
        
        if file_exists(numbered_request_file) then
            -- Wrap in pcall to catch any errors
            local ok, err = pcall(function()
                -- Read and process request
                local request_data = read_file(numbered_request_file)
                if not request_data or request_data == "" then
                    write_file(numbered_response_file, encode_json({ok = false, error = "Empty request file"}))
                else
                    debug_log("Processing request " .. i .. ": " .. request_data .. "\n")
                    
                    -- Parse the request
                    local request = decode_json(request_data)
                    if not (request and request.func) then
                        write_file(numbered_response_file, encode_json({ok = false, error = "Malformed JSON request"}))
                    else
                        local fname = request.func
                        local args, args_n = hydrate_args(request.args)
                    
                    -- Call the REAPER function
                    local response = {ok = false}
                    
                    -- Handle all API functions
                    if DSL_FUNCTIONS[fname] then
                        local result = DSL_FUNCTIONS[fname](table.unpack(args, 1, args_n))
                        -- Copy all fields from result to response
                        for k, v in pairs(result) do
                            response[k] = v
                        end
                    
                    elseif fname == "InsertTrackAtIndex" then
                        if #args >= 2 then
                            reaper.InsertTrackAtIndex(args[1], args[2])
                            response.ok = true
                        else
                            response.error = "InsertTrackAtIndex requires 2 arguments"
                        end
                    
                    elseif fname == "CountTracks" then
                        local count = reaper.CountTracks(args[1] or 0)
                        response.ok = true
                        response.ret = count
                    
                    elseif fname == "GetAppVersion" then
                        local version = reaper.GetAppVersion()
                        response.ok = true
                        response.ret = version
                    
                    elseif fname == "GetTrack" then
                        if #args >= 2 then
                            local track = reaper.GetTrack(args[1], args[2])
                            response.ok = true
                            response.ret = track
                        else
                            response.error = "GetTrack requires 2 arguments"
                        end
                    
                    elseif fname == "CreateTrackSend" then
                        -- Create a send between two tracks
                        if #args >= 2 then
                            local src_track = nil
                            local dest_track = nil
                            
                            -- Handle source track
                            if type(args[1]) == "number" then
                                src_track = reaper.GetTrack(0, args[1])
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use source track pointer from previous call - use track index instead"
                                response.ok = false
                            elseif type(args[1]) == "userdata" then
                                src_track = args[1]
                            end
                            
                            -- Handle destination track
                            if src_track and type(args[2]) == "number" then
                                dest_track = reaper.GetTrack(0, args[2])
                            elseif src_track and type(args[2]) == "table" and args[2].__ptr then
                                response.error = "Cannot use destination track pointer from previous call - use track index instead"
                                response.ok = false
                                src_track = nil  -- Clear to prevent partial operation
                            elseif src_track and type(args[2]) == "userdata" then
                                dest_track = args[2]
                            end
                            
                            if src_track and dest_track then
                                local send_idx = reaper.CreateTrackSend(src_track, dest_track)
                                response.ok = true
                                response.ret = send_idx
                            elseif not src_track then
                                if not response.error then
                                    response.error = "Source track not found"
                                end
                                response.ok = false
                            else
                                if not response.error then
                                    response.error = "Destination track not found"
                                end
                                response.ok = false
                            end
                        else
                            response.error = "CreateTrackSend requires 2 arguments (source_track, dest_track)"
                            response.ok = false
                        end
                    
                    elseif fname == "SetTrackSendUIVol" then
                        -- Set track send UI volume
                        if #args >= 4 then
                            local track = nil
                            
                            -- Handle track parameter
                            if type(args[1]) == "number" then
                                track = reaper.GetTrack(0, args[1])
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use track pointer from previous call - use track index instead"
                                response.ok = false
                            elseif type(args[1]) == "userdata" then
                                track = args[1]
                            end
                            
                            if track then
                                local send_idx = args[2]
                                local volume = args[3]
                                local relative = args[4]
                                
                                local result = reaper.SetTrackSendUIVol(track, send_idx, volume, relative)
                                response.ok = true
                                response.ret = result
                            else
                                if not response.error then
                                    response.error = "Track not found"
                                end
                                response.ok = false
                            end
                        else
                            response.error = "SetTrackSendUIVol requires 4 arguments (track, send_index, volume, relative)"
                            response.ok = false
                        end
                    
                    elseif fname == "SetTrackSendUIPan" then
                        -- Set track send UI pan
                        if #args >= 4 then
                            local track = nil
                            
                            -- Handle track parameter
                            if type(args[1]) == "number" then
                                track = reaper.GetTrack(0, args[1])
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use track pointer from previous call - use track index instead"
                                response.ok = false
                            elseif type(args[1]) == "userdata" then
                                track = args[1]
                            end
                            
                            if track then
                                local send_idx = args[2]
                                local pan = args[3]
                                local relative = args[4]
                                
                                local result = reaper.SetTrackSendUIPan(track, send_idx, pan, relative)
                                response.ok = true
                                response.ret = result
                            else
                                if not response.error then
                                    response.error = "Track not found"
                                end
                                response.ok = false
                            end
                        else
                            response.error = "SetTrackSendUIPan requires 4 arguments (track, send_index, pan, relative)"
                            response.ok = false
                        end
                    
                    elseif fname == "SetTrackSendInfo_Value" then
                        -- Set track send info value
                        if #args >= 5 then
                            local track = nil
                            
                            -- Handle track parameter
                            if type(args[1]) == "number" then
                                track = reaper.GetTrack(0, args[1])
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use track pointer from previous call - use track index instead"
                                response.ok = false
                            elseif type(args[1]) == "userdata" then
                                track = args[1]
                            end
                            
                            if track then
                                local category = args[2]
                                local send_idx = args[3]
                                local param_name = args[4]
                                local value = args[5]
                                
                                local result = reaper.SetTrackSendInfo_Value(track, category, send_idx, param_name, value)
                                response.ok = true
                                response.ret = result
                            else
                                if not response.error then
                                    response.error = "Track not found"
                                end
                                response.ok = false
                            end
                        else
                            response.error = "SetTrackSendInfo_Value requires 5 arguments (track, category, send_index, param_name, value)"
                            response.ok = false
                        end
                    
                    elseif fname == "InsertEnvelopePoint" then
                        -- Insert envelope point
                        if #args >= 7 then
                            local envelope = args[1]
                            
                            -- Handle envelope pointer
                            if type(envelope) == "table" and envelope.__ptr then
                                response.error = "Cannot use envelope pointer from previous call - envelope objects cannot be reused"
                                response.ok = false
                            elseif type(envelope) == "userdata" then
                                -- It's a valid envelope object
                                local time = args[2]
                                local value = args[3]
                                local shape = args[4]
                                local tension = args[5]
                                local selected = args[6]
                                local noSort = args[7]
                                
                                local result = reaper.InsertEnvelopePoint(envelope, time, value, shape, tension, selected, noSort)
                                response.ok = result
                                response.ret = result
                            else
                                response.error = "Invalid envelope parameter"
                                response.ok = false
                            end
                        else
                            response.error = "InsertEnvelopePoint requires 7 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "SetTrackSelected" then
                        if #args >= 2 then
                            local track = reaper.GetTrack(0, args[1])
                            if track then
                                reaper.SetTrackSelected(track, args[2])
                                response.ok = true
                            else
                                response.error = "Track not found"
                            end
                        else
                            response.error = "SetTrackSelected requires 2 arguments"
                        end
                    
                    elseif fname == "GetTrackName" then
                        if #args >= 1 then
                            local track = args[1]
                            -- Handle track index or pointer object
                            if type(args[1]) == "number" then
                                -- It's a track index
                                if args[1] == -1 then
                                    -- Special case for master track
                                    track = reaper.GetMasterTrack(0)
                                else
                                    track = reaper.GetTrack(0, args[1])
                                end
                                if not track then
                                    response.error = "Track not found at index " .. tostring(args[1])
                                    response.ok = false
                                end
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                -- It's a pointer object - we can't use it
                                response.error = "Cannot use track pointer from previous call - use track index instead"
                                response.ok = false
                                track = nil
                            elseif type(args[1]) == "userdata" then
                                -- It's already a track object
                                track = args[1]
                            end
                            
                            if track then
                                local retval, name = reaper.GetTrackName(track)
                                response.ok = true
                                response.ret = name
                            end
                        else
                            response.error = "GetTrackName requires 1 argument"
                        end
                    
                    elseif fname == "SetTrackName" then
                        if #args >= 2 then
                            local track = reaper.GetTrack(0, args[1])
                            if track then
                                reaper.GetSetMediaTrackInfo_String(track, "P_NAME", args[2], true)
                                response.ok = true
                            else
                                response.error = "Track not found"
                            end
                        else
                            response.error = "SetTrackName requires 2 arguments"
                        end
                    
                    elseif fname == "GetMasterTrack" then
                        local track = reaper.GetMasterTrack(args[1] or 0)
                        response.ok = true
                        response.ret = track
                    
                    elseif fname == "DeleteTrack" then
                        if args[1] then
                            -- Check if it's a track index or a pointer object
                            local track = nil
                            if type(args[1]) == "number" then
                                -- It's a track index
                                track = reaper.GetTrack(0, args[1])
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                -- It's a pointer object - we can't use it directly
                                -- For now, return an error
                                response.error = "Cannot use track pointer from previous call - use DeleteTrackByIndex instead"
                                response.ok = false
                            else
                                track = args[1]  -- Assume it's already a track
                            end
                            
                            if track then
                                reaper.DeleteTrack(track)
                                response.ok = true
                            else
                                response.error = "Track not found"
                                response.ok = false
                            end
                        else
                            response.error = "DeleteTrack requires track pointer or index"
                        end
                    
                    elseif fname == "DeleteTrackByIndex" then
                        if args[1] then
                            local track = reaper.GetTrack(0, args[1])
                            if track then
                                reaper.DeleteTrack(track)
                                response.ok = true
                            else
                                response.error = "Track not found at index " .. tostring(args[1])
                                response.ok = false
                            end
                        else
                            response.error = "DeleteTrackByIndex requires track index"
                        end
                    
                    elseif fname == "GetMediaTrackInfo_Value" then
                        if #args >= 2 then
                            -- IMPORTANT: start `track` at nil. The previous
                            -- shape (`local track = args[1]`) let unknown
                            -- arg types (e.g. string) fall through to the
                            -- final `if track then` check (truthy in Lua),
                            -- crashing reaper.GetMediaTrackInfo_Value with
                            -- a non-pointer first arg.
                            local track = nil
                            if type(args[1]) == "number" then
                                if args[1] == -1 then
                                    track = reaper.GetMasterTrack(0)
                                else
                                    track = reaper.GetTrack(0, args[1])
                                end
                                if not track then
                                    response.error = "Track not found at index " .. tostring(args[1])
                                    response.ok = false
                                end
                            elseif type(args[1]) == "userdata" then
                                -- Real REAPER pointer (e.g. handed back from
                                -- GetTrack within the same request) — use as-is.
                                track = args[1]
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use track pointer from previous call - use track index instead"
                                response.ok = false
                            else
                                response.error = "Invalid track parameter type: " .. type(args[1])
                                response.ok = false
                            end

                            if track then
                                local value = reaper.GetMediaTrackInfo_Value(track, args[2])
                                response.ok = true
                                response.ret = value
                            end
                        else
                            response.error = "GetMediaTrackInfo_Value requires 2 arguments"
                        end
                    
                    elseif fname == "SetMediaTrackInfo_Value" then
                        if #args >= 3 then
                            local track = args[1]
                            -- Handle track index or pointer object
                            if type(args[1]) == "number" then
                                -- It's a track index
                                if args[1] == -1 then
                                    -- Special case for master track
                                    track = reaper.GetMasterTrack(0)
                                else
                                    track = reaper.GetTrack(0, args[1])
                                end
                                if not track then
                                    response.error = "Track not found at index " .. tostring(args[1])
                                    response.ok = false
                                end
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                -- It's a pointer object - we can't use it
                                response.error = "Cannot use track pointer from previous call - use track index instead"
                                response.ok = false
                                track = nil
                            end
                            
                            if track then
                                reaper.SetMediaTrackInfo_Value(track, args[2], args[3])
                                response.ok = true
                            end
                        else
                            response.error = "SetMediaTrackInfo_Value requires 3 arguments"
                        end
                    
                    elseif fname == "GetSetMediaTrackInfo_String" then
                        if #args >= 4 then
                            local track = args[1]
                            local param = args[2]
                            local newvalue = args[3]
                            local setnewvalue = args[4]
                            
                            -- Handle track index or pointer object
                            if type(args[1]) == "number" then
                                -- It's a track index
                                if args[1] == -1 then
                                    -- Special case for master track
                                    track = reaper.GetMasterTrack(0)
                                else
                                    track = reaper.GetTrack(0, args[1])
                                end
                                if not track then
                                    response.error = "Track not found at index " .. tostring(args[1])
                                    response.ok = false
                                end
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                -- It's a pointer object - we can't use it
                                response.error = "Cannot use track pointer from previous call - use track index instead"
                                response.ok = false
                                track = nil
                            elseif type(args[1]) == "userdata" then
                                -- It's already a track object
                                track = args[1]
                            end
                            
                            if track then
                                local ok, strval = reaper.GetSetMediaTrackInfo_String(track, param, newvalue, setnewvalue)
                                response.ok = ok
                                response.ret = strval
                            end
                        else
                            response.error = "GetSetMediaTrackInfo_String requires 4 arguments"
                        end
                    
                    elseif fname == "AddMediaItemToTrack" then
                        if args[1] then
                            local track = nil
                            -- Check if it's a track index (number) or a track object
                            if type(args[1]) == "number" then
                                -- It's a track index, get the track
                                track = reaper.GetTrack(0, args[1])
                            elseif type(args[1]) == "userdata" then
                                -- It's already a track object
                                track = args[1]
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                -- It's a pointer reference from a previous call - we can't use it
                                response.error = "Cannot use track pointer from previous call - bridge limitation"
                                response.ok = false
                            end
                            
                            if track then
                                local item = reaper.AddMediaItemToTrack(track)
                                response.ok = true
                                response.ret = item
                            else
                                response.error = "Invalid track parameter - provide track index or valid track object"
                                response.ok = false
                            end
                        else
                            response.error = "AddMediaItemToTrack requires track index or track object"
                        end
                    
                    elseif fname == "CountMediaItems" then
                        local count = reaper.CountMediaItems(args[1] or 0)
                        response.ok = true
                        response.ret = count
                    
                    elseif fname == "AddTakeToMediaItem" then
                        if args[1] then
                            local item = nil
                            -- Handle item index or pointer
                            if type(args[1]) == "number" then
                                -- It's an item index
                                item = reaper.GetMediaItem(0, args[1])
                            elseif type(args[1]) == "userdata" then
                                -- It's already an item object
                                item = args[1]
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                -- It's a pointer reference from a previous call - we can't use it
                                response.error = "Cannot use item pointer from previous call - use item index instead"
                                response.ok = false
                            end
                            
                            if item then
                                local take = reaper.AddTakeToMediaItem(item)
                                response.ok = true
                                response.ret = take
                            else
                                response.error = "Invalid item parameter"
                                response.ok = false
                            end
                        else
                            response.error = "AddTakeToMediaItem requires item index or item object"
                        end
                    
                    elseif fname == "GetMediaItem" then
                        if #args >= 2 then
                            local item = reaper.GetMediaItem(args[1], args[2])
                            response.ok = true
                            response.ret = item
                        else
                            response.error = "GetMediaItem requires 2 arguments"
                        end
                    
                    elseif fname == "GetMediaItemTake" then
                        if #args >= 2 then
                            local item = nil
                            -- Handle item index or pointer
                            if type(args[1]) == "number" then
                                -- It's an item index
                                item = reaper.GetMediaItem(0, args[1])
                            elseif type(args[1]) == "userdata" then
                                -- It's already an item object
                                item = args[1]
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                -- It's a pointer reference
                                response.error = "Cannot use item pointer from previous call"
                                response.ok = false
                            end
                            
                            if item then
                                local take = reaper.GetMediaItemTake(item, args[2])
                                response.ok = true
                                response.ret = take
                            else
                                response.error = "Invalid item parameter"
                                response.ok = false
                            end
                        else
                            response.error = "GetMediaItemTake requires 2 arguments"
                        end
                    
                    elseif fname == "CountTakes" then
                        if #args >= 1 then
                            local item = nil
                            -- Handle item index or pointer
                            if type(args[1]) == "number" then
                                -- It's an item index
                                item = reaper.GetMediaItem(0, args[1])
                            elseif type(args[1]) == "userdata" then
                                -- It's already an item object
                                item = args[1]
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                -- It's a pointer reference
                                response.error = "Cannot use item pointer from previous call"
                                response.ok = false
                            end
                            
                            if item then
                                local count = reaper.CountTakes(item)
                                response.ok = true
                                response.ret = count
                            else
                                response.error = "Invalid item parameter"
                                response.ok = false
                            end
                        else
                            response.error = "CountTakes requires 1 argument"
                        end
                    
                    elseif fname == "CountTrackMediaItems" then
                        -- Count media items on a track. Accept either a
                        -- track index (auto-resolves) or a track pointer.
                        if #args >= 1 then
                            local track = nil
                            if type(args[1]) == "number" then
                                track = reaper.GetTrack(0, args[1])
                            elseif type(args[1]) == "userdata" then
                                track = args[1]
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use track pointer from previous call (pass int index instead)"
                                response.ok = false
                            end
                            if track then
                                response.ok = true
                                response.ret = reaper.CountTrackMediaItems(track)
                            elseif not response.error then
                                response.error = "Invalid track parameter"
                                response.ok = false
                            end
                        else
                            response.error = "CountTrackMediaItems requires 1 argument"
                        end

                    elseif fname == "GetTrackMediaItem" then
                        -- Get the i-th media item on a track. Accept track
                        -- index (auto-resolves) or pointer for arg 1.
                        if #args >= 2 then
                            local track = nil
                            if type(args[1]) == "number" then
                                track = reaper.GetTrack(0, args[1])
                            elseif type(args[1]) == "userdata" then
                                track = args[1]
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use track pointer from previous call (pass int index instead)"
                                response.ok = false
                            end
                            if track then
                                response.ok = true
                                response.ret = reaper.GetTrackMediaItem(track, args[2])
                            elseif not response.error then
                                response.error = "Invalid track parameter"
                                response.ok = false
                            end
                        else
                            response.error = "GetTrackMediaItem requires 2 arguments"
                        end

                    elseif fname == "DeleteTrackMediaItem" then
                        if #args >= 2 then
                            local track_index = args[1]
                            local item_index = args[2]
                            
                            -- Get track by index
                            local track
                            if track_index == -1 then
                                track = reaper.GetMasterTrack(0)
                            else
                                track = reaper.GetTrack(0, track_index)
                            end
                            
                            if not track then
                                response.error = "Track not found at index " .. tostring(track_index)
                                response.ok = false
                            else
                                -- Get item on track
                                local item = reaper.GetTrackMediaItem(track, item_index)
                                if not item then
                                    response.error = "Media item not found at index " .. tostring(item_index) .. " on track"
                                    response.ok = false
                                else
                                    -- Delete the item
                                    local result = reaper.DeleteTrackMediaItem(track, item)
                                    response.ok = result
                                end
                            end
                        else
                            response.error = "DeleteTrackMediaItem requires 2 arguments"
                        end
                    
                    elseif fname == "GetMediaItemInfo_Value" then
                        if #args >= 2 then
                            -- IMPORTANT: start at nil so unknown arg types
                            -- (string, etc.) don't fall through to the
                            -- truthy `if item then` and crash the API.
                            local item = nil
                            if type(args[1]) == "number" then
                                item = reaper.GetMediaItem(0, args[1])
                                if not item then
                                    response.error = "Item not found at index " .. tostring(args[1])
                                    response.ok = false
                                end
                            elseif type(args[1]) == "userdata" then
                                item = args[1]
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use item pointer from previous call - use item index instead"
                                response.ok = false
                            else
                                response.error = "Invalid item parameter type: " .. type(args[1])
                                response.ok = false
                            end

                            if item then
                                local value = reaper.GetMediaItemInfo_Value(item, args[2])
                                response.ok = true
                                response.ret = value
                            end
                        else
                            response.error = "GetMediaItemInfo_Value requires 2 arguments"
                        end
                    
                    elseif fname == "SetMediaItemLength" then
                        if #args >= 3 then
                            -- nil-init guards against unknown-type fallthrough.
                            local item = nil
                            if type(args[1]) == "number" then
                                item = reaper.GetMediaItem(0, args[1])
                            elseif type(args[1]) == "userdata" then
                                item = args[1]
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use item pointer from previous call - use item index instead"
                                response.ok = false
                            else
                                response.error = "Invalid item parameter type: " .. type(args[1])
                                response.ok = false
                            end

                            if item then
                                reaper.SetMediaItemLength(item, args[2], args[3])
                                response.ok = true
                            elseif not response.error then
                                response.error = "Invalid item parameter"
                                response.ok = false
                            end
                        else
                            response.error = "SetMediaItemLength requires 3 arguments"
                        end
                    
                    elseif fname == "SetMediaItemPosition" then
                        if #args >= 3 then
                            -- nil-init guards against unknown-type fallthrough.
                            local item = nil
                            if type(args[1]) == "number" then
                                item = reaper.GetMediaItem(0, args[1])
                            elseif type(args[1]) == "userdata" then
                                item = args[1]
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use item pointer from previous call - use item index instead"
                                response.ok = false
                            else
                                response.error = "Invalid item parameter type: " .. type(args[1])
                                response.ok = false
                            end

                            if item then
                                reaper.SetMediaItemPosition(item, args[2], args[3])
                                response.ok = true
                            elseif not response.error then
                                response.error = "Invalid item parameter"
                                response.ok = false
                            end
                        else
                            response.error = "SetMediaItemPosition requires 3 arguments"
                        end
                    
                    elseif fname == "SetMediaItemSelected" then
                        if #args >= 2 then
                            local item = args[1]
                            -- Handle item index or pointer
                            if type(args[1]) == "number" then
                                -- It's an item index
                                item = reaper.GetMediaItem(0, args[1])
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                -- It's a pointer reference from a previous call - we can't use it
                                response.error = "Cannot use item pointer from previous call - use item index instead"
                                response.ok = false
                                item = nil
                            end
                            
                            if item then
                                reaper.SetMediaItemSelected(item, args[2])
                                response.ok = true
                            else
                                response.error = "Invalid item parameter"
                                response.ok = false
                            end
                        else
                            response.error = "SetMediaItemSelected requires 2 arguments"
                        end
                    
                    elseif fname == "GetProjectName" then
                        local name = reaper.GetProjectName(args[1] or 0, "")
                        response.ok = true
                        response.ret = name or ""
                    
                    elseif fname == "GetProjectPath" then
                        local path = reaper.GetProjectPathEx(args[1] or 0, "")
                        response.ok = true
                        response.ret = path or ""
                        response.path = path or ""
                    
                    elseif fname == "Main_SaveProject" then
                        reaper.Main_SaveProject(args[1] or 0, args[2] or false)
                        response.ok = true
                    
                    elseif fname == "GetCursorPosition" then
                        local pos = reaper.GetCursorPosition()
                        response.ok = true
                        response.ret = pos

                    elseif fname == "GetSetProjectInfo_String" then
                        -- Get/set string project info. Used for RENDER_FILE,
                        -- RENDER_PATTERN, MARKER_GUID, etc.
                        -- args: (project, key, value, is_set)
                        --   project: 0 = current project
                        --   key: e.g. "RENDER_FILE", "RENDER_PATTERN"
                        --   value: the string to set (ignored if is_set=false)
                        --   is_set: true to write, false to read
                        if #args >= 4 then
                            local proj = args[1]
                            -- args[1] for project is typically 0; treat as nil
                            -- (REAPER's API takes a ReaProject* — 0/nil works for current)
                            if proj == 0 then proj = nil end
                            local retval, value = reaper.GetSetProjectInfo_String(
                                proj, args[2], args[3] or "", args[4]
                            )
                            response.ok = retval and true or false
                            response.ret = value
                        else
                            response.error = "GetSetProjectInfo_String requires 4 args (project, key, value, is_set)"
                        end

                    elseif fname == "InsertMedia" then
                        -- Import an audio/MIDI file into the current project.
                        -- args[1] = file path (string)
                        -- args[2] = mode (int): 0=current track, 1=new track,
                        --          3=takes, 4=stretch to selection, 8=match tempo,
                        --          512=ignore extension test, |1024=force new tempo map.
                        --          Combine with bitwise OR.
                        if #args >= 1 then
                            local file = args[1]
                            local mode = args[2] or 1   -- default new track per file
                            local n = reaper.InsertMedia(file, mode)
                            response.ok = true
                            response.ret = n   -- # of items inserted (0 = failure)
                        else
                            response.error = "InsertMedia requires 1 argument (file path)"
                        end
                    
                    elseif fname == "SetEditCurPos" then
                        if args_n >= 1 then
                            local moveview = (args[2] == nil) and true or args[2]
                            local seekplay = (args[3] == nil) and false or args[3]
                            reaper.SetEditCurPos(args[1], moveview, seekplay)
                            response.ok = true
                        else
                            response.error = "SetEditCurPos requires at least 1 argument"
                        end
                    
                    elseif fname == "GetPlayState" then
                        local state = reaper.GetPlayState()
                        response.ok = true
                        response.ret = state
                    
                    elseif fname == "Main_OnCommand" then
                        if #args >= 2 then
                            reaper.Main_OnCommand(args[1], args[2])
                            response.ok = true
                        else
                            response.error = "Main_OnCommand requires 2 arguments"
                        end
                    
                    elseif fname == "SetPlayState" then
                        if #args >= 3 then
                            local play = args[1] and 1 or 0
                            local pause = args[2] and 2 or 0
                            local rec = args[3] and 4 or 0
                            -- Use Main_OnCommand instead of CSurf_SetPlayState
                            -- Play = 1007, Pause = 1008, Stop = 1016, Record = 1013
                            if rec > 0 then
                                reaper.Main_OnCommand(1013, 0)  -- Record
                            elseif play > 0 then
                                reaper.Main_OnCommand(1007, 0)  -- Play
                            elseif pause > 0 then
                                reaper.Main_OnCommand(1008, 0)  -- Pause
                            else
                                reaper.Main_OnCommand(1016, 0)  -- Stop
                            end
                            response.ok = true
                        else
                            response.error = "SetPlayState requires 3 arguments"
                        end
                    
                    elseif fname == "GetSetRepeat" then
                        if #args >= 1 then
                            local prev = reaper.GetSetRepeat(args[1])
                            response.ok = true
                            response.ret = prev
                        else
                            response.error = "GetSetRepeat requires 1 argument"
                        end
                    
                    elseif fname == "Undo_BeginBlock" then
                        reaper.Undo_BeginBlock()
                        response.ok = true
                    
                    elseif fname == "Undo_EndBlock" then
                        if #args >= 1 then
                            reaper.Undo_EndBlock(args[1], args[2] or -1)
                            response.ok = true
                        else
                            response.error = "Undo_EndBlock requires at least 1 argument"
                        end
                    
                    elseif fname == "UpdateArrange" then
                        reaper.UpdateArrange()
                        response.ok = true
                    
                    elseif fname == "UpdateTimeline" then
                        reaper.UpdateTimeline()
                        response.ok = true
                    
                    elseif fname == "AddProjectMarker" then
                        if #args >= 5 then
                            local index = reaper.AddProjectMarker(args[1], args[2], args[3], args[4], args[5], args[6] or -1)
                            response.ok = true
                            response.ret = index
                        else
                            response.error = "AddProjectMarker requires at least 5 arguments"
                        end
                    
                    elseif fname == "DeleteProjectMarker" then
                        if args_n >= 3 then
                            local result = reaper.DeleteProjectMarker(args[1], args[2], args[3])
                            response.ok = result and true or false
                            response.ret = result and true or false
                        else
                            response.error = "DeleteProjectMarker requires 3 arguments"
                        end
                    
                    elseif fname == "CountProjectMarkers" then
                        local ret, num_markers, num_regions = reaper.CountProjectMarkers(args[1] or 0)
                        response.ok = true
                        response.ret = json_array({num_markers, num_regions})
                        response.num_markers = num_markers
                        response.num_regions = num_regions
                    
                    elseif fname == "EnumProjectMarkers" then
                        if args_n >= 1 then
                            local ret, is_region, pos, region_end, name, idx = reaper.EnumProjectMarkers(args[1])
                            if ret and ret > 0 then
                                response.ok = true
                                response.ret = json_array({ret, is_region, pos, region_end, name or "", idx})
                                response.retval = ret
                                response.isrgn = is_region
                                response.pos = pos
                                response.rgnend = region_end
                                response.name = name or ""
                                response.markrgnindexnumber = idx
                            else
                                response.ok = true
                                response.ret = json_array({})
                                response.retval = 0
                            end
                        else
                            response.error = "EnumProjectMarkers requires 1 argument"
                        end
                    
                    elseif fname == "GetSet_LoopTimeRange" then
                        if #args >= 2 then
                            if args[1] then  -- Set mode
                                if #args >= 5 then
                                    reaper.GetSet_LoopTimeRange(true, args[2], args[3], args[4], args[5])
                                    response.ok = true
                                else
                                    response.error = "GetSet_LoopTimeRange set mode requires 5 arguments"
                                end
                            else  -- Get mode
                                local start_time, end_time = reaper.GetSet_LoopTimeRange(false, args[2], 0, 0, false)
                                response.ok = true
                                response.ret = {start_time, end_time}
                            end
                        else
                            response.error = "GetSet_LoopTimeRange requires at least 2 arguments"
                        end
                    
                    elseif fname == "MIDI_CountEvts" then
                        if #args >= 1 then
                            local take = args[1]
                            -- Handle take object or pointer
                            if type(args[1]) == "table" and args[1].__ptr then
                                -- It's a pointer reference - we can't use it
                                response.error = "Cannot use take pointer from previous call"
                                response.ok = false
                            else
                                local retval, notes, cc, text = reaper.MIDI_CountEvts(take)
                                response.ok = true
                                response.retval = retval
                                response.notes = notes
                                response.cc = cc
                                response.text = text
                            end
                        else
                            response.error = "MIDI_CountEvts requires 1 argument (take)"
                        end
                    
                    elseif fname == "GetItemTakeAndCountMIDI" then
                        -- Combined function to get item, take and count MIDI events
                        if #args >= 2 then
                            local item_index = args[1]
                            local take_index = args[2]
                            
                            -- Get item
                            local item = reaper.GetMediaItem(0, item_index)
                            if not item then
                                response.error = "Failed to find media item at index " .. tostring(item_index)
                                response.ok = false
                            else
                                -- Get take
                                local take = reaper.GetMediaItemTake(item, take_index)
                                if not take then
                                    response.error = "Failed to find take at index " .. tostring(take_index)
                                    response.ok = false
                                else
                                    -- Count MIDI events
                                    local retval, notes, cc, text = reaper.MIDI_CountEvts(take)
                                    response.ok = true
                                    response.retval = retval
                                    response.notes = notes
                                    response.cc = cc
                                    response.text = text
                                end
                            end
                        else
                            response.error = "GetItemTakeAndCountMIDI requires 2 arguments (item_index, take_index)"
                        end
                    
                    elseif fname == "InsertMIDINoteToItemTake" then
                        -- Combined function to insert MIDI note
                        if #args >= 11 then
                            local item_index = args[1]
                            local take_index = args[2]
                            local pitch = args[3]
                            local velocity = args[4]
                            local start_time = args[5]
                            local duration = args[6]
                            local channel = args[7]
                            local selected = args[8]
                            local muted = args[9]
                            -- args[10] reserved for future use
                            -- args[11] reserved for future use
                            
                            -- Get item
                            local item = reaper.GetMediaItem(0, item_index)
                            if not item then
                                response.error = "Failed to find media item at index " .. tostring(item_index)
                                response.ok = false
                            else
                                -- Get take
                                local take = reaper.GetMediaItemTake(item, take_index)
                                if not take then
                                    response.error = "Failed to find take at index " .. tostring(take_index)
                                    response.ok = false
                                else
                                    -- Convert time to PPQ
                                    local ppq_start = reaper.MIDI_GetPPQPosFromProjTime(take, start_time)
                                    local ppq_end = reaper.MIDI_GetPPQPosFromProjTime(take, start_time + duration)
                                    
                                    -- Insert note
                                    local result = reaper.MIDI_InsertNote(take, selected, muted, ppq_start, ppq_end, channel, pitch, velocity, true)
                                    response.ok = result
                                    if not result then
                                        response.error = "Failed to insert MIDI note"
                                    end
                                end
                            end
                        else
                            response.error = "InsertMIDINoteToItemTake requires 11 arguments"
                        end
                    
                    elseif fname == "GetMIDIScaleFromItemTake" then
                        -- Combined function to get MIDI scale
                        if #args >= 2 then
                            local item_index = args[1]
                            local take_index = args[2]
                            
                            -- Get item
                            local item = reaper.GetMediaItem(0, item_index)
                            if not item then
                                response.error = "Failed to find media item at index " .. tostring(item_index)
                                response.ok = false
                            else
                                -- Get take
                                local take = reaper.GetMediaItemTake(item, take_index)
                                if not take then
                                    response.error = "Failed to find take at index " .. tostring(take_index)
                                    response.ok = false
                                else
                                    -- Get scale
                                    local root, scale, name = reaper.MIDI_GetScale(take)
                                    response.ok = true
                                    response.root = root
                                    response.scale = scale
                                    response.name = name or ""
                                end
                            end
                        else
                            response.error = "GetMIDIScaleFromItemTake requires 2 arguments (item_index, take_index)"
                        end
                    
                    elseif fname == "SortMIDIInItemTake" then
                        -- Combined function to sort MIDI
                        if #args >= 2 then
                            local item_index = args[1]
                            local take_index = args[2]
                            
                            -- Get item
                            local item = reaper.GetMediaItem(0, item_index)
                            if not item then
                                response.error = "Failed to find media item at index " .. tostring(item_index)
                                response.ok = false
                            else
                                -- Get take
                                local take = reaper.GetMediaItemTake(item, take_index)
                                if not take then
                                    response.error = "Failed to find take at index " .. tostring(take_index)
                                    response.ok = false
                                else
                                    -- Sort MIDI
                                    reaper.MIDI_Sort(take)
                                    response.ok = true
                                end
                            end
                        else
                            response.error = "SortMIDIInItemTake requires 2 arguments (item_index, take_index)"
                        end
                    
                    elseif fname == "InsertMIDICCToItemTake" then
                        -- Combined function to insert MIDI CC
                        if #args >= 7 then
                            local item_index = args[1]
                            local take_index = args[2]
                            local time = args[3]
                            local channel = args[4]
                            local cc_number = args[5]
                            local value = args[6]
                            local selected = args[7]
                            
                            -- Get item
                            local item = reaper.GetMediaItem(0, item_index)
                            if not item then
                                response.error = "Failed to find media item at index " .. tostring(item_index)
                                response.ok = false
                            else
                                -- Get take
                                local take = reaper.GetMediaItemTake(item, take_index)
                                if not take then
                                    response.error = "Failed to find take at index " .. tostring(take_index)
                                    response.ok = false
                                else
                                    -- Convert time to PPQ
                                    local ppq_pos = reaper.MIDI_GetPPQPosFromProjTime(take, time)
                                    
                                    -- Insert CC event
                                    local inserted = reaper.MIDI_InsertCC(take, selected, false, ppq_pos, 0xB0, channel, cc_number, value)
                                    if inserted then
                                        response.ok = true
                                    else
                                        response.ok = false
                                        response.error = "Failed to insert MIDI CC"
                                    end
                                end
                            end
                        else
                            response.error = "InsertMIDICCToItemTake requires 7 arguments"
                        end
                    
                    elseif fname == "SetMIDIScaleToItemTake" then
                        -- Combined function to set MIDI scale
                        if #args >= 5 then
                            local item_index = args[1]
                            local take_index = args[2]
                            local root = args[3]
                            local scale = args[4]
                            local name = args[5] or ""
                            
                            -- Get item
                            local item = reaper.GetMediaItem(0, item_index)
                            if not item then
                                response.error = "Failed to find media item at index " .. tostring(item_index)
                                response.ok = false
                            else
                                -- Get take
                                local take = reaper.GetMediaItemTake(item, take_index)
                                if not take then
                                    response.error = "Failed to find take at index " .. tostring(take_index)
                                    response.ok = false
                                else
                                    -- Set scale
                                    local result = reaper.MIDI_SetScale(take, root, scale, name)
                                    response.ok = result
                                    if not result then
                                        response.error = "Failed to set MIDI scale"
                                    end
                                end
                            end
                        else
                            response.error = "SetMIDIScaleToItemTake requires 5 arguments"
                        end
                    
                    elseif fname == "SelectAllMIDIInItemTake" then
                        -- Combined function to select all MIDI events
                        if #args >= 2 then
                            local item_index = args[1]
                            local take_index = args[2]
                            
                            -- Get item
                            local item = reaper.GetMediaItem(0, item_index)
                            if not item then
                                response.error = "Failed to find media item at index " .. tostring(item_index)
                                response.ok = false
                            else
                                -- Get take
                                local take = reaper.GetMediaItemTake(item, take_index)
                                if not take then
                                    response.error = "Failed to find take at index " .. tostring(take_index)
                                    response.ok = false
                                else
                                    -- Select all MIDI events
                                    reaper.MIDI_SelectAll(take, true)
                                    response.ok = true
                                end
                            end
                        else
                            response.error = "SelectAllMIDIInItemTake requires 2 arguments"
                        end
                    
                    elseif fname == "GetAllMIDIEventsFromItemTake" then
                        -- Combined function to get all MIDI events
                        if #args >= 2 then
                            local item_index = args[1]
                            local take_index = args[2]
                            
                            -- Get item
                            local item = reaper.GetMediaItem(0, item_index)
                            if not item then
                                response.error = "Failed to find media item at index " .. tostring(item_index)
                                response.ok = false
                            else
                                -- Get take
                                local take = reaper.GetMediaItemTake(item, take_index)
                                if not take then
                                    response.error = "Failed to find take at index " .. tostring(take_index)
                                    response.ok = false
                                else
                                    -- Get all events
                                    local retval, events = reaper.MIDI_GetAllEvts(take, "")
                                    response.ok = retval
                                    response.ret = events
                                    if not retval then
                                        response.error = "Failed to get MIDI events"
                                    end
                                end
                            end
                        else
                            response.error = "GetAllMIDIEventsFromItemTake requires 2 arguments"
                        end
                    
                    elseif fname == "TrackFX_AddByName" then
                        -- Add FX to track by name
                        if #args >= 3 then
                            local track = nil
                            if type(args[1]) == "number" then
                                track = reaper.GetTrack(0, args[1])
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use track pointer from previous call"
                                response.ok = false
                            else
                                track = args[1]
                            end
                            
                            if track then
                                local fx_index = reaper.TrackFX_AddByName(track, args[2], args[3] or false, args[4] or -1)
                                response.ok = true
                                response.ret = fx_index
                            else
                                response.error = "Track not found"
                                response.ok = false
                            end
                        else
                            response.error = "TrackFX_AddByName requires at least 3 arguments"
                        end
                    
                    elseif fname == "TrackFX_GetCount" then
                        -- Get FX count for track
                        if #args >= 1 then
                            local track = nil
                            if type(args[1]) == "number" then
                                track = reaper.GetTrack(0, args[1])
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use track pointer from previous call"
                                response.ok = false
                            else
                                track = args[1]
                            end
                            
                            if track then
                                local count = reaper.TrackFX_GetCount(track)
                                response.ok = true
                                response.ret = count
                            else
                                response.error = "Track not found"
                                response.ok = false
                            end
                        else
                            response.error = "TrackFX_GetCount requires 1 argument"
                        end
                    
                    elseif fname == "GetTrackEnvelopeByName" then
                        -- Get envelope by name
                        if #args >= 2 then
                            local track = nil
                            local track_index = args[1]
                            
                            -- Handle case where args[1] might be a table with a numeric value
                            if type(track_index) == "table" then
                                -- Try multiple ways to extract numeric value from table
                                -- Check for direct numeric index
                                if track_index[1] and type(track_index[1]) == "number" then
                                    track_index = track_index[1]
                                -- Check for 'value' key
                                elseif track_index.value and type(track_index.value) == "number" then
                                    track_index = track_index.value
                                -- Check for 'track_index' key
                                elseif track_index.track_index and type(track_index.track_index) == "number" then
                                    track_index = track_index.track_index
                                else
                                    -- Try to find any numeric value in table
                                    for k, v in pairs(track_index) do
                                        if type(v) == "number" then
                                            track_index = v
                                            break
                                        end
                                    end
                                end
                            end
                            
                            if type(track_index) == "number" then
                                if track_index == -1 then
                                    -- Master track
                                    track = reaper.GetMasterTrack(0)
                                else
                                    track = reaper.GetTrack(0, track_index)
                                end
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use track pointer from previous call"
                                response.ok = false
                            else
                                response.error = "Invalid track index type: " .. type(args[1]) .. " (could not extract number from table)"
                                response.ok = false
                            end
                            
                            if track then
                                local envelope = reaper.GetTrackEnvelopeByName(track, args[2])
                                response.ok = true
                                response.ret = envelope
                            elseif response.ok ~= false then
                                -- Only set error if not already set
                                local track_count = reaper.CountTracks(0)
                                response.error = "Track not found at index " .. tostring(track_index) .. " (project has " .. track_count .. " tracks)"
                                response.ok = false
                            end
                        else
                            response.error = "GetTrackEnvelopeByName requires 2 arguments"
                        end
                    
                    elseif fname == "GetTrackAutomationMode" then
                        -- Get track automation mode
                        if #args >= 1 then
                            local track = nil
                            local track_index = args[1]
                            
                            -- Handle case where args[1] might be a table with a numeric value
                            if type(track_index) == "table" then
                                -- Try multiple ways to extract numeric value from table
                                if track_index[1] and type(track_index[1]) == "number" then
                                    track_index = track_index[1]
                                elseif track_index.value and type(track_index.value) == "number" then
                                    track_index = track_index.value
                                elseif track_index.track_index and type(track_index.track_index) == "number" then
                                    track_index = track_index.track_index
                                else
                                    -- Try to find any numeric value in table
                                    for k, v in pairs(track_index) do
                                        if type(v) == "number" then
                                            track_index = v
                                            break
                                        end
                                    end
                                end
                            end
                            
                            if type(track_index) == "number" then
                                track = reaper.GetTrack(0, track_index)
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use track pointer from previous call"
                                response.ok = false
                            else
                                track = args[1]
                            end
                            
                            if track then
                                local mode = reaper.GetTrackAutomationMode(track)
                                response.ok = true
                                response.ret = mode
                            else
                                response.error = "Track not found"
                                response.ok = false
                            end
                        else
                            response.error = "GetTrackAutomationMode requires 1 argument"
                        end
                    
                    elseif fname == "SetTrackAutomationMode" then
                        -- Set track automation mode
                        if #args >= 2 then
                            local track = nil
                            local track_index = args[1]
                            
                            -- Handle case where args[1] might be a table with a numeric value
                            if type(track_index) == "table" then
                                -- Try multiple ways to extract numeric value from table
                                if track_index[1] and type(track_index[1]) == "number" then
                                    track_index = track_index[1]
                                elseif track_index.value and type(track_index.value) == "number" then
                                    track_index = track_index.value
                                elseif track_index.track_index and type(track_index.track_index) == "number" then
                                    track_index = track_index.track_index
                                else
                                    -- Try to find any numeric value in table
                                    for k, v in pairs(track_index) do
                                        if type(v) == "number" then
                                            track_index = v
                                            break
                                        end
                                    end
                                end
                            end
                            
                            if type(track_index) == "number" then
                                track = reaper.GetTrack(0, track_index)
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use track pointer from previous call"
                                response.ok = false
                            else
                                track = args[1]
                            end
                            
                            if track then
                                reaper.SetTrackAutomationMode(track, args[2])
                                response.ok = true
                            else
                                response.error = "Track not found"
                                response.ok = false
                            end
                        else
                            response.error = "SetTrackAutomationMode requires 2 arguments"
                        end
                    
                    elseif fname == "TrackFX_Delete" then
                        -- Delete FX from track
                        if #args >= 2 then
                            local track = nil
                            if type(args[1]) == "number" then
                                track = reaper.GetTrack(0, args[1])
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use track pointer from previous call"
                                response.ok = false
                            else
                                track = args[1]
                            end
                            
                            if track then
                                reaper.TrackFX_Delete(track, args[2])
                                response.ok = true
                            else
                                response.error = "Track not found"
                                response.ok = false
                            end
                        else
                            response.error = "TrackFX_Delete requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "TrackFX_GetEnabled" then
                        -- Get FX enabled state
                        if #args >= 2 then
                            local track = nil
                            if type(args[1]) == "number" then
                                track = reaper.GetTrack(0, args[1])
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use track pointer from previous call"
                                response.ok = false
                            else
                                track = args[1]
                            end
                            
                            if track then
                                response.ret = reaper.TrackFX_GetEnabled(track, args[2])
                                response.ok = true
                            else
                                response.error = "Track not found"
                                response.ok = false
                            end
                        else
                            response.error = "TrackFX_GetEnabled requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "TrackFX_SetEnabled" then
                        -- Set FX enabled state
                        if #args >= 3 then
                            local track = nil
                            if type(args[1]) == "number" then
                                track = reaper.GetTrack(0, args[1])
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use track pointer from previous call"
                                response.ok = false
                            else
                                track = args[1]
                            end
                            
                            if track then
                                reaper.TrackFX_SetEnabled(track, args[2], args[3])
                                response.ok = true
                            else
                                response.error = "Track not found"
                                response.ok = false
                            end
                        else
                            response.error = "TrackFX_SetEnabled requires 3 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "TrackFX_GetFXName" then
                        -- Get FX name
                        if args_n >= 2 then
                            local track = nil
                            if type(args[1]) == "number" then
                                track = reaper.GetTrack(0, args[1])
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use track pointer from previous call"
                                response.ok = false
                            else
                                track = args[1]
                            end
                            
                            if track then
                                local retval, name = reaper.TrackFX_GetFXName(track, args[2], "")
                                if retval then
                                    response.ret = name
                                    response.ok = true
                                else
                                    response.error = "Failed to get FX name"
                                    response.ok = false
                                end
                            else
                                response.error = "Track not found"
                                response.ok = false
                            end
                        else
                            response.error = "TrackFX_GetFXName requires at least 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "TrackFX_GetNumParams" then
                        -- Get FX parameter count
                        if #args >= 2 then
                            local track = nil
                            if type(args[1]) == "number" then
                                track = reaper.GetTrack(0, args[1])
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use track pointer from previous call"
                                response.ok = false
                            else
                                track = args[1]
                            end
                            
                            if track then
                                response.ret = reaper.TrackFX_GetNumParams(track, args[2])
                                response.ok = true
                            else
                                response.error = "Track not found"
                                response.ok = false
                            end
                        else
                            response.error = "TrackFX_GetNumParams requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "TrackFX_GetParam" then
                        -- Get FX parameter value
                        if #args >= 3 then
                            local track = nil
                            if type(args[1]) == "number" then
                                track = reaper.GetTrack(0, args[1])
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use track pointer from previous call"
                                response.ok = false
                            else
                                track = args[1]
                            end
                            
                            if track then
                                local retval, minval, maxval = reaper.TrackFX_GetParam(track, args[2], args[3])
                                response.value = retval
                                response.min = minval
                                response.max = maxval
                                response.ok = true
                            else
                                response.error = "Track not found"
                                response.ok = false
                            end
                        else
                            response.error = "TrackFX_GetParam requires 3 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "TrackFX_SetParam" then
                        -- Set FX parameter value
                        if #args >= 4 then
                            local track = nil
                            if type(args[1]) == "number" then
                                track = reaper.GetTrack(0, args[1])
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use track pointer from previous call"
                                response.ok = false
                            else
                                track = args[1]
                            end
                            
                            if track then
                                response.ret = reaper.TrackFX_SetParam(track, args[2], args[3], args[4])
                                response.ok = true
                            else
                                response.error = "Track not found"
                                response.ok = false
                            end
                        else
                            response.error = "TrackFX_SetParam requires 4 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "TrackFX_GetParamName" then
                        -- Get FX parameter name
                        if args_n >= 3 then
                            local track = nil
                            if type(args[1]) == "number" then
                                track = reaper.GetTrack(0, args[1])
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use track pointer from previous call"
                                response.ok = false
                            else
                                track = args[1]
                            end
                            
                            if track then
                                local retval, name = reaper.TrackFX_GetParamName(track, args[2], args[3], "")
                                if retval then
                                    response.ret = name
                                    response.ok = true
                                else
                                    response.error = "Failed to get parameter name"
                                    response.ok = false
                                end
                            else
                                response.error = "Track not found"
                                response.ok = false
                            end
                        else
                            response.error = "TrackFX_GetParamName requires at least 3 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "TrackFX_GetPreset" then
                        -- Get FX preset name
                        if args_n >= 2 then
                            local track = nil
                            if type(args[1]) == "number" then
                                track = reaper.GetTrack(0, args[1])
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use track pointer from previous call"
                                response.ok = false
                            else
                                track = args[1]
                            end
                            
                            if track then
                                local retval, name = reaper.TrackFX_GetPreset(track, args[2], "")
                                if retval then
                                    response.ret = name
                                    response.ok = true
                                else
                                    response.error = "Failed to get preset name"
                                    response.ok = false
                                end
                            else
                                response.error = "Track not found"
                                response.ok = false
                            end
                        else
                            response.error = "TrackFX_GetPreset requires at least 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "TrackFX_SetPreset" then
                        -- Set FX preset
                        if #args >= 3 then
                            local track = nil
                            if type(args[1]) == "number" then
                                track = reaper.GetTrack(0, args[1])
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use track pointer from previous call"
                                response.ok = false
                            else
                                track = args[1]
                            end
                            
                            if track then
                                response.ret = reaper.TrackFX_SetPreset(track, args[2], args[3])
                                response.ok = true
                            else
                                response.error = "Track not found"
                                response.ok = false
                            end
                        else
                            response.error = "TrackFX_SetPreset requires 3 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "TrackFX_Show" then
                        -- Show/hide FX window
                        if #args >= 3 then
                            local track = nil
                            if type(args[1]) == "number" then
                                track = reaper.GetTrack(0, args[1])
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use track pointer from previous call"
                                response.ok = false
                            else
                                track = args[1]
                            end
                            
                            if track then
                                reaper.TrackFX_Show(track, args[2], args[3])
                                response.ok = true
                            else
                                response.error = "Track not found"
                                response.ok = false
                            end
                        else
                            response.error = "TrackFX_Show requires 3 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "TrackFX_GetOpen" then
                        -- Get FX window open state
                        if #args >= 2 then
                            local track = nil
                            if type(args[1]) == "number" then
                                track = reaper.GetTrack(0, args[1])
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use track pointer from previous call"
                                response.ok = false
                            else
                                track = args[1]
                            end
                            
                            if track then
                                response.ret = reaper.TrackFX_GetOpen(track, args[2])
                                response.ok = true
                            else
                                response.error = "Track not found"
                                response.ok = false
                            end
                        else
                            response.error = "TrackFX_GetOpen requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "TrackFX_SetOpen" then
                        -- Set FX window open state
                        if #args >= 3 then
                            local track = nil
                            if type(args[1]) == "number" then
                                track = reaper.GetTrack(0, args[1])
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use track pointer from previous call"
                                response.ok = false
                            else
                                track = args[1]
                            end
                            
                            if track then
                                reaper.TrackFX_SetOpen(track, args[2], args[3])
                                response.ok = true
                            else
                                response.error = "Track not found"
                                response.ok = false
                            end
                        else
                            response.error = "TrackFX_SetOpen requires 3 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "TrackFX_GetChainVisible" then
                        -- Get FX chain visibility
                        if #args >= 1 then
                            local track = nil
                            if type(args[1]) == "number" then
                                track = reaper.GetTrack(0, args[1])
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use track pointer from previous call"
                                response.ok = false
                            else
                                track = args[1]
                            end
                            
                            if track then
                                response.ret = reaper.TrackFX_GetChainVisible(track)
                                response.ok = true
                            else
                                response.error = "Track not found"
                                response.ok = false
                            end
                        else
                            response.error = "TrackFX_GetChainVisible requires 1 argument"
                            response.ok = false
                        end
                    
                    elseif fname == "TrackFX_CopyToTrack" then
                        -- Copy/move FX between tracks
                        if #args >= 5 then
                            local src_track = nil
                            local dest_track = nil
                            
                            if type(args[1]) == "number" then
                                src_track = reaper.GetTrack(0, args[1])
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use source track pointer from previous call"
                                response.ok = false
                            else
                                src_track = args[1]
                            end
                            
                            if type(args[3]) == "number" then
                                dest_track = reaper.GetTrack(0, args[3])
                            elseif type(args[3]) == "table" and args[3].__ptr then
                                response.error = "Cannot use destination track pointer from previous call"
                                response.ok = false
                            else
                                dest_track = args[3]
                            end
                            
                            if src_track and dest_track then
                                reaper.TrackFX_CopyToTrack(src_track, args[2], dest_track, args[4], args[5])
                                response.ok = true
                            else
                                if not src_track then
                                    response.error = "Source track not found"
                                else
                                    response.error = "Destination track not found"
                                end
                                response.ok = false
                            end
                        else
                            response.error = "TrackFX_CopyToTrack requires 5 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "TrackFX_GetOffline" then
                        -- Get FX offline state
                        if #args >= 2 then
                            local track = nil
                            if type(args[1]) == "number" then
                                track = reaper.GetTrack(0, args[1])
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use track pointer from previous call"
                                response.ok = false
                            else
                                track = args[1]
                            end
                            
                            if track then
                                response.ret = reaper.TrackFX_GetOffline(track, args[2])
                                response.ok = true
                            else
                                response.error = "Track not found"
                                response.ok = false
                            end
                        else
                            response.error = "TrackFX_GetOffline requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "TrackFX_SetOffline" then
                        -- Set FX offline state
                        if #args >= 3 then
                            local track = nil
                            if type(args[1]) == "number" then
                                track = reaper.GetTrack(0, args[1])
                            elseif type(args[1]) == "table" and args[1].__ptr then
                                response.error = "Cannot use track pointer from previous call"
                                response.ok = false
                            else
                                track = args[1]
                            end
                            
                            if track then
                                reaper.TrackFX_SetOffline(track, args[2], args[3])
                                response.ok = true
                            else
                                response.error = "Track not found"
                                response.ok = false
                            end
                        else
                            response.error = "TrackFX_SetOffline requires 3 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "GetGlobalAutomationOverride" then
                        -- Get global automation override
                        local mode = reaper.GetGlobalAutomationOverride()
                        response.ok = true
                        response.ret = mode
                    
                    elseif fname == "SetGlobalAutomationOverride" then
                        -- Set global automation override
                        if #args >= 1 then
                            reaper.SetGlobalAutomationOverride(args[1])
                            response.ok = true
                        else
                            response.error = "SetGlobalAutomationOverride requires 1 argument"
                            response.ok = false
                        end
                    
                    elseif fname == "GetMainHwnd" then
                        -- Get main window handle
                        local hwnd = reaper.GetMainHwnd()
                        response.ok = true
                        response.ret = hwnd
                    
                    elseif fname == "GetMousePosition" then
                        -- Get current mouse position
                        local x, y = reaper.GetMousePosition()
                        response.ok = true
                        response.ret = {x, y}
                    
                    elseif fname == "GetCursorContext" then
                        -- Get cursor context
                        local context = reaper.GetCursorContext()
                        response.ok = true
                        response.ret = context
                    
                    elseif fname == "ShowMessageBox" then
                        -- Show message box
                        if #args >= 3 then
                            local result = reaper.ShowMessageBox(args[1], args[2], args[3])
                            response.ok = true
                            response.ret = result
                        else
                            response.error = "ShowMessageBox requires 3 arguments (message, title, type)"
                            response.ok = false
                        end
                    
                    elseif fname == "ShowConsoleMsg" then
                        -- Show console message
                        if #args >= 1 then
                            reaper.ShowConsoleMsg(args[1])
                            response.ok = true
                        else
                            response.error = "ShowConsoleMsg requires 1 argument (message)"
                            response.ok = false
                        end
                    
                    elseif fname == "ClearConsole" then
                        -- Clear console
                        reaper.ClearConsole()
                        response.ok = true
                    
                    elseif fname == "PCM_Source_CreateFromFile" then
                        -- Create PCM source from file
                        if #args >= 1 then
                            local source = reaper.PCM_Source_CreateFromFile(args[1])
                            response.ok = true
                            response.ret = source
                        else
                            response.error = "PCM_Source_CreateFromFile requires 1 argument (filename)"
                            response.ok = false
                        end
                    
                    elseif fname == "SetMediaItemTake_Source" then
                        -- Set media source on take
                        if #args >= 2 then
                            local retval = reaper.SetMediaItemTake_Source(args[1], args[2])
                            response.ok = true
                            response.ret = retval
                        else
                            response.error = "SetMediaItemTake_Source requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "GetMediaItemTake_Source" then
                        -- Get media source from take
                        if #args >= 1 then
                            local source = reaper.GetMediaItemTake_Source(args[1])
                            response.ok = true
                            response.ret = source
                        else
                            response.error = "GetMediaItemTake_Source requires 1 argument"
                            response.ok = false
                        end
                    
                    elseif fname == "GetMediaSourceSampleRate" then
                        -- Get sample rate from media source
                        if #args >= 1 then
                            local samplerate = reaper.GetMediaSourceSampleRate(args[1])
                            response.ok = true
                            response.ret = samplerate
                        else
                            response.error = "GetMediaSourceSampleRate requires 1 argument"
                            response.ok = false
                        end
                    
                    elseif fname == "GetMediaSourceNumChannels" then
                        -- Get channel count from media source
                        if #args >= 1 then
                            local channels = reaper.GetMediaSourceNumChannels(args[1])
                            response.ok = true
                            response.ret = channels
                        else
                            response.error = "GetMediaSourceNumChannels requires 1 argument"
                            response.ok = false
                        end
                    
                    elseif fname == "DB2SLIDER" then
                        -- Convert dB to slider value
                        if #args >= 1 then
                            local slider = reaper.DB2SLIDER(args[1])
                            response.ok = true
                            response.ret = slider
                        else
                            response.error = "DB2SLIDER requires 1 argument"
                            response.ok = false
                        end
                    
                    elseif fname == "SLIDER2DB" then
                        -- Convert slider value to dB
                        if #args >= 1 then
                            local db = reaper.SLIDER2DB(args[1])
                            response.ok = true
                            response.ret = db
                        else
                            response.error = "SLIDER2DB requires 1 argument"
                            response.ok = false
                        end
                    
                    elseif fname == "GetTake" then
                        -- Get take from item by indices
                        if #args >= 2 then
                            local item = reaper.GetMediaItem(0, args[1])
                            if item then
                                local take = reaper.GetMediaItemTake(item, args[2])
                                response.ok = true
                                response.ret = take
                            else
                                response.error = "Item not found"
                                response.ok = false
                            end
                        else
                            response.error = "GetTake requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "IsTrackVisible" then
                        -- Check if track is visible in TCP/MCP
                        if #args >= 2 then
                            local visible = reaper.IsTrackVisible(args[1], args[2])
                            response.ok = true
                            response.ret = visible
                        else
                            response.error = "IsTrackVisible requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "SetOnlyTrackSelected" then
                        -- Set only one track selected
                        if #args >= 1 then
                            local track = args[1]
                            -- Handle track index
                            if type(track) == "number" then
                                track = reaper.GetTrack(0, track)
                            end
                            if track then
                                reaper.SetOnlyTrackSelected(track)
                                response.ok = true
                            else
                                response.error = "Track not found"
                                response.ok = false
                            end
                        else
                            response.error = "SetOnlyTrackSelected requires 1 argument"
                            response.ok = false
                        end
                    
                    elseif fname == "NamedCommandLookup" then
                        -- Look up named command
                        if #args >= 1 then
                            local cmd_id = reaper.NamedCommandLookup(args[1])
                            response.ok = true
                            response.ret = cmd_id
                        else
                            response.error = "NamedCommandLookup requires 1 argument"
                            response.ok = false
                        end
                    
                    elseif fname == "ReverseNamedCommandLookup" then
                        -- Reverse command lookup
                        if #args >= 2 then
                            local name = reaper.ReverseNamedCommandLookup(args[1], args[2])
                            response.ok = true
                            response.ret = name or ""
                        else
                            response.error = "ReverseNamedCommandLookup requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "GetToggleCommandStateEx" then
                        -- Get toggle command state for section
                        if #args >= 2 then
                            local state = reaper.GetToggleCommandStateEx(args[1], args[2])
                            response.ok = true
                            response.ret = state
                        else
                            response.error = "GetToggleCommandStateEx requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "RefreshToolbar" then
                        -- Refresh toolbar
                        if #args >= 1 then
                            reaper.RefreshToolbar(args[1])
                            response.ok = true
                        else
                            response.error = "RefreshToolbar requires 1 argument"
                            response.ok = false
                        end
                    
                    elseif fname == "EnumerateFiles" then
                        -- Enumerate files
                        if #args >= 2 then
                            local file = reaper.EnumerateFiles(args[1], args[2])
                            response.ok = true
                            response.ret = file or ""
                        else
                            response.error = "EnumerateFiles requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "EnumerateSubdirectories" then
                        -- Enumerate subdirectories
                        if #args >= 2 then
                            local dir = reaper.EnumerateSubdirectories(args[1], args[2])
                            response.ok = true
                            response.ret = dir or ""
                        else
                            response.error = "EnumerateSubdirectories requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "IsProjectDirty" then
                        -- Check if project is dirty
                        if #args >= 1 then
                            local dirty = reaper.IsProjectDirty(args[1])
                            response.ok = true
                            response.ret = dirty
                        else
                            response.error = "IsProjectDirty requires 1 argument"
                            response.ok = false
                        end
                    
                    elseif fname == "GetResourcePath" then
                        -- Get resource path
                        local path = reaper.GetResourcePath()
                        response.ok = true
                        response.ret = path
                    
                    elseif fname == "GetExePath" then
                        -- Get exe path
                        local path = reaper.GetExePath()
                        response.ok = true
                        response.ret = path
                    
                    elseif fname == "GetExtState" then
                        -- Get extended state
                        if #args >= 2 then
                            local value = reaper.GetExtState(args[1], args[2])
                            response.ok = true
                            response.ret = value or ""
                        else
                            response.error = "GetExtState requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "SetExtState" then
                        -- Set extended state
                        if #args >= 4 then
                            reaper.SetExtState(args[1], args[2], args[3], args[4])
                            response.ok = true
                        else
                            response.error = "SetExtState requires 4 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "HasExtState" then
                        -- Check if extended state exists
                        if #args >= 2 then
                            local exists = reaper.HasExtState(args[1], args[2])
                            response.ok = true
                            response.ret = exists
                        else
                            response.error = "HasExtState requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "DeleteExtState" then
                        -- Delete extended state
                        if #args >= 3 then
                            reaper.DeleteExtState(args[1], args[2], args[3])
                            response.ok = true
                        else
                            response.error = "DeleteExtState requires 3 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "DockWindowActivate" then
                        -- Activate docker window
                        if #args >= 1 then
                            reaper.DockWindowActivate(args[1])
                            response.ok = true
                        else
                            response.error = "DockWindowActivate requires 1 argument"
                            response.ok = false
                        end
                    
                    elseif fname == "DockWindowAddEx" then
                        -- Add window to docker
                        if #args >= 4 then
                            reaper.DockWindowAddEx(args[1], args[2], args[3], args[4])
                            response.ok = true
                        else
                            response.error = "DockWindowAddEx requires 4 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "DockWindowRefresh" then
                        -- Refresh docker windows
                        reaper.DockWindowRefresh()
                        response.ok = true
                    
                    elseif fname == "DockWindowRefreshByName" then
                        -- Refresh docker window by name
                        if #args >= 1 then
                            reaper.DockWindowRefreshByName(args[1])
                            response.ok = true
                        else
                            response.error = "DockWindowRefreshByName requires 1 argument"
                            response.ok = false
                        end
                    
                    elseif fname == "DockGetPosition" then
                        -- Get docker position
                        if #args >= 1 then
                            local pos = reaper.DockGetPosition(args[1])
                            response.ok = true
                            response.ret = pos
                        else
                            response.error = "DockGetPosition requires 1 argument"
                            response.ok = false
                        end
                    
                    elseif fname == "DeleteTakeFromMediaItem" then
                        -- Delete take from item
                        if #args >= 1 then
                            local result = reaper.DeleteTakeFromMediaItem(args[1])
                            response.ok = result
                        else
                            response.error = "DeleteTakeFromMediaItem requires 1 argument"
                            response.ok = false
                        end
                    
                    elseif fname == "GetNumTakeMarkers" then
                        -- Get number of take markers
                        if #args >= 1 then
                            local count = reaper.GetNumTakeMarkers(args[1])
                            response.ok = true
                            response.ret = count
                        else
                            response.error = "GetNumTakeMarkers requires 1 argument"
                            response.ok = false
                        end
                    
                    elseif fname == "GetTakeMarker" then
                        -- Get take marker info
                        if #args >= 2 then
                            local position, name, color = reaper.GetTakeMarker(args[1], args[2])
                            response.ok = true
                            response.position = position
                            response.name = name or ""
                            response.color = color or 0
                        else
                            response.error = "GetTakeMarker requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "SetTakeMarker" then
                        -- Set/add take marker
                        if #args >= 5 then
                            local idx = reaper.SetTakeMarker(args[1], args[2], args[3], args[4], args[5])
                            response.ok = true
                            response.ret = idx
                        else
                            response.error = "SetTakeMarker requires 5 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "DeleteTakeMarker" then
                        -- Delete take marker
                        if #args >= 2 then
                            local result = reaper.DeleteTakeMarker(args[1], args[2])
                            response.ok = result
                        else
                            response.error = "DeleteTakeMarker requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "CountTakeEnvelopes" then
                        -- Count take envelopes
                        if #args >= 1 then
                            local count = reaper.CountTakeEnvelopes(args[1])
                            response.ok = true
                            response.ret = count
                        else
                            response.error = "CountTakeEnvelopes requires 1 argument"
                            response.ok = false
                        end
                    
                    elseif fname == "GetTakeEnvelopeByName" then
                        -- Get take envelope by name
                        if #args >= 2 then
                            local env = reaper.GetTakeEnvelopeByName(args[1], args[2])
                            response.ok = true
                            response.ret = env
                        else
                            response.error = "GetTakeEnvelopeByName requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "EnumProjectMarkers3" then
                        -- Enumerate project markers with color
                        if #args >= 2 then
                            local retval, isrgn, pos, rgnend, name, markrgnindexnumber, color = reaper.EnumProjectMarkers3(args[1], args[2])
                            response.ok = retval > 0
                            response.isrgn = isrgn
                            response.pos = pos
                            response.rgnend = rgnend
                            response.name = name or ""
                            response.markrgnindexnumber = markrgnindexnumber
                            response.color = color
                        else
                            response.error = "EnumProjectMarkers3 requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "SetProjectMarker" then
                        -- Set project marker
                        if #args >= 5 then
                            local result = reaper.SetProjectMarker(args[1], args[2], args[3], args[4], args[5])
                            response.ok = result
                        else
                            response.error = "SetProjectMarker requires 5 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "SetProjectMarker3" then
                        -- Set project marker with color
                        if #args >= 7 then
                            local result = reaper.SetProjectMarker3(args[1], args[2], args[3], args[4], args[5], args[6], args[7])
                            response.ok = result
                        else
                            response.error = "SetProjectMarker3 requires 7 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "GoToMarker" then
                        -- Go to marker
                        if #args >= 3 then
                            reaper.GoToMarker(args[1], args[2], args[3])
                            response.ok = true
                        else
                            response.error = "GoToMarker requires 3 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "CountTrackEnvelopes" then
                        -- Count track envelopes
                        if #args >= 1 then
                            local count = reaper.CountTrackEnvelopes(args[1])
                            response.ok = true
                            response.ret = count
                        else
                            response.error = "CountTrackEnvelopes requires 1 argument"
                            response.ok = false
                        end
                    
                    elseif fname == "GetMediaItem_Track" then
                        -- Get item's track
                        if #args >= 1 then
                            local track = reaper.GetMediaItem_Track(args[1])
                            response.ok = true
                            response.ret = track
                        else
                            response.error = "GetMediaItem_Track requires 1 argument"
                            response.ok = false
                        end
                    
                    elseif fname == "TakeIsMIDI" then
                        -- Check if take is MIDI
                        if #args >= 1 then
                            local ismidi = reaper.TakeIsMIDI(args[1])
                            response.ok = true
                            response.ret = ismidi
                        else
                            response.error = "TakeIsMIDI requires 1 argument"
                            response.ok = false
                        end
                    
                    elseif fname == "MIDI_GetNote" then
                        -- Get MIDI note
                        if #args >= 2 then
                            local retval, selected, muted, startppqpos, endppqpos, chan, pitch, vel = reaper.MIDI_GetNote(args[1], args[2])
                            response.ok = retval
                            response.selected = selected
                            response.muted = muted
                            response.startppqpos = startppqpos
                            response.endppqpos = endppqpos
                            response.chan = chan
                            response.pitch = pitch
                            response.vel = vel
                        else
                            response.error = "MIDI_GetNote requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "TransposeMIDINotes" then
                        -- Transpose MIDI notes by item/take indices
                        if #args >= 4 then
                            local item_index = args[1]
                            local take_index = args[2]
                            local semitones = args[3]
                            local selected_only = args[4]
                            
                            -- Get item
                            local item = reaper.GetMediaItem(0, item_index)
                            if not item then
                                response.error = "Item not found"
                                response.ok = false
                            else
                                -- Get take
                                local take = reaper.GetMediaItemTake(item, take_index)
                                if not take then
                                    response.error = "Take not found"
                                    response.ok = false
                                else
                                    -- Check if MIDI
                                    if not reaper.TakeIsMIDI(take) then
                                        response.error = "Take is not MIDI"
                                        response.ok = false
                                    else
                                        -- Count notes
                                        local retval, notes = reaper.MIDI_CountEvts(take)
                                        local transposed = 0
                                        
                                        -- Transpose each note
                                        for i = 0, notes - 1 do
                                            local retval, selected, muted, startppqpos, endppqpos, chan, pitch, vel = reaper.MIDI_GetNote(take, i)
                                            
                                            if retval and (not selected_only or selected) then
                                                local new_pitch = math.max(0, math.min(127, pitch + semitones))
                                                reaper.MIDI_SetNote(take, i, selected, muted, startppqpos, endppqpos, chan, new_pitch, vel, false)
                                                transposed = transposed + 1
                                            end
                                        end
                                        
                                        -- Sort notes
                                        reaper.MIDI_Sort(take)
                                        
                                        response.ok = true
                                        response.transposed = transposed
                                        response.notes = notes
                                    end
                                end
                            end
                        else
                            response.error = "TransposeMIDINotes requires 4 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "QuantizeMIDINotes" then
                        -- Quantize MIDI notes by item/take indices
                        if #args >= 4 then
                            local item_index = args[1]
                            local take_index = args[2]
                            local grid_size = args[3]  -- In PPQ
                            local strength = args[4]
                            
                            -- Get item
                            local item = reaper.GetMediaItem(0, item_index)
                            if not item then
                                response.error = "Item not found"
                                response.ok = false
                            else
                                -- Get take
                                local take = reaper.GetMediaItemTake(item, take_index)
                                if not take then
                                    response.error = "Take not found"
                                    response.ok = false
                                else
                                    -- Check if MIDI
                                    if not reaper.TakeIsMIDI(take) then
                                        response.error = "Take is not MIDI"
                                        response.ok = false
                                    else
                                        -- Count notes
                                        local retval, notes = reaper.MIDI_CountEvts(take)
                                        local quantized = 0
                                        
                                        -- Quantize each note
                                        for i = 0, notes - 1 do
                                            local retval, selected, muted, startppqpos, endppqpos, chan, pitch, vel = reaper.MIDI_GetNote(take, i)
                                            
                                            if retval then
                                                -- Calculate quantized position
                                                local nearest_grid = math.floor(startppqpos / grid_size + 0.5) * grid_size
                                                -- Apply strength
                                                local new_pos = startppqpos + (nearest_grid - startppqpos) * strength
                                                -- Calculate new end position (maintain length)
                                                local length = endppqpos - startppqpos
                                                local new_end = new_pos + length
                                                
                                                reaper.MIDI_SetNote(take, i, selected, muted, new_pos, new_end, chan, pitch, vel, false)
                                                quantized = quantized + 1
                                            end
                                        end
                                        
                                        -- Sort notes
                                        reaper.MIDI_Sort(take)
                                        
                                        response.ok = true
                                        response.quantized = quantized
                                        response.notes = notes
                                    end
                                end
                            end
                        else
                            response.error = "QuantizeMIDINotes requires 4 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "HumanizeMIDITiming" then
                        -- Humanize MIDI notes by item/take indices
                        if #args >= 4 then
                            local item_index = args[1]
                            local take_index = args[2]
                            local timing_amount = args[3]  -- In seconds
                            local velocity_amount = args[4]  -- 0-1 range
                            
                            -- Get item
                            local item = reaper.GetMediaItem(0, item_index)
                            if not item then
                                response.error = "Item not found"
                                response.ok = false
                            else
                                -- Get take
                                local take = reaper.GetMediaItemTake(item, take_index)
                                if not take then
                                    response.error = "Take not found"
                                    response.ok = false
                                else
                                    -- Check if MIDI
                                    if not reaper.TakeIsMIDI(take) then
                                        response.error = "Take is not MIDI"
                                        response.ok = false
                                    else
                                        -- Count notes
                                        local retval, notes = reaper.MIDI_CountEvts(take)
                                        local humanized = 0
                                        
                                        local ppq_per_quarter = 960
                                        local max_timing_shift = timing_amount * ppq_per_quarter
                                        
                                        -- Humanize each note
                                        for i = 0, notes - 1 do
                                            local retval, selected, muted, startppqpos, endppqpos, chan, pitch, vel = reaper.MIDI_GetNote(take, i)
                                            
                                            if retval then
                                                -- Randomize timing
                                                local timing_shift = (math.random() * 2 - 1) * max_timing_shift
                                                local new_start = math.max(0, startppqpos + timing_shift)
                                                local new_end = endppqpos + timing_shift
                                                
                                                -- Randomize velocity
                                                local vel_shift = (math.random() * 2 - 1) * velocity_amount * 127
                                                local new_vel = math.max(1, math.min(127, math.floor(vel + vel_shift)))
                                                
                                                reaper.MIDI_SetNote(take, i, selected, muted, new_start, new_end, chan, pitch, new_vel, false)
                                                humanized = humanized + 1
                                            end
                                        end
                                        
                                        -- Sort notes
                                        reaper.MIDI_Sort(take)
                                        
                                        response.ok = true
                                        response.humanized = humanized
                                        response.notes = notes
                                    end
                                end
                            end
                        else
                            response.error = "HumanizeMIDITiming requires 4 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "AnalyzeMIDIPattern" then
                        -- Analyze MIDI pattern by item/take indices
                        if #args >= 2 then
                            local item_index = args[1]
                            local take_index = args[2]
                            
                            -- Get item
                            local item = reaper.GetMediaItem(0, item_index)
                            if not item then
                                response.error = "Item not found"
                                response.ok = false
                            else
                                -- Get take
                                local take = reaper.GetMediaItemTake(item, take_index)
                                if not take then
                                    response.error = "Take not found"
                                    response.ok = false
                                else
                                    -- Check if MIDI
                                    if not reaper.TakeIsMIDI(take) then
                                        response.error = "Take is not MIDI"
                                        response.ok = false
                                    else
                                        -- Count notes
                                        local retval, notes = reaper.MIDI_CountEvts(take)
                                        
                                        -- Analyze first few notes for patterns
                                        local pitches = {}
                                        local velocities = {}
                                        local max_notes = math.min(notes, 50)
                                        
                                        for i = 0, max_notes - 1 do
                                            local retval, selected, muted, startppqpos, endppqpos, chan, pitch, vel = reaper.MIDI_GetNote(take, i)
                                            if retval then
                                                table.insert(pitches, pitch)
                                                table.insert(velocities, vel)
                                            end
                                        end
                                        
                                        if #pitches == 0 then
                                            response.ok = true
                                            response.analysis = "No notes to analyze"
                                        else
                                            -- Basic pattern analysis
                                            local min_pitch = math.min(table.unpack(pitches))
                                            local max_pitch = math.max(table.unpack(pitches))
                                            local pitch_range = max_pitch - min_pitch
                                            
                                            local total_vel = 0
                                            for _, v in ipairs(velocities) do
                                                total_vel = total_vel + v
                                            end
                                            local avg_velocity = total_vel / #velocities
                                            
                                            -- Detect intervals
                                            local ascending = true
                                            local descending = true
                                            for i = 2, #pitches do
                                                if pitches[i] <= pitches[i-1] then
                                                    ascending = false
                                                end
                                                if pitches[i] >= pitches[i-1] then
                                                    descending = false
                                                end
                                            end
                                            
                                            local pattern_type = "mixed"
                                            if ascending then pattern_type = "ascending"
                                            elseif descending then pattern_type = "descending"
                                            end
                                            
                                            response.ok = true
                                            response.notes_analyzed = #pitches
                                            response.pitch_range = pitch_range
                                            response.pattern_type = pattern_type
                                            response.avg_velocity = avg_velocity
                                        end
                                    end
                                end
                            end
                        else
                            response.error = "AnalyzeMIDIPattern requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "GenerateMIDIChordSequence" then
                        -- Generate MIDI chord sequence by item/take indices
                        if #args >= 4 then
                            local item_index = args[1]
                            local take_index = args[2]
                            local chord_progression = args[3]  -- Table of chord names
                            local duration = args[4]
                            
                            -- Get item
                            local item = reaper.GetMediaItem(0, item_index)
                            if not item then
                                response.error = "Item not found"
                                response.ok = false
                            else
                                -- Get take
                                local take = reaper.GetMediaItemTake(item, take_index)
                                if not take then
                                    response.error = "Take not found"
                                    response.ok = false
                                else
                                    -- Check if MIDI
                                    if not reaper.TakeIsMIDI(take) then
                                        response.error = "Take is not MIDI"
                                        response.ok = false
                                    else
                                        -- Chord definitions (simplified)
                                        local chord_types = {
                                            maj = {0, 4, 7},
                                            min = {0, 3, 7},
                                            ["7"] = {0, 4, 7, 10},
                                            maj7 = {0, 4, 7, 11},
                                            min7 = {0, 3, 7, 10},
                                            dim = {0, 3, 6},
                                            aug = {0, 4, 8}
                                        }
                                        
                                        -- Note name to MIDI mapping
                                        local note_map = {C = 0, D = 2, E = 4, F = 5, G = 7, A = 9, B = 11}
                                        
                                        local ppq_per_quarter = 960
                                        local current_pos = 0
                                        local chords_added = 0
                                        
                                        for _, chord_name in ipairs(chord_progression) do
                                            -- Parse chord (e.g., "Cmaj", "Am7")
                                            local root_note = nil
                                            local chord_type = nil
                                            
                                            -- Find root note
                                            for note, value in pairs(note_map) do
                                                if string.sub(chord_name, 1, #note) == note then
                                                    root_note = value + 60  -- Middle octave
                                                    local rest = string.sub(chord_name, #note + 1)
                                                    
                                                    -- Handle sharps/flats
                                                    if string.sub(rest, 1, 1) == "#" then
                                                        root_note = root_note + 1
                                                        rest = string.sub(rest, 2)
                                                    elseif string.sub(rest, 1, 1) == "b" then
                                                        root_note = root_note - 1
                                                        rest = string.sub(rest, 2)
                                                    end
                                                    
                                                    -- Find chord type
                                                    chord_type = chord_types[rest] or chord_types.maj
                                                    break
                                                end
                                            end
                                            
                                            if root_note then
                                                -- Insert chord notes
                                                for _, interval in ipairs(chord_type) do
                                                    local pitch = root_note + interval
                                                    reaper.MIDI_InsertNote(take, false, false, current_pos, 
                                                                          current_pos + (duration * ppq_per_quarter),
                                                                          0, pitch, 80, false)
                                                end
                                                chords_added = chords_added + 1
                                                current_pos = current_pos + (duration * ppq_per_quarter)
                                            end
                                        end
                                        
                                        -- Sort notes
                                        reaper.MIDI_Sort(take)
                                        
                                        response.ok = true
                                        response.chords_added = chords_added
                                        response.progression = table.concat(chord_progression, " → ")
                                    end
                                end
                            end
                        else
                            response.error = "GenerateMIDIChordSequence requires 4 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "DetectMIDIChordProgressions" then
                        -- Detect chord progressions by item/take indices
                        if #args >= 2 then
                            local item_index = args[1]
                            local take_index = args[2]
                            
                            -- Get item
                            local item = reaper.GetMediaItem(0, item_index)
                            if not item then
                                response.error = "Item not found"
                                response.ok = false
                            else
                                -- Get take
                                local take = reaper.GetMediaItemTake(item, take_index)
                                if not take then
                                    response.error = "Take not found"
                                    response.ok = false
                                else
                                    -- Check if MIDI
                                    if not reaper.TakeIsMIDI(take) then
                                        response.error = "Take is not MIDI"
                                        response.ok = false
                                    else
                                        -- Get all notes
                                        local retval, notes = reaper.MIDI_CountEvts(take)
                                        
                                        -- Group notes by time to find chords
                                        local time_groups = {}
                                        
                                        for i = 0, notes - 1 do
                                            local retval, selected, muted, startppqpos, endppqpos, chan, pitch, vel = reaper.MIDI_GetNote(take, i)
                                            if retval then
                                                -- Quantize time to group simultaneous notes
                                                local time_key = math.floor(startppqpos / 240) * 240  -- Quarter note quantization
                                                
                                                if not time_groups[time_key] then
                                                    time_groups[time_key] = {}
                                                end
                                                table.insert(time_groups[time_key], pitch)
                                            end
                                        end
                                        
                                        -- Analyze chords
                                        local chords = {}
                                        local sorted_times = {}
                                        for time, _ in pairs(time_groups) do
                                            table.insert(sorted_times, time)
                                        end
                                        table.sort(sorted_times)
                                        
                                        local count = 0
                                        for _, time in ipairs(sorted_times) do
                                            if count >= 10 then break end  -- First 10 chords
                                            
                                            local pitches = time_groups[time]
                                            if #pitches >= 3 then  -- At least 3 notes for a chord
                                                -- Sort pitches
                                                table.sort(pitches)
                                                
                                                -- Basic chord detection
                                                local root = pitches[1] % 12
                                                local note_names = {"C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"}
                                                local chord_name = note_names[root + 1]
                                                
                                                -- Check for major/minor (simplified)
                                                if #pitches >= 3 then
                                                    local third = (pitches[2] - pitches[1]) % 12
                                                    if third == 4 then
                                                        chord_name = chord_name .. " major"
                                                    elseif third == 3 then
                                                        chord_name = chord_name .. " minor"
                                                    end
                                                end
                                                
                                                table.insert(chords, chord_name)
                                                count = count + 1
                                            end
                                        end
                                        
                                        if #chords > 0 then
                                            response.ok = true
                                            response.progression = table.concat(chords, " → ")
                                        else
                                            response.ok = true
                                            response.progression = "No clear chord progression detected"
                                        end
                                    end
                                end
                            end
                        else
                            response.error = "DetectMIDIChordProgressions requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "GetMIDINoteDistribution" then
                        -- Get MIDI note distribution by item/take indices
                        if #args >= 2 then
                            local item_index = args[1]
                            local take_index = args[2]
                            
                            -- Get item
                            local item = reaper.GetMediaItem(0, item_index)
                            if not item then
                                response.error = "Item not found"
                                response.ok = false
                            else
                                -- Get take
                                local take = reaper.GetMediaItemTake(item, take_index)
                                if not take then
                                    response.error = "Take not found"
                                    response.ok = false
                                else
                                    -- Check if MIDI
                                    if not reaper.TakeIsMIDI(take) then
                                        response.error = "Take is not MIDI"
                                        response.ok = false
                                    else
                                        -- Get all notes
                                        local retval, notes = reaper.MIDI_CountEvts(take)
                                        
                                        -- Count note occurrences
                                        local pitch_counts = {}
                                        local total_velocity = 0
                                        
                                        for i = 0, notes - 1 do
                                            local retval, selected, muted, startppqpos, endppqpos, chan, pitch, vel = reaper.MIDI_GetNote(take, i)
                                            if retval then
                                                pitch_counts[pitch] = (pitch_counts[pitch] or 0) + 1
                                                total_velocity = total_velocity + vel
                                            end
                                        end
                                        
                                        -- Build distribution info
                                        local distribution = {}
                                        for pitch, count in pairs(pitch_counts) do
                                            table.insert(distribution, {pitch=pitch, count=count})
                                        end
                                        
                                        -- Sort by count
                                        table.sort(distribution, function(a, b) return a.count > b.count end)
                                        
                                        response.ok = true
                                        response.notes_total = notes
                                        response.distribution = distribution
                                        response.avg_velocity = notes > 0 and (total_velocity / notes) or 0
                                    end
                                end
                            end
                        else
                            response.error = "GetMIDINoteDistribution requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "DetectMIDIKeySignature" then
                        -- Detect key signature by item/take indices
                        if #args >= 2 then
                            local item_index = args[1]
                            local take_index = args[2]
                            
                            -- Get item
                            local item = reaper.GetMediaItem(0, item_index)
                            if not item then
                                response.error = "Item not found"
                                response.ok = false
                            else
                                -- Get take
                                local take = reaper.GetMediaItemTake(item, take_index)
                                if not take then
                                    response.error = "Take not found"
                                    response.ok = false
                                else
                                    -- Check if MIDI
                                    if not reaper.TakeIsMIDI(take) then
                                        response.error = "Take is not MIDI"
                                        response.ok = false
                                    else
                                        -- Get all notes
                                        local retval, notes = reaper.MIDI_CountEvts(take)
                                        
                                        -- Count pitch classes
                                        local pitch_classes = {}
                                        for i = 0, 11 do
                                            pitch_classes[i] = 0
                                        end
                                        
                                        for i = 0, notes - 1 do
                                            local retval, selected, muted, startppqpos, endppqpos, chan, pitch, vel = reaper.MIDI_GetNote(take, i)
                                            if retval then
                                                local pitch_class = pitch % 12
                                                pitch_classes[pitch_class] = pitch_classes[pitch_class] + 1
                                            end
                                        end
                                        
                                        -- Key profiles (simplified)
                                        local major_profile = {6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88}
                                        local minor_profile = {6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17}
                                        
                                        local note_names = {"C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"}
                                        
                                        -- Calculate correlation with each key
                                        local best_major_key = nil
                                        local best_major_score = -1
                                        local best_minor_key = nil
                                        local best_minor_score = -1
                                        
                                        for root = 0, 11 do
                                            -- Calculate major correlation
                                            local major_score = 0
                                            local minor_score = 0
                                            
                                            for i = 0, 11 do
                                                local shifted_idx = (i + root) % 12
                                                major_score = major_score + pitch_classes[shifted_idx] * major_profile[i + 1]
                                                minor_score = minor_score + pitch_classes[shifted_idx] * minor_profile[i + 1]
                                            end
                                            
                                            if major_score > best_major_score then
                                                best_major_score = major_score
                                                best_major_key = root
                                            end
                                            
                                            if minor_score > best_minor_score then
                                                best_minor_score = minor_score
                                                best_minor_key = root
                                            end
                                        end
                                        
                                        -- Determine major or minor
                                        local key, confidence
                                        if best_major_score > best_minor_score then
                                            key = note_names[best_major_key + 1] .. " major"
                                            confidence = (best_major_score / (best_major_score + best_minor_score)) * 100
                                        else
                                            key = note_names[best_minor_key + 1] .. " minor"
                                            confidence = (best_minor_score / (best_major_score + best_minor_score)) * 100
                                        end
                                        
                                        response.ok = true
                                        response.key = key
                                        response.confidence = confidence
                                        response.notes_analyzed = notes
                                    end
                                end
                            end
                        else
                            response.error = "DetectMIDIKeySignature requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "Master_GetTempo" then
                        -- Get master tempo
                        local tempo = reaper.Master_GetTempo()
                        response.ok = true
                        response.ret = tempo
                    
                    elseif fname == "CountTempoTimeSigMarkers" then
                        -- Count tempo/time sig markers
                        if #args >= 1 then
                            local count = reaper.CountTempoTimeSigMarkers(args[1])
                            response.ok = true
                            response.ret = count
                        else
                            response.error = "CountTempoTimeSigMarkers requires 1 argument"
                            response.ok = false
                        end
                    
                    elseif fname == "PCM_Source_GetSectionInfo" then
                        -- Get PCM source section info
                        if #args >= 2 then
                            local source = args[1]
                            local offset = args[2]
                            -- Note: This is a simplified version - real API has more params
                            -- For video detection, we'll check file extension
                            local filename_result = reaper.GetMediaSourceFileName(source, "")
                            local has_video = false
                            if filename_result and filename_result ~= "" then
                                local ext = filename_result:match("%.([^%.]+)$")
                                if ext then
                                    ext = ext:lower()
                                    has_video = (ext == "mp4" or ext == "mov" or ext == "avi" or 
                                               ext == "mkv" or ext == "webm" or ext == "wmv")
                                end
                            end
                            response.ok = true
                            response.has_video = has_video
                            response.ret = true
                        else
                            response.error = "PCM_Source_GetSectionInfo requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "GetMediaSourceFileName" then
                        -- Get media source filename
                        if #args >= 2 then
                            local filename = reaper.GetMediaSourceFileName(args[1], args[2])
                            response.ok = true
                            response.ret = filename
                        else
                            response.error = "GetMediaSourceFileName requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "GetProjectInfo" then
                        if args_n >= 2 then
                            local val = reaper.GetSetProjectInfo(args[1] or 0, args[2], 0, false)
                            response.ok = true
                            response.ret = val
                        else
                            response.error = "GetProjectInfo requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "PCM_Source_BuildPeaks" then
                        -- Build peaks for PCM source
                        if #args >= 2 then
                            local ret = reaper.PCM_Source_BuildPeaks(args[1], args[2])
                            response.ok = true
                            response.ret = ret
                        else
                            response.error = "PCM_Source_BuildPeaks requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "UpdateItemInProject" then
                        -- Update item in project
                        if #args >= 1 then
                            reaper.UpdateItemInProject(args[1])
                            response.ok = true
                            response.ret = true
                        else
                            response.error = "UpdateItemInProject requires 1 argument"
                            response.ok = false
                        end
                    
                    elseif fname == "GetSet_ArrangeView2" then
                        -- Get/set arrange view
                        if #args >= 4 then
                            local screen_x_start, screen_x_end = reaper.GetSet_ArrangeView2(args[1], args[2], args[3], args[4])
                            response.ok = true
                            response.start_time = screen_x_start
                            response.end_time = screen_x_end
                            response.ret = true
                        else
                            response.error = "GetSet_ArrangeView2 requires 4 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "GetMediaItemTakeInfo_Value" then
                        -- Get take info value
                        if #args >= 2 then
                            local value = reaper.GetMediaItemTakeInfo_Value(args[1], args[2])
                            response.ok = true
                            response.ret = value
                        else
                            response.error = "GetMediaItemTakeInfo_Value requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "ValidatePtr" then
                        -- Validate pointer
                        if #args >= 2 then
                            local ptr = reaper.ValidatePtr(args[1], args[2])
                            response.ok = true
                            response.ret = ptr
                        else
                            response.error = "ValidatePtr requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "GetCurrentProjectInLoadSave" then
                        -- Get current project
                        local proj = reaper.GetCurrentProjectInLoadSave()
                        response.ok = true
                        response.ret = proj
                    
                    elseif fname == "Main_openProject" then
                        -- Open project
                        if #args >= 1 then
                            reaper.Main_openProject(args[1])
                            response.ok = true
                            response.ret = true
                        else
                            response.error = "Main_openProject requires 1 argument"
                            response.ok = false
                        end
                    
                    elseif fname == "GetProjectNotes" then
                        local notes = reaper.GetSetProjectNotes(args[1] or 0, false, "")
                        response.ok = true
                        response.ret = notes or ""
                    
                    elseif fname == "SetProjectNotes" then
                        if args_n >= 2 then
                            reaper.GetSetProjectNotes(args[1] or 0, true, tostring(args[2] or ""))
                            response.ok = true
                            response.ret = true
                        else
                            response.error = "SetProjectNotes requires 2 arguments"
                            response.ok = false
                        end
                    
                    elseif fname == "MIDI_SetNote" then
                        -- Set MIDI note properties
                        if #args >= 9 then
                            local retval = reaper.MIDI_SetNote(args[1], args[2], args[3], args[4], args[5], args[6], args[7], args[8], args[9])
                            response.ok = retval
                            response.ret = retval
                        else
                            response.error = "MIDI_SetNote requires 9 arguments"
                            response.ok = false
                        end
                    
                    else
                        -- Try generic function call with multi-return capture & smart index coercion
                        if reaper[fname] then
                            local packed = table.pack(pcall(reaper[fname], table.unpack(args, 1, args_n)))
                            if not packed[1] and args_n >= 1 and type(args[1]) == "number" then
                                local emsg = tostring(packed[2])
                                if emsg:find("expected") then
                                    local coerced = nil
                                    if emsg:find("MediaTrack") then
                                        coerced = resolve_track(args[1])
                                    elseif emsg:find("MediaItem_Take") then
                                        local it = reaper.GetMediaItem(0, args[1])
                                        if it then coerced = reaper.GetActiveTake(it) end
                                    elseif emsg:find("MediaItem") then
                                        coerced = resolve_item(args[1])
                                    end
                                    if coerced then
                                        args[1] = coerced
                                        packed = table.pack(pcall(reaper[fname], table.unpack(args, 1, args_n)))
                                    end
                                end
                            end
                            if packed[1] then
                                response.ok = true
                                if fname == "PCM_Source_Destroy" or fname == "DestroyAudioAccessor" then
                                    if type(args[1]) == "userdata" then
                                        unregister_ptr_key(tostring(args[1]))
                                    end
                                end
                                if packed.n <= 2 then
                                    response.ret = packed[2]
                                else
                                    local multi = {}
                                    local mn = packed.n - 1
                                    for mi = 1, mn do
                                        local mv = packed[mi + 1]
                                        multi[mi] = (mv == nil) and JSON_NULL or mv
                                    end
                                    response.ret = json_array(multi, mn)
                                end
                            else
                                response.error = "Error calling " .. fname .. ": " .. tostring(packed[2])
                            end
                        else
                            response.error = "Unknown function: " .. fname
                        end
                    end
                    
                    -- Write response
                    local response_json = encode_json(response)
                    debug_log("Sending response " .. i .. ": " .. response_json .. "\n")
                    write_file(numbered_response_file, response_json)
                    end
                end
            end)
            
            if not ok then
                -- Error occurred, write error response
                reaper.ShowConsoleMsg("ERROR processing request " .. i .. ": " .. tostring(err) .. "\n")
                local error_response = {ok = false, error = "Bridge error: " .. tostring(err)}
                write_file(numbered_response_file, encode_json(error_response))
            end
            
            -- Always clean up request file
            delete_file(numbered_request_file)
        end
    end
end

-- Main loop
ensure_dir()
reaper.ShowConsoleMsg("REAPER MCP Bridge v" .. BRIDGE_VERSION .. " (gen " .. tostring(my_generation) .. ") started\n")
reaper.ShowConsoleMsg("Bridge directory: " .. bridge_dir .. "\n")

function main()
    local cur_gen = tonumber(reaper.GetExtState(HEARTBEAT_SECTION, GENERATION_KEY))
    if (cur_gen and cur_gen ~= my_generation) or reaper.GetExtState(HEARTBEAT_SECTION, STOP_KEY) == "1" then
        reaper.ShowConsoleMsg("REAPER MCP Bridge gen " .. tostring(my_generation) .. " exiting cleanly\n")
        return
    end
    reaper.SetExtState(HEARTBEAT_SECTION, HEARTBEAT_KEY, tostring(reaper.time_precise()), false)
    process_request()
    reaper.defer(main)
end

main()