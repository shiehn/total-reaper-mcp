"""Advanced MIDI generation and manipulation tools (native async, index-safe)."""

from typing import Any, Dict, List, Optional, Union
from ..bridge import bridge


def _resolve_take_args(take_handle: Any) -> List[Any]:
    """Accept either a live __ptr dict or an integer item index."""
    if isinstance(take_handle, dict) and "__ptr" in take_handle:
        return [take_handle]
    if isinstance(take_handle, int):
        return [take_handle]
    return [take_handle]


async def create_new_midi_item(
    track_index: int,
    start_time: float,
    end_time: float,
    start_in_qn: Optional[float] = None,
) -> Dict[str, Any]:
    """Create a new MIDI item on a track.

    Returns item/take handles (valid in the bridge's handle registry) AND
    ``item_index`` on the track.
    """
    track_res = await bridge.call_lua("GetTrack", [0, track_index])
    if not track_res.get("ok") or not track_res.get("ret"):
        return {"success": False, "error": f"Track at index {track_index} not found"}

    track_handle = track_res["ret"]
    qn_mode = start_in_qn is not None
    res = await bridge.call_lua(
        "CreateNewMIDIItemInProj",
        [track_handle, start_time, end_time, qn_mode],
    )
    if not res.get("ok") or not res.get("ret"):
        return {"success": False, "error": res.get("error", "Failed to create MIDI item")}

    item_handle = res["ret"]
    take_res = await bridge.call_lua("GetActiveTake", [item_handle])
    item_idx_res = await bridge.call_lua(
        "GetMediaItemInfo_Value", [item_handle, "IP_ITEMNUMBER"]
    )
    return {
        "success": True,
        "item": item_handle,
        "item_index": int(item_idx_res.get("ret", -1)) if item_idx_res.get("ok") else -1,
        "take": take_res.get("ret") if take_res.get("ok") else None,
        "track_index": track_index,
        "start_time": start_time,
        "end_time": end_time,
    }


async def get_midi_hash(take_handle: Any) -> Dict[str, Any]:
    """Get hash of MIDI data for comparison/versioning."""
    res = await bridge.call_lua("MIDI_GetHash", [take_handle, True, ""])
    ret = res.get("ret")
    midi_hash = ret[1] if isinstance(ret, list) and len(ret) >= 2 else (ret or "")
    return {
        "success": bool(res.get("ok", False)),
        "hash": midi_hash,
        "notes_only": True,
    }


async def get_ppq_position_from_time(take_handle: Any, time: float) -> Dict[str, Any]:
    """Convert time in seconds to MIDI PPQ position."""
    res = await bridge.call_lua("MIDI_GetPPQPosFromProjTime", [take_handle, time])
    return {
        "success": bool(res.get("ok", False)),
        "ppq_pos": float(res.get("ret", 0.0)) if res.get("ok") else 0.0,
    }


async def get_ppq_pos_end_of_measure(take_handle: Any, ppq_pos: float) -> Dict[str, Any]:
    """Get PPQ position at the end of the measure containing ``ppq_pos``."""
    res = await bridge.call_lua("MIDI_GetPPQPos_EndOfMeasure", [take_handle, ppq_pos])
    return {
        "success": bool(res.get("ok", False)),
        "ppq_end": float(res.get("ret", ppq_pos)) if res.get("ok") else ppq_pos,
    }


async def get_ppq_pos_start_of_measure(take_handle: Any, ppq_pos: float) -> Dict[str, Any]:
    """Get PPQ position at the start of the measure containing ``ppq_pos``."""
    res = await bridge.call_lua("MIDI_GetPPQPos_StartOfMeasure", [take_handle, ppq_pos])
    return {
        "success": bool(res.get("ok", False)),
        "ppq_start": float(res.get("ret", ppq_pos)) if res.get("ok") else ppq_pos,
    }


