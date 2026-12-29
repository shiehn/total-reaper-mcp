"""
High-leverage 2026 Agentic tools for REAPER MCP.

Designed for minimal IPC round-trips (even when REAPER is backgrounded),
musical time (bars/beats & note names), rich structured snapshots, ranked FX
discovery/inspection, note-level MIDI analysis & transposition, and sandboxed
ReaScript Lua execution.

Includes community-inspired tools:
- `midi_note_stats` & `midi_transpose_notes` inspired by @fortunto2 (b1bbce7)
- Ranked multi-token FX search & `add_fx_by_search` inspired by @jtmack6 (80bac05)
"""

import json
import os
from typing import Any, Dict, List, Optional, Union

from ..bridge import bridge
from .resolvers import resolve_track


def _parse_bool_env(name: str, default: bool = True) -> bool:
    raw = os.environ.get(name)
    if raw is None:
        return default
    return raw.strip().lower() not in ("0", "false", "no", "off")


def register_agentic_tools(mcp) -> int:
    """Register high-leverage agentic power tools."""

    @mcp.tool()
    async def get_project_snapshot(
        include_fx_params: bool = False,
        include_midi_notes: bool = False,
    ) -> str:
        """
        Return a complete structured JSON snapshot of the open REAPER project in one call:
        tempo, time signature, play state, cursor (seconds/bar/beat), time/loop selection,
        markers, regions, and every track's name, GUID, role, folder depth, dB volume, pan,
        mute/solo/arm state, sends, FX chain, and items with MIDI note counts.
        """
        res = await bridge.call_lua(
            "GetProjectSnapshot",
            [include_fx_params, include_midi_notes],
        )
        if not res.get("ok"):
            raise Exception(f"Failed to get project snapshot: {res.get('error', 'unknown')}")
        return json.dumps(res.get("snapshot", {}), indent=2)

    @mcp.tool()
    async def midi_write_notes(
        track: Union[str, int, Dict[str, Any]],
        notes: List[Dict[str, Any]],
        start_bar: int = 1,
        length_bars: int = 4,
        clear_existing: bool = False,
        item_index: Optional[int] = None,
    ) -> str:
        """
        Write a batch of MIDI notes in musical time (beats) in a single atomic REAPER call.

        Each note dict supports:
          - pitch: MIDI int (0-127) OR note name ("C4", "F#3", "Bb2")
          - start_beat: beat offset from item start (0.0 = downbeat)
          - duration_beats: length in quarter-note beats (default 0.5)
          - velocity: 1-127 (default 100)
          - channel: 0-15 (default 0)
        """
        resolved = await resolve_track(bridge, track)
        res = await bridge.call_lua(
            "WriteMIDINotesBatch",
            [resolved.index, notes, start_bar, length_bars, clear_existing, item_index],
        )
        if not res.get("ok"):
            raise Exception(f"Failed to write MIDI notes: {res.get('error', 'unknown')}")
        return json.dumps(res, indent=2)

    @mcp.tool()
    async def midi_read_notes(
        track: Optional[Union[str, int, Dict[str, Any]]] = None,
        item_index: Optional[int] = None,
    ) -> str:
        """
        Read MIDI notes across a track (or specific item, or entire project if track is omitted)
        in a single call. Returns JSON with note names, MIDI pitches, beat offsets, durations,
        velocities, channels, and pitch range summary.
        """
        track_idx: Optional[int] = None
        if track is not None:
            resolved = await resolve_track(bridge, track)
            track_idx = resolved.index
        res = await bridge.call_lua("ReadMIDINotesBatch", [track_idx, item_index])
        if not res.get("ok"):
            raise Exception(f"Failed to read MIDI notes: {res.get('error', 'unknown')}")
        return json.dumps(res, indent=2)

    @mcp.tool()
    async def midi_note_stats(
        track: Union[str, int, Dict[str, Any]],
    ) -> str:
        """
        Compute note range and pitch histogram (with frequencies in Hz) across all MIDI items
        on a track — useful for diagnosing register clashes/masking before mixing.
        """
        resolved = await resolve_track(bridge, track)
        code = f"""
        local tr = reaper.GetTrack(0, {resolved.index})
        if not tr then error("Track not found at index {resolved.index}") end
        local NAMES = {{"C","C#","D","D#","E","F","F#","G","G#","A","A#","B"}}
        local function note_name(p)
            return NAMES[(p % 12) + 1] .. tostring(math.floor(p / 12) - 1)
        end
        local hist, total, lo, hi, items = {{}}, 0, 128, -1, 0
        for i = 0, reaper.CountTrackMediaItems(tr) - 1 do
            local item = reaper.GetTrackMediaItem(tr, i)
            local take = item and reaper.GetActiveTake(item)
            if take and reaper.TakeIsMIDI(take) then
                items = items + 1
                local _, nn = reaper.MIDI_CountEvts(take)
                for k = 0, nn - 1 do
                    local ok_n, _, _, _, _, _, p = reaper.MIDI_GetNote(take, k)
                    if ok_n then
                        hist[p] = (hist[p] or 0) + 1
                        total = total + 1
                        if p < lo then lo = p end
                        if p > hi then hi = p end
                    end
                end
            end
        end
        local _, tname = reaper.GetTrackName(tr)
        local h = json_array({{}})
        for p = 0, 127 do
            if hist[p] then
                h[#h + 1] = {{
                    pitch = p,
                    name = note_name(p),
                    count = hist[p],
                    hz = 440.0 * (2.0 ^ ((p - 69) / 12.0))
                }}
            end
        end
        return {{
            track = tname,
            track_index = {resolved.index},
            items = items,
            notes = total,
            lowest = total > 0 and note_name(lo) or nil,
            highest = total > 0 and note_name(hi) or nil,
            histogram = h
        }}
        """
        res = await bridge.call_lua("ExecuteLua", [code, "midi_note_stats"])
        if not res.get("ok"):
            raise Exception(f"Failed to compute MIDI note stats: {res.get('error', 'unknown')}")
        return json.dumps(res.get("ret", {}), indent=2)

    @mcp.tool()
    async def midi_transpose_notes(
        track: Union[str, int, Dict[str, Any]],
        semitones: int,
        below_pitch: Optional[int] = None,
        above_pitch: Optional[int] = None,
        drop_doubled: bool = True,
        dry_run: bool = False,
    ) -> str:
        """
        Move a track's MIDI notes in a pitch range by `semitones` in one undoable step.
        Deduplicates pooled MIDI takes via MIDI_GetHash, and optionally drops notes that
        would collide with stationary notes at the target pitch.
        """
        resolved = await resolve_track(bridge, track)
        below_expr = "nil" if below_pitch is None else str(int(below_pitch))
        above_expr = "nil" if above_pitch is None else str(int(above_pitch))
        semi = int(semitones)
        drop_expr = "true" if drop_doubled else "false"
        dry_expr = "true" if dry_run else "false"

        code = f"""
        local tr = reaper.GetTrack(0, {resolved.index})
        if not tr then error("Track not found at index {resolved.index}") end
        local BELOW, ABOVE, SEMI = {below_expr}, {above_expr}, {semi}
        local DROP, DRY = {drop_expr}, {dry_expr}
        local function hit(p)
            if BELOW == nil and ABOVE == nil then return true end
            return (BELOW ~= nil and p < BELOW) or (ABOVE ~= nil and p > ABOVE)
        end
        local takes = {{}}
        for i = 0, reaper.CountTrackMediaItems(tr) - 1 do
            local item = reaper.GetTrackMediaItem(tr, i)
            local take = item and reaper.GetActiveTake(item)
            if take and reaper.TakeIsMIDI(take) then
                takes[#takes + 1] = take
            end
        end
        local plan = {{}}
        for _, take in ipairs(takes) do
            local _, hash = reaper.MIDI_GetHash(take, false, "")
            local _, nn = reaper.MIDI_CountEvts(take)
            local notes = {{}}
            for k = 0, nn - 1 do
                local ok_n, sel, mut, s, e, ch, p, v = reaper.MIDI_GetNote(take, k)
                if ok_n then
                    notes[#notes + 1] = {{k = k, sel = sel, mut = mut, s = s, e = e, ch = ch, p = p, v = v}}
                end
            end
            plan[#plan + 1] = {{take = take, hash = hash, notes = notes}}
        end
        local moved, dropped, skipped, edited = 0, 0, 0, 0
        for _, entry in ipairs(plan) do
            local _, now_hash = reaper.MIDI_GetHash(entry.take, false, "")
            if now_hash ~= entry.hash then
                skipped = skipped + 1
            else
                local del, touched = {{}}, false
                for _, n in ipairs(entry.notes) do
                    if hit(n.p) then
                        local target = n.p + SEMI
                        local dup = false
                        if DROP then
                            for _, m in ipairs(entry.notes) do
                                if m.p == target and not hit(m.p) and m.s < n.e and m.e > n.s then
                                    dup = true
                                    break
                                end
                            end
                        end
                        if target < 0 or target > 127 or dup then
                            dropped = dropped + 1
                            del[#del + 1] = n.k
                        else
                            moved = moved + 1
                            if not DRY then
                                reaper.MIDI_SetNote(entry.take, n.k, n.sel, n.mut, n.s, n.e, n.ch, target, n.v, true)
                            end
                        end
                        touched = true
                    end
                end
                if touched then edited = edited + 1 end
                if not DRY then
                    table.sort(del, function(a, b) return a > b end)
                    for _, k in ipairs(del) do
                        reaper.MIDI_DeleteNote(entry.take, k)
                    end
                    reaper.MIDI_Sort(entry.take)
                end
            end
        end
        local _, tname = reaper.GetTrackName(tr)
        return {{
            track = tname,
            track_index = {resolved.index},
            dry_run = DRY,
            moved = moved,
            dropped = dropped,
            takes_edited = edited,
            pooled_copies_skipped = skipped
        }}
        """
        res = await bridge.call_lua("ExecuteLua", [code, f"Transpose MIDI {semi:+d} st"])
        if not res.get("ok"):
            raise Exception(f"Failed to transpose MIDI notes: {res.get('error', 'unknown')}")
        return json.dumps(res.get("ret", {}), indent=2)

    @mcp.tool()
    async def list_installed_fx(
        query: str = "",
        fx_type: str = "all",
        limit: int = 50,
    ) -> str:
        """
        Search installed VST/VST3/AU/CLAP/JSFX plugins in REAPER with multi-token ranking.
        Args:
            query: Space-separated keywords (e.g. "Rea EQ", "cockos synth", "comp")
            fx_type: "all", "instrument", or "effect"
            limit: Maximum number of results to return (default 50)
        """
        res = await bridge.call_lua("ListInstalledFX", [query, fx_type, limit])
        if not res.get("ok"):
            raise Exception(f"Failed to list installed FX: {res.get('error', 'unknown')}")
        return json.dumps(res, indent=2)

    @mcp.tool()
    async def add_fx_by_search(
        track: Union[str, int, Dict[str, Any]],
        query: str,
        fx_type: str = "all",
    ) -> str:
        """
        Search installed plugins by multi-token ranked query, add the top match to a track,
        and report the added FX plus up to 4 runners-up so alternatives are visible.
        """
        resolved = await resolve_track(bridge, track)
        search_res = await bridge.call_lua("ListInstalledFX", [query, fx_type, 5])
        if not search_res.get("ok"):
            raise Exception(f"FX search failed: {search_res.get('error', 'unknown')}")
        plugins = search_res.get("plugins", [])
        if not plugins:
            return f"No plugins matched '{query}' (fx_type={fx_type})"
        best = plugins[0]
        # Strip format prefix (e.g. "VST: ReaComp (Cockos)" -> "ReaComp (Cockos)") for reliable matching
        add_name = best["name"]
        fx_res = await bridge.call_lua("TrackFX_AddByName", [resolved.index, add_name, False, -1])
        if not fx_res.get("ok") or fx_res.get("ret", -1) < 0:
            bare_name = add_name.split(": ", 1)[1] if ": " in add_name else add_name
            fx_res = await bridge.call_lua("TrackFX_AddByName", [resolved.index, bare_name, False, -1])
        if not fx_res.get("ok") or fx_res.get("ret", -1) < 0:
            raise Exception(f"Matched '{best['name']}' but REAPER could not instantiate it")
        runners_up = [p["name"] for p in plugins[1:]]
        return json.dumps({
            "ok": True,
            "track_index": resolved.index,
            "track_name": resolved.name,
            "fx_index": fx_res["ret"],
            "added": best["name"],
            "format": best.get("format", ""),
            "developer": best.get("developer", ""),
            "runners_up": runners_up,
        }, indent=2)

    @mcp.tool()
    async def inspect_track_fx(
        track: Union[str, int, Dict[str, Any]],
        fx_index: int = 0,
    ) -> str:
        """
        Inspect an FX plugin on a track in a single call, returning its name, preset,
        enabled/offline state, and all parameters (index, name, raw value, normalized 0..1,
        min, max, formatted display string).
        """
        resolved = await resolve_track(bridge, track)
        res = await bridge.call_lua("InspectTrackFX", [resolved.index, fx_index])
        if not res.get("ok"):
            raise Exception(f"Failed to inspect track FX: {res.get('error', 'unknown')}")
        return json.dumps(res, indent=2)

    @mcp.tool()
    async def set_track_fx_params(
        track: Union[str, int, Dict[str, Any]],
        fx_index: int,
        params: Dict[str, float],
        normalized: bool = True,
    ) -> str:
        """
        Set multiple parameters on a track FX plugin in one atomic call.
        Keys may be parameter indices (as strings, e.g. "0") or parameter names (exact or substring).
        """
        resolved = await resolve_track(bridge, track)
        res = await bridge.call_lua(
            "SetTrackFXParams",
            [resolved.index, fx_index, params, normalized],
        )
        if not res.get("ok"):
            raise Exception(f"Failed to set track FX params: {res.get('error', 'unknown')}")
        return json.dumps(res, indent=2)

    @mcp.tool()
    async def execute_lua(
        code: str,
        undo_label: str = "MCP Lua Script",
    ) -> str:
        """
        Execute sandboxed ReaScript Lua code inside REAPER in one undoable tick.
        Exposes `reaper` (with modal-dialog functions blocked), `math`, `string`,
        `table`, `utf8`, and `json_array`. Omits `os`, `io`, `package`, `require`,
        `dofile`, and `loadfile`. Return any JSON-serializable value to inspect results.
        Set env REAPER_MCP_ALLOW_LUA_EXEC=0 to disable.
        """
        if not _parse_bool_env("REAPER_MCP_ALLOW_LUA_EXEC", default=True):
            raise Exception("execute_lua is disabled by REAPER_MCP_ALLOW_LUA_EXEC=0")
        res = await bridge.call_lua("ExecuteLua", [code, undo_label])
        if not res.get("ok"):
            raise Exception(res.get("error", "Lua execution failed"))
        return json.dumps(res.get("ret"), indent=2)

    return 10