async def get_midi_grid(take_handle: Any) -> Dict[str, Any]:
    """Get MIDI editor grid settings for a take."""
    res = await bridge.call_lua("MIDI_GetGrid", [take_handle])
    ret = res.get("ret")
    if isinstance(ret, list) and len(ret) >= 3:
        return {
            "success": True,
            "division": ret[0],
            "swing": ret[1],
            "note_length": ret[2],
        }
    return {
        "success": bool(res.get("ok", False)),
        "division": 0.25,
        "swing": 0.0,
        "note_length": 0.25,
    }


async def select_midi_notes(
    take_handle: Any,
    start_ppq: float,
    end_ppq: float,
    channel: int = -1,
    pitch_low: int = 0,
    pitch_high: int = 127,
) -> Dict[str, Any]:
    """Select MIDI notes within specified criteria in a single Lua call."""
    code = """
    local take = ...
    """
    await bridge.call_lua("MIDI_SelectAll", [take_handle, False])
    count_res = await bridge.call_lua("MIDI_CountEvts", [take_handle])
    ret = count_res.get("ret")
    note_count = int(ret[1]) if isinstance(ret, list) and len(ret) >= 2 else 0

    selected = 0
    for i in range(note_count):
        nr = await bridge.call_lua("MIDI_GetNote", [take_handle, i])
        nret = nr.get("ret")
        if nr.get("ok") and isinstance(nret, list) and len(nret) >= 8 and nret[0]:
            _, _sel, muted, n_start, n_end, n_chan, n_pitch, n_vel = nret[:8]
            if (
                start_ppq <= n_start < end_ppq
                and pitch_low <= n_pitch <= pitch_high
                and (channel == -1 or channel == n_chan)
            ):
                sr = await bridge.call_lua(
                    "MIDI_SetNote",
                    [take_handle, i, True, muted, n_start, n_end, n_chan, n_pitch, n_vel, True],
                )
                if sr.get("ok"):
                    selected += 1
    await bridge.call_lua("MIDI_Sort", [take_handle])
    return {"success": True, "notes_selected": selected, "total_notes": note_count}


async def get_track_midi_note_range(track_index: int) -> Dict[str, Any]:
    """Get MIDI note range stored in track extended state (or default 0..127)."""
    res = await bridge.call_lua("GetSetMediaTrackInfo_String", [track_index, "P_EXT:midi_note_range", "", False])
    raw = res.get("ret", "") if res.get("ok") else ""
    if isinstance(raw, list) and len(raw) >= 2:
        raw = raw[1]
    if isinstance(raw, str) and "-" in raw:
        try:
            lo, hi = raw.split("-", 1)
            return {"success": True, "note_low": int(lo), "note_high": int(hi)}
        except ValueError:
            pass
    return {"success": bool(res.get("ok", False)), "note_low": 0, "note_high": 127}


async def set_track_midi_note_range(track_index: int, note_low: int, note_high: int) -> Dict[str, Any]:
    """Set MIDI note range constraints for a track (stored in track ext state)."""
    lo = max(0, min(127, int(note_low)))
    hi = max(lo, min(127, int(note_high)))
    res = await bridge.call_lua(
        "GetSetMediaTrackInfo_String",
        [track_index, "P_EXT:midi_note_range", f"{lo}-{hi}", True],
    )
    return {"success": bool(res.get("ok", False)), "note_low": lo, "note_high": hi}


async def insert_midi_note_extended(
    take_handle: Any,
    pitch: int,
    velocity: int,
    start_beats: float,
    length_beats: float,
    channel: int = 0,
    selected: bool = False,
) -> Dict[str, Any]:
    """Insert a single MIDI note using musical beats relative to the take's start."""
    ppq_per_beat = 960.0
    start_ppq = start_beats * ppq_per_beat
    end_ppq = (start_beats + length_beats) * ppq_per_beat
    res = await bridge.call_lua(
        "MIDI_InsertNote",
        [take_handle, selected, False, start_ppq, end_ppq, channel, pitch, velocity, False],
    )
    return {
        "success": bool(res.get("ok", False)),
        "pitch": pitch,
        "velocity": velocity,
        "start_beats": start_beats,
        "length_beats": length_beats,
        "channel": channel,
    }


async def generate_chord_progression(
    take_handle: Any,
    progression: List[Dict[str, Any]],
    start_beat: float = 0.0,
) -> Dict[str, Any]:
    """Generate a chord progression in a MIDI take."""
    chord_types = {
        "major": [0, 4, 7],
        "minor": [0, 3, 7],
        "dim": [0, 3, 6],
        "aug": [0, 4, 8],
        "maj7": [0, 4, 7, 11],
        "min7": [0, 3, 7, 10],
        "dom7": [0, 4, 7, 10],
        "sus2": [0, 2, 7],
        "sus4": [0, 5, 7],
    }

    notes_created = 0
    current_beat = start_beat

    for chord in progression:
        root = int(chord.get("root", 60))
        chord_type = chord.get("type", "major")
        duration = float(chord.get("duration_beats", 4.0))
        velocity = int(chord.get("velocity", 80))
        intervals = chord_types.get(chord_type, chord_types["major"])

        for interval in intervals:
            pitch = root + interval
            while pitch > 127:
                pitch -= 12
            while pitch < 0:
                pitch += 12
            ppq_s = current_beat * 960.0
            ppq_e = (current_beat + duration) * 960.0
            res = await bridge.call_lua(
                "MIDI_InsertNote",
                [take_handle, False, False, ppq_s, ppq_e, 0, pitch, velocity, True],
            )
            if res.get("ok"):
                notes_created += 1

        current_beat += duration

    await bridge.call_lua("MIDI_Sort", [take_handle])
    return {
        "success": notes_created > 0,
        "notes_created": notes_created,
        "duration_beats": current_beat - start_beat,
    }


async def generate_scale_run(
    take_handle: Any,
    scale_type: str,
    root: int,
    start_beat: float,
    note_duration: float,
    num_octaves: int = 2,
    direction: str = "up",
) -> Dict[str, Any]:
    """Generate a scale run in a MIDI take."""
    scales = {
        "major": [0, 2, 4, 5, 7, 9, 11],
        "minor": [0, 2, 3, 5, 7, 8, 10],
        "harmonic_minor": [0, 2, 3, 5, 7, 8, 11],
        "pentatonic": [0, 2, 4, 7, 9],
        "blues": [0, 3, 5, 6, 7, 10],
        "chromatic": list(range(12)),
    }

    intervals = scales.get(scale_type, scales["major"])
    notes = []
    for octave in range(num_octaves):
        for interval in intervals:
            pitch = root + (octave * 12) + interval
            if 0 <= pitch <= 127:
                notes.append(pitch)

    if direction == "down":
        notes.reverse()
    elif direction == "both" and len(notes) > 1:
        notes = notes + notes[-2::-1]

    notes_created = 0
    current_beat = start_beat
    for pitch in notes:
        ppq_s = current_beat * 960.0
        ppq_e = (current_beat + note_duration) * 960.0
        res = await bridge.call_lua(
            "MIDI_InsertNote",
            [take_handle, False, False, ppq_s, ppq_e, 0, pitch, 80, True],
        )
        if res.get("ok"):
            notes_created += 1
        current_beat += note_duration

    await bridge.call_lua("MIDI_Sort", [take_handle])
    return {
        "success": notes_created > 0,
        "notes_created": notes_created,
        "duration_beats": current_beat - start_beat,
        "scale_type": scale_type,
        "direction": direction,
    }


def register_advanced_midi_tools(mcp) -> int:
    """Register advanced MIDI generation tools with MCP server."""
    tool_functions = [
        create_new_midi_item,
        get_midi_hash,
        get_ppq_position_from_time,
        get_ppq_pos_end_of_measure,
        get_ppq_pos_start_of_measure,
        get_midi_grid,
        select_midi_notes,
        get_track_midi_note_range,
        set_track_midi_note_range,
        insert_midi_note_extended,
        generate_chord_progression,
        generate_scale_run,
    ]
    for func in tool_functions:
        mcp.tool()(func)
    return len(tool_functions)
