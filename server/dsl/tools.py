"""
DSL/Macro tools for natural language REAPER control

This module exposes the high-level DSL wrappers as MCP tools.
These tools accept flexible natural language inputs and handle
disambiguation when needed.
"""

from typing import Optional, Union, Dict, Any, List
import math
from ..bridge import bridge
from .wrappers import (
    track_create, track_set_volume, track_set_pan, track_mute, track_solo,
    time_select, loop_create,
    item_insert_midi, item_quantize,
    transport_play, transport_stop, transport_set_tempo,
    context_get_tracks, context_get_tempo_info,
    OperationResult
)
from .resolvers import reset_context, _context as dsl_context
from difflib import SequenceMatcher

# Shared effect name mapping for DSL functions
EFFECT_MAP = {
    'reverb': 'ReaVerbate',
    'verb': 'ReaVerbate',
    'compression': 'ReaComp',
    'compressor': 'ReaComp',
    'comp': 'ReaComp',
    'eq': 'ReaEQ',
    'equalizer': 'ReaEQ',
    'delay': 'ReaDelay',
    'chorus': 'Chorus',
    'distortion': 'Distortion',
    'limiter': 'ReaLimit',
    'gate': 'ReaGate',
    'noise gate': 'ReaGate',
}


async def _find_fx_on_track(bridge, track_index: int, effect_name: str):
    """Find an FX on a track by friendly name. Returns 0-based FX index or None."""
    canonical = EFFECT_MAP.get(effect_name.lower(), effect_name)

    count_result = await bridge.call_lua("TrackFX_GetCount", [track_index])
    if not count_result.get("ok"):
        return None
    fx_count = count_result.get("ret", 0)

    for i in range(fx_count):
        name_result = await bridge.call_lua("TrackFX_GetFXName", [track_index, i, "", 256])
        if name_result.get("ok"):
            fx_name = name_result.get("ret", "")
            if canonical.lower() in fx_name.lower():
                return i

    return None


async def _fuzzy_match_param(bridge, track_index: int, fx_index: int, setting: str):
    """Find the best-matching parameter index in ONE Lua call, with common audio synonyms."""
    inspected = await bridge.call_lua("InspectTrackFX", [track_index, fx_index])
    if not inspected.get("ok"):
        return None
    params = inspected.get("params", [])
    if not params:
        return None

    synonyms = {
        "mix": ["mix", "wet", "blend", "dry/wet"],
        "amount": ["amount", "wet", "depth", "gain"],
        "cutoff": ["cutoff", "freq", "frequency"],
        "resonance": ["resonance", "bandwidth", "q", "res"],
        "threshold": ["threshold", "thresh"],
        "room": ["room", "room size", "size"],
    }
    setting_lower = setting.lower().strip()
    candidates = synonyms.get(setting_lower, [setting_lower])

    # 1. Exact synonym match
    for term in candidates:
        for p in params:
            if p.get("name", "").lower().strip() == term:
                return p["index"]

    # 2. Substring match across synonyms
    for term in candidates:
        for p in params:
            pname = p.get("name", "").lower()
            if term in pname or pname in term:
                return p["index"]

    # 3. Fuzzy ratio fallback
    best_index = None
    best_score = 0.0
    for p in params:
        pname = p.get("name", "").lower()
        for term in candidates:
            score = SequenceMatcher(None, term, pname).ratio()
            if score > best_score:
                best_score = score
                best_index = p["index"]

    return best_index if best_score >= 0.4 else None


def register_dsl_tools(mcp):
    """Register DSL/Macro tools for natural language control"""
    
    # Track Management Tools
    
    @mcp.tool()
    async def dsl_track_create(
        name: Optional[str] = None,
        role: Optional[str] = None,
        position: Optional[int] = None
    ) -> str:
        """
        Add a new instrument, voice, or sound to your project. Use when users want to add bass, drums, vocals, guitar, synth, or any new element.
        
        Args:
            name: Track name (e.g., "Bass", "Lead Synth")
            role: Track role/type (e.g., "bass", "drums", "keys", "vocals")
            position: Insert position (default: end of track list)
            
        Examples:
            - "I need something for the low end"
            - "add drums"
            - "make a place for my voice"
            - "I want to record my guitar"
        """
        result = await track_create(bridge, name, role, position)
        
        # Update context with the created track
        if result.success and result.targets:
            from .resolvers import TrackRef
            track_info = result.targets[0]
            # Get track GUID via GetTrackInfo (takes integer track index)
            ti_res = await bridge.call_lua("GetTrackInfo", [track_info['index']])
            guid = (ti_res.get('info') or {}).get('guid', '') if ti_res.get('ok') else ''
            
            track_ref = TrackRef(
                index=track_info['index'],
                name=track_info['name'],
                guid=guid,
                role=role
            )
            dsl_context.update_track(track_ref)
        
        # Include ReaScript calls in the response message
        response = result.to_string()
        
        if result.reascript_calls:
            response += "\n\n[ReaScript calls:"
            for call in result.reascript_calls:
                response += f"\n  {call['function']}({call['args']}) → {call.get('duration_ms', 0):.0f}ms"
            response += "]"
        
        # If there's an error, raise an exception so MCP sets isError properly
        if not result.success:
            raise Exception(response)
        
        return response
    
    @mcp.tool()
    async def dsl_track_volume(
        track: Union[str, int, Dict[str, Any]],
        volume: Union[float, str, Dict[str, Any]]
    ) -> str:
        """
        Make sounds louder or quieter. Use for 'turn up', 'turn down', 'too loud', 'can't hear', 'boost', 'cut', or any volume-related request.
        
        Args:
            track: Track reference - can be:
                - Index: 0, 1, 2...
                - Name: "Bass", "Drums" (fuzzy matched)
                - Role: "bass", "drums", "keys"
                - Dict: {"name": "Bass"}, {"role": "drums"}, {"has_fx": "Serum"}
                - Special: "last" (last referenced track)
            volume: Volume value - can be:
                - dB: -6, "-6dB", {"db": -6}
                - Linear: 0.5, {"linear": 0.5}
                - Relative: "+3", "-3dB", {"relative_db": -3}
                
        Examples:
            - "turn it down"
            - "too loud"
            - "I can't hear the vocals"
            - "bring up the drums"
        """
        result = await track_set_volume(bridge, track, volume)
        
        # Include ReaScript calls if any
        response = result.to_string()
        if result.reascript_calls:
            response += "\n\n[ReaScript calls:"
            for call in result.reascript_calls:
                response += f"\n  {call['function']}({call['args']}) → {call.get('duration_ms', 0):.0f}ms"
            response += "]"
        
        # If there's an error, raise an exception so MCP sets isError properly
        if not result.success:
            raise Exception(response)
        
        return response
    
    @mcp.tool()
    async def dsl_track_pan(
        track: Union[str, int, Dict[str, Any]],
        pan: Union[float, str, Dict[str, Any]]
    ) -> str:
        """
        Move sounds left, right, or center in the stereo field. Use for spatial positioning, spreading sounds out, or creating stereo width.
        
        Args:
            track: Track reference (same as dsl_track_volume)
            pan: Pan value - can be:
                - Numeric: -1.0 to 1.0 (-1=left, 0=center, 1=right)
                - L/R format: "L50", "R30", "C" (center)
                - Dict: {"value": 0.5}, {"relative": -0.2}
                
        Examples:
            - "move it to the left"
            - "put that on the right"
            - "spread them out"
            - "everything sounds in the middle"
        """
        result = await track_set_pan(bridge, track, pan)
        
        # If there\'s an error, raise an exception so MCP sets isError properly
        if not result.success:
            raise Exception(result.to_string())
            
        return result.to_string()
    
    @mcp.tool()
    async def dsl_track_mute(
        track: Union[str, int, Dict[str, Any]],
        mute: bool = True
    ) -> str:
        """
        Turn tracks on or off temporarily. Use when users want to silence, disable, or bring back specific sounds.
        
        Args:
            track: Track reference (same as dsl_track_volume)
            mute: True to mute, False to unmute
            
        Examples:
            - "turn that off"
            - "I don't want to hear that"
            - "kill the bass"
            - "bring it back"
        """
        result = await track_mute(bridge, track, mute)
        
        # If there\'s an error, raise an exception so MCP sets isError properly
        if not result.success:
            raise Exception(result.to_string())
            
        return result.to_string()
    
    @mcp.tool()
    async def dsl_track_solo(
        track: Union[str, int, Dict[str, Any]],
        solo: bool = True
    ) -> str:
        """
        Isolate one or more tracks to hear them alone. Use for 'just the drums', 'only the bass', or focusing on specific elements.
        
        Args:
            track: Track reference (same as dsl_track_volume)
            solo: True to solo, False to unsolo
            
        Examples:
            - "just the drums"
            - "only the bass"
            - "let me hear that by itself"
            - "isolate the vocals"
        """
        result = await track_solo(bridge, track, solo)
        
        # If there\'s an error, raise an exception so MCP sets isError properly
        if not result.success:
            raise Exception(result.to_string())
            
        return result.to_string()
    
    # Time and Loop Tools
    
    @mcp.tool()
    async def dsl_time_select(
        time: Union[str, float, Dict[str, Any]]
    ) -> str:
        """
        Highlight a section of your song. Use for selecting verses, choruses, bars, or any time region for editing.
        
        Args:
            time: Time range - can be:
                - Bars: "8 bars", "4 bars"
                - Seconds: 10.5 (duration from cursor)
                - Special: "selection", "loop", "cursor"
                - Dict: {"bars": 8, "from": "cursor"}, {"start": 0, "end": 10}
                - Region/Marker: {"region": "Chorus"}, {"marker": "Verse 2"}
                
        Examples:
            - "select this part"
            - "grab the chorus"
            - "from here to here"
            - "the next bit"
        """
        result = await time_select(bridge, time)
        
        # If there's an error, raise an exception so MCP sets isError properly
        if not result.success:
            raise Exception(result.to_string())
            
        return result.to_string()
    
    @mcp.tool()
    async def dsl_loop_create(
        track: Union[str, int, Dict[str, Any]],
        time: Union[str, float, Dict[str, Any]],
        midi: bool = True
    ) -> str:
        """
        Make a repeating section. Use when users want patterns, loops, or repeated musical phrases.
        
        Args:
            track: Track reference (same as dsl_track_volume)
            time: Time range for the loop (same as dsl_time_select)
            midi: True for MIDI item, False for audio item
            
        Examples:
            - "loop this"
            - "make it repeat"
            - "I want this to go on"
            - "repeat that section"
        """
        result = await loop_create(bridge, track, time, midi)
        
        # If there\'s an error, raise an exception so MCP sets isError properly
        if not result.success:
            raise Exception(result.to_string())
            
        return result.to_string()
    
    # Item and MIDI Tools
    
    @mcp.tool()
    async def dsl_midi_insert(
        track: Union[str, int, Dict[str, Any]],
        time: Union[str, float, Dict[str, Any]],
        midi_data: Dict[str, Any]
    ) -> str:
        """
        Add musical notes, melodies, or rhythms. Use for 'add notes', 'create melody', 'put down a beat'.
        
        Args:
            track: Track reference (same as dsl_track_volume)
            time: Time range for the MIDI item
            midi_data: MIDI data with notes array:
                {
                    "notes": [
                        {"pitch": 60, "start": 0.0, "length": 0.5, "velocity": 100},
                        {"pitch": 64, "start": 0.5, "length": 0.5, "velocity": 90}
                    ]
                }
                
        The MIDI data format matches common MIDI generation APIs.
        """
        result = await item_insert_midi(bridge, track, time, midi_data)
        
        # If there\'s an error, raise an exception so MCP sets isError properly
        if not result.success:
            raise Exception(result.to_string())
            
        return result.to_string()
    
    @mcp.tool()
    async def dsl_quantize(
        items: Union[str, Dict[str, Any]] = "selected",
        strength: float = 1.0,
        grid: str = "1/16",
        target: Optional[Union[str, Dict[str, Any]]] = None
    ) -> str:
        """
        Fix timing and rhythm issues. Use for 'tighten up', 'on beat', 'fix timing', 'clean up rhythm', or making things more precise.
        
        Args:
            items: Item selection - "selected", "all", "last", a track name/ref, or Dict: {"track": "drums", "time": "8 bars"}
            strength: Quantization strength (0.0 to 1.0, default 1.0 = 100%)
            grid: Grid resolution ("1/4", "1/8", "1/16", "1/32", etc.)
            target: Optional alias for `items`
            
        Examples:
            - "fix the timing"
            - "it's off beat"
            - "tighten it up"
            - "make it on time"
        """
        effective_items = target if target is not None else items
        result = await item_quantize(bridge, effective_items, strength, grid)
        
        # If there\'s an error, raise an exception so MCP sets isError properly
        if not result.success:
            raise Exception(result.to_string())
            
        return result.to_string()
    
    # Transport Tools
    
    @mcp.tool()
    async def dsl_play() -> str:
        """
        Start playing your music. Use for any variation of play, start, go, listen, or hear.
        
        Examples:
            - "play it"
            - "let's hear it"
            - "go"
            - "start"
        """
        result = await transport_play(bridge)
        
        # If there\'s an error, raise an exception so MCP sets isError properly
        if not result.success:
            raise Exception(result.to_string())
            
        return result.to_string()
    
    @mcp.tool()
    async def dsl_stop() -> str:
        """
        Stop the music. Use for stop, pause, halt, wait, or cease playback.
        
        Examples:
            - "stop"
            - "hold on"
            - "wait"
            - "pause"
        """
        result = await transport_stop(bridge)
        
        # If there\'s an error, raise an exception so MCP sets isError properly
        if not result.success:
            raise Exception(result.to_string())
            
        return result.to_string()
    
    @mcp.tool()
    async def dsl_set_tempo(bpm: float) -> str:
        """
        Change the speed of your song. Use for faster, slower, BPM changes, or energy adjustments.
        
        Args:
            bpm: Tempo in beats per minute (20.0 to 960.0)
            
        Examples:
            - "make it faster"
            - "slow it down"
            - "too slow"
            - "too fast"
        """
        result = await transport_set_tempo(bridge, bpm)
        
        # If there\'s an error, raise an exception so MCP sets isError properly
        if not result.success:
            raise Exception(result.to_string())
            
        return result.to_string()
    
    # Context and Query Tools
    
    @mcp.tool()
    async def dsl_list_tracks() -> str:
        """
        Show what's in your project. Use when users ask what tracks exist or want an overview.
        
        Examples:
            - "what do I have?"
            - "show me everything"
            - "list what's here"
            - "what tracks?"
        """
        result = await context_get_tracks(bridge)
        
        # If there\'s an error, raise an exception so MCP sets isError properly
        if not result.success:
            raise Exception(result.to_string())
            
        return result.to_string()
    
    @mcp.tool()
    async def dsl_get_tempo_info() -> str:
        """
        Check current speed and time signature. Use when users ask about tempo, BPM, or timing.
        
        Examples:
            - "how fast is this?"
            - "what's the speed?"
            - "tempo?"
            - "BPM?"
        """
        result = await context_get_tempo_info(bridge)
        
        # If there\'s an error, raise an exception so MCP sets isError properly
        if not result.success:
            raise Exception(result.to_string())
            
        return result.to_string()
    
    @mcp.tool()
    async def dsl_reset_context() -> str:
        """
        Start fresh with a clean slate. Use when users want to begin again or clear previous references.
        
        Use this if the context gets confused or to start fresh.
        """
        reset_context()
        return "Session context reset"
    
    # Track Management Extensions
    
    @mcp.tool()
    async def dsl_track_rename(
        track: Union[str, int, Dict[str, Any]],
        name: str
    ) -> str:
        """
        Rename a track. Use for 'rename track 2 to Bass', 'call it drums', 'change the name'.
        
        Args:
            track: Track reference (same as dsl_track_volume)
            name: New name for the track
            
        Examples:
            - "rename track 2 to Lead Guitar"
            - "rename the bass track to Electric Bass"
            - "call the first track Drums"
        """
        try:
            from .resolvers import resolve_track
            
            resolved_track = await resolve_track(bridge, track)
            track_index = resolved_track.index
            
            from server.tools.tracks import set_track_name
            result = await set_track_name(track_index, name)
            
            dsl_context.update_track(resolved_track)
            
            return f"Renamed track {track_index + 1} to '{name}'"
            
        except Exception as e:
            return f"Failed to rename track: {str(e)}"
    
    @mcp.tool()
    async def dsl_track_delete(
        track: Union[str, int, Dict[str, Any]]
    ) -> str:
        """
        Delete a track. Use for 'delete track', 'remove track', 'get rid of', 'delete empty tracks'.
        
        Args:
            track: Track reference to delete
            
        Examples:
            - "delete track 3"
            - "remove the empty tracks"
            - "get rid of the bass track"
        """
        try:
            from .resolvers import resolve_track
            
            resolved_track = await resolve_track(bridge, track)
            track_index = resolved_track.index
            
            from server.tools.tracks import delete_track
            result = await delete_track(track_index)
            
            # Clear last track reference if it was deleted
            if dsl_context.last_track and dsl_context.last_track.index == track_index:
                dsl_context.last_track = None
            
            return f"Deleted track {track_index + 1}"
            
        except Exception as e:
            return f"Failed to delete track: {str(e)}"
    
    @mcp.tool()
    async def dsl_track_delete_all() -> str:
        """
        Delete all tracks in the project. Use for 'delete all tracks', 'remove everything', 'clear the session', 'start over'.
        
        Examples:
            - "delete all the tracks in the session"
            - "remove all tracks"
            - "clear everything"
            - "I want to start over"
        """
        try:
            # Get all tracks
            tracks_result = await bridge.call_lua("GetAllTracksInfo", [])
            if not tracks_result.get('ok'):
                return "Failed to get track list"
            
            tracks = tracks_result.get('tracks', [])
            if not tracks:
                return "No tracks to delete"
            
            # Delete tracks in reverse order to avoid index shifting
            deleted_count = 0
            for i in range(len(tracks) - 1, -1, -1):
                try:
                    result = await bridge.call_lua("DeleteTrackByIndex", [i])
                    if result.get('ok'):
                        deleted_count += 1
                except Exception as e:
                    print(f"Failed to delete track {i}: {e}")
            
            # Clear context
            reset_context()
            
            return f"Deleted {deleted_count} tracks"
            
        except Exception as e:
            return f"Failed to delete all tracks: {str(e)}"
    
    @mcp.tool()
    async def dsl_track_arm(
        track: Union[str, int, Dict[str, Any]],
        armed: bool = True
    ) -> str:
        """
        Arm or unarm track for recording. Use for 'arm track', 'record enable', 'prepare for recording'.
        
        Args:
            track: Track reference to arm/unarm
            armed: True to arm, False to unarm
            
        Examples:
            - "arm track 1 for recording"
            - "record enable the guitar"
            - "unarm all tracks"
        """
        try:
            from .resolvers import resolve_track
            
            resolved_track = await resolve_track(bridge, track)
            track_index = resolved_track.index
            
            from server.tools.tracks import set_track_record_arm
            result = await set_track_record_arm(track_index, armed)
            
            dsl_context.update_track(resolved_track)
            
            action = "armed" if armed else "unarmed"
            return f"Track {track_index + 1} {action} for recording"
            
        except Exception as e:
            return f"Failed to arm track: {str(e)}"
    
    # Edit and Project Operations
    
    @mcp.tool()
    async def dsl_undo() -> str:
        """
        Undo the last action. Use for 'undo', 'undo that', 'go back', 'revert'.
        
        Examples:
            - "undo"
            - "undo that"
            - "go back one step"
        """
        try:
            from server.tools.project_state import undo_do_undo2
            result = await undo_do_undo2()
            return "Undid last action"
        except Exception as e:
            return f"Failed to undo: {str(e)}"
    
    @mcp.tool()
    async def dsl_save(
        name: Optional[str] = None
    ) -> str:
        """
        Save the project. Use for 'save', 'save project', 'save as'.
        
        Args:
            name: Optional filename for save as
            
        Examples:
            - "save the project"
            - "save"
            - "save as Final Mix"
        """
        # Save to a concrete .rpp path via Main_SaveProjectEx so REAPER NEVER
        # pops a modal "Save As" dialog — a dialog blocks the single-threaded
        # bridge and hangs every subsequent MCP call until dismissed. A named
        # save lands in ~/Music/REAPER Projects/<name>.rpp; an unnamed save
        # re-saves the current project file if it already has one, else falls
        # back to a default path.
        import os as _os
        try:
            proj_dir = _os.environ.get(
                'REAPER_MCP_PROJECT_DIR',
                _os.path.expanduser('~/Music/REAPER Projects'))
            _os.makedirs(proj_dir, exist_ok=True)

            target = None
            if name:
                if _os.path.isabs(name):
                    parent_dir = _os.path.dirname(name)
                    base = _os.path.basename(name)
                    safe_base = "".join(c for c in base if c not in '/\\:*?"<>|').strip() or "Untitled"
                    if not safe_base.lower().endswith('.rpp'):
                        safe_base += '.rpp'
                    _os.makedirs(parent_dir, exist_ok=True)
                    target = _os.path.join(parent_dir, safe_base)
                else:
                    safe = "".join(c for c in name if c not in '/\\:*?"<>|').strip() or "Untitled"
                    if not safe.lower().endswith('.rpp'):
                        safe += '.rpp'
                    target = _os.path.join(proj_dir, safe)
            else:
                # No name: reuse the current project's own file if it has one.
                cur = await bridge.call_lua("EnumProjects", [-1, ""])
                cur_path = ""
                if isinstance(cur, dict) and cur.get("ok"):
                    ret = cur.get("ret")
                    if isinstance(ret, list) and len(ret) > 1 and isinstance(ret[1], str):
                        cur_path = ret[1]
                    elif isinstance(ret, str):
                        cur_path = ret
                target = cur_path if cur_path.lower().endswith('.rpp') else _os.path.join(proj_dir, 'Untitled.rpp')

            result = await bridge.call_lua("Main_SaveProjectEx", [0, target, 0])
            if isinstance(result, dict) and not result.get("ok", False):
                return f"Failed to save project: {result.get('error', 'unknown')}"
            return f"Saved project to {target}"
        except Exception as e:
            return f"Failed to save project: {str(e)}"
    
    # Transport and Navigation
    
    @mcp.tool()
    async def dsl_go_to(
        position: Union[str, float, Dict[str, Any]]
    ) -> str:
        """
        Move playhead to position. Use for 'go to beginning', 'jump to end', 'go to 30 seconds'.
        
        Args:
            position: Where to go - "start", "end", seconds, or {"marker": "name"}
            
        Examples:
            - "go to the beginning"
            - "jump to the end"
            - "go to 30 seconds"
            - "go to the chorus marker"
        """
        try:
            from server.tools.transport import set_edit_cursor_position
            from server.tools.project import get_project_length
            
            # Handle different position formats
            if isinstance(position, str):
                if position.lower() in ["start", "beginning", "top"]:
                    pos_seconds = 0.0
                elif position.lower() in ["end", "finish"]:
                    length_res = await bridge.call_lua("GetProjectLength", [])
                    pos_seconds = float(length_res.get("ret", 0.0)) if length_res.get("ok") else 0.0
                else:
                    return f"Unknown position: {position}"
                    
            elif isinstance(position, (int, float)):
                pos_seconds = float(position)
                
            elif isinstance(position, dict) and "marker" in position:
                m_res = await bridge.call_lua("FindMarker", [str(position["marker"])])
                if m_res.get("ok") and m_res.get("found"):
                    pos_seconds = float(m_res.get("position", 0.0))
                else:
                    return f"Marker '{position['marker']}' not found"
                
            else:
                return f"Invalid position format: {position}"
            
            result = await set_edit_cursor_position(pos_seconds)
            return f"Moved to {pos_seconds:.1f} seconds"
            
        except Exception as e:
            return f"Failed to move position: {str(e)}"
    
    @mcp.tool()
    async def dsl_record() -> str:
        """
        Start recording. Use for 'record', 'start recording', 'rec'.
        
        Examples:
            - "record"
            - "start recording"
            - "begin recording"
        """
        try:
            from server.tools.transport import record
            result = await record()
            return "Recording started"
        except Exception as e:
            return f"Failed to start recording: {str(e)}"
    
    # Markers
    
    @mcp.tool()
    async def dsl_marker(
        action: str = "add",
        name: Optional[str] = None,
        position: Optional[Union[float, str]] = None
    ) -> str:
        """
        Work with markers. Use for 'add marker', 'insert marker here', 'delete marker'.
        
        Args:
            action: "add", "delete", "create_region", or "go_to"
            name: Name for the marker (when adding)
            position: Position in seconds, bars ("16 bars"), or range ("0-8") for regions
            
        Examples:
            - "insert a marker here"
            - "add marker called Verse"
            - "mark this as chorus"
        """
        try:
            if action == "add":
                from server.tools.markers import add_project_marker
                from server.tools.transport import get_cursor_position
                
                # Parse position
                if position is None:
                    # Get cursor position directly from bridge
                    pos_result = await bridge.call_lua("GetCursorPosition", [])
                    position_seconds = pos_result.get('ret', 0.0) if pos_result.get('ok') else 0.0
                elif isinstance(position, str) and position.endswith(' bars'):
                    # Convert bars to time
                    bars = int(position.split()[0])
                    # Get tempo
                    tempo_result = await bridge.call_lua("GetTempo", [])
                    tempo = tempo_result.get("ret", 120.0) if tempo_result.get("ok") else 120.0
                    # Assuming 4/4 time
                    position_seconds = (bars * 4 * 60) / tempo
                else:
                    position_seconds = float(position)
                
                # Default name if not specified
                if not name:
                    name = f"Marker at {position_seconds:.1f}s"
                
                # add_project_marker(is_region, position, name, region_end, want_index)
                result = await add_project_marker(False, position_seconds, name)
                return f"Added marker '{name}' at {position_seconds:.1f} seconds"
                
            elif action == "create_region":
                from server.tools.markers import add_project_marker
                
                # Parse position range
                if isinstance(position, str) and '-' in position:
                    start, end = position.split('-')
                    start = float(start)
                    end = float(end)
                else:
                    raise ValueError("Region position must be in format 'start-end'")
                
                # Default name if not specified
                if not name:
                    name = f"Region {start}-{end}s"
                
                # add_project_marker(is_region, position, name, region_end, want_index)
                result = await add_project_marker(True, start, name, end)
                return f"Created region '{name}' from {int(start) if start == int(start) else start} to {int(end) if end == int(end) else end} seconds"
                
            elif action == "go_to":
                if not name:
                    raise ValueError("Marker name required for go_to action")
                m_res = await bridge.call_lua("FindMarker", [name])
                if m_res.get("ok") and m_res.get("found"):
                    pos = float(m_res.get("position", 0.0))
                    await bridge.call_lua("SetEditCurPos", [pos, True, False])
                    return f"Moved to marker '{name}' at {pos:.2f}s"
                return f"Marker '{name}' not found"
                
            elif action == "delete":
                if not name:
                    raise ValueError("Marker name required for delete action")
                cnt_res = await bridge.call_lua("CountProjectMarkers", [0])
                total = (cnt_res.get("num_markers", 0) + cnt_res.get("num_regions", 0)) if cnt_res.get("ok") else 0
                deleted = 0
                for idx in range(total - 1, -1, -1):
                    em = await bridge.call_lua("EnumProjectMarkers", [idx])
                    if em.get("ok") and em.get("retval", 0) > 0 and not em.get("isrgn") and em.get("name") == name:
                        await bridge.call_lua("DeleteProjectMarker", [0, em["markrgnindexnumber"], False])
                        deleted += 1
                if deleted:
                    return f"Deleted marker '{name}'"
                return f"Marker '{name}' not found"
                
            else:
                return f"Unknown marker action: {action}"
                
        except Exception as e:
            return f"Failed to {action} marker: {str(e)}"
    
    # Editing Operations
    
    @mcp.tool()
    async def dsl_split(
        position: Optional[str] = "cursor"
    ) -> str:
        """
        Split items at position. Use for 'split here', 'cut at cursor', 'split items'.
        
        Args:
            position: Where to split - "cursor", "selection", or time in seconds
            
        Examples:
            - "split here"
            - "cut at cursor"
            - "split at playhead"
        """
        try:
            pos_val = None
            if position is None or str(position).lower() == "cursor":
                cur_res = await bridge.call_lua("GetCursorPosition", [])
                pos_val = float(cur_res.get("ret", 0.0)) if cur_res.get("ok") else 0.0
            else:
                try:
                    pos_val = float(position)
                except ValueError:
                    from .resolvers import resolve_time
                    tref = await resolve_time(bridge, position)
                    pos_val = tref.start
            res = await bridge.call_lua("SplitItemsAtPosition", [pos_val, None])
            if res.get("ok"):
                splits = res.get("splits", 0)
                return f"Split {splits} item(s) at {pos_val:.2f}s"
            return f"Failed to split items: {res.get('error', 'unknown')}"
        except Exception as e:
            return f"Failed to split items: {str(e)}"
    
    @mcp.tool()
    async def dsl_fade(
        type: str,
        duration: Optional[float] = 0.1
    ) -> str:
        """
        Add fades to selected items (or all items if none selected). Use for 'fade in', 'fade out', 'crossfade'.
        
        Args:
            type: Fade type - "in", "out", "both", or "cross"
            duration: Fade duration in seconds (default 0.1)
            
        Examples:
            - "fade in"
            - "fade out the end"
            - "add a crossfade"
        """
        try:
            fade_type = type.lower()
            if fade_type in ["in", "fadein"]:
                res = await bridge.call_lua("FadeItems", ["in", float(duration or 0.1), None])
                return f"Added {float(duration or 0.1):.2f}s fade in to {res.get('items_updated', 0)} item(s)"
            elif fade_type in ["out", "fadeout"]:
                res = await bridge.call_lua("FadeItems", ["out", float(duration or 0.1), None])
                return f"Added {float(duration or 0.1):.2f}s fade out to {res.get('items_updated', 0)} item(s)"
            elif fade_type == "both":
                res = await bridge.call_lua("FadeItems", ["both", float(duration or 0.1), None])
                return f"Added {float(duration or 0.1):.2f}s fade in/out to {res.get('items_updated', 0)} item(s)"
            elif fade_type in ["cross", "crossfade"]:
                await bridge.call_lua("Main_OnCommand", [40916, 0])  # Item: Crossfade items within selection
                return "Added crossfade to selected items"
            else:
                return f"Unknown fade type: {type}"
        except Exception as e:
            return f"Failed to add fade: {str(e)}"
    
    @mcp.tool()
    async def dsl_normalize(
        target: Optional[str] = "selected"
    ) -> str:
        """
        Normalize audio levels. Use for 'normalize', 'maximize volume', 'peak normalize'.
        
        Args:
            target: What to normalize - "selected", "all", or track reference
            
        Examples:
            - "normalize this"
            - "maximize the volume"
            - "normalize to 0dB"
        """
        try:
            track_idx_expr = "nil"
            if target and str(target).lower() not in ("selected", "all"):
                from .resolvers import resolve_track
                rt = await resolve_track(bridge, target)
                track_idx_expr = str(rt.index)
            select_all_expr = "true" if (target and str(target).lower() == "all") else "false"
            lua_code = f"""
            local target_track_idx = {track_idx_expr}
            local select_all = {select_all_expr}
            if target_track_idx ~= nil then
                reaper.Main_OnCommand(40289, 0) -- unselect all items
                local tr = reaper.GetTrack(0, target_track_idx)
                if tr then
                    for i = 0, reaper.CountTrackMediaItems(tr) - 1 do
                        reaper.SetMediaItemSelected(reaper.GetTrackMediaItem(tr, i), true)
                    end
                end
            elseif select_all then
                reaper.Main_OnCommand(40182, 0) -- select all items
            end
            local to_unselect = {{}}
            local audio_count = 0
            for i = 0, reaper.CountSelectedMediaItems(0) - 1 do
                local it = reaper.GetSelectedMediaItem(0, i)
                local take = it and reaper.GetActiveTake(it)
                if not take or reaper.TakeIsMIDI(take) or not reaper.GetMediaItemTake_Source(take) then
                    to_unselect[#to_unselect + 1] = it
                else
                    audio_count = audio_count + 1
                end
            end
            for _, it in ipairs(to_unselect) do
                reaper.SetMediaItemSelected(it, false)
            end
            if audio_count > 0 then
                reaper.Main_OnCommand(40108, 0) -- Item: Normalize items
            end
            return audio_count
            """
            res = await bridge.call_lua("ExecuteLua", [lua_code, "dsl_normalize"])
            if not res.get("ok"):
                return f"Failed to normalize: {res.get('error', 'unknown')}"
            n = int(res.get("ret", 0) or 0)
            if n == 0:
                return "Normalized 0 audio items (MIDI/empty items skipped)"
            return f"Normalized {n} selected audio item(s)"
        except Exception as e:
            return f"Failed to normalize: {str(e)}"
    
    @mcp.tool()
    async def dsl_reverse(
        target: Optional[str] = "selected"
    ) -> str:
        """
        Reverse audio. Use for 'reverse', 'play backwards', 'flip audio'.
        
        Args:
            target: What to reverse - "selected", "all", or track reference
            
        Examples:
            - "reverse this"
            - "play it backwards"
            - "flip the audio"
        """
        try:
            track_idx_expr = "nil"
            if target and str(target).lower() not in ("selected", "all"):
                from .resolvers import resolve_track
                rt = await resolve_track(bridge, target)
                track_idx_expr = str(rt.index)
            select_all_expr = "true" if (target and str(target).lower() == "all") else "false"
            lua_code = f"""
            local target_track_idx = {track_idx_expr}
            local select_all = {select_all_expr}
            if target_track_idx ~= nil then
                reaper.Main_OnCommand(40289, 0) -- unselect all items
                local tr = reaper.GetTrack(0, target_track_idx)
                if tr then
                    for i = 0, reaper.CountTrackMediaItems(tr) - 1 do
                        reaper.SetMediaItemSelected(reaper.GetTrackMediaItem(tr, i), true)
                    end
                end
            elseif select_all then
                reaper.Main_OnCommand(40182, 0) -- select all items
            end
            local to_unselect = {{}}
            local audio_count = 0
            for i = 0, reaper.CountSelectedMediaItems(0) - 1 do
                local it = reaper.GetSelectedMediaItem(0, i)
                local take = it and reaper.GetActiveTake(it)
                if not take or reaper.TakeIsMIDI(take) or not reaper.GetMediaItemTake_Source(take) then
                    to_unselect[#to_unselect + 1] = it
                else
                    audio_count = audio_count + 1
                end
            end
            for _, it in ipairs(to_unselect) do
                reaper.SetMediaItemSelected(it, false)
            end
            if audio_count > 0 then
                reaper.Main_OnCommand(41051, 0) -- Item: Reverse items as new take
            end
            return audio_count
            """
            res = await bridge.call_lua("ExecuteLua", [lua_code, "dsl_reverse"])
            if not res.get("ok"):
                return f"Failed to reverse audio: {res.get('error', 'unknown')}"
            n = int(res.get("ret", 0) or 0)
            if n == 0:
                return "Reversed 0 audio items (MIDI/empty items skipped)"
            return f"Reversed {n} selected audio item(s)"
        except Exception as e:
            return f"Failed to reverse audio: {str(e)}"
    
    # Project Operations
    
    @mcp.tool()
    async def dsl_render(
        format: Optional[str] = "wav",
        what: Optional[str] = "project"
    ) -> str:
        """
        Render/bounce audio. Use for 'bounce', 'render', 'export', 'mixdown'.
        
        Args:
            format: Output format - "wav", "mp3", "flac" 
            what: What to render - "project", "selection", "tracks"
            
        Examples:
            - "bounce to mp3"
            - "render the project"
            - "export as wav"
            - "mixdown"
        """
        try:
            from server.tools.rendering import render_project
            
            # Render with default bounds
            result = await render_project(bounds="entire_project")
            return f"Rendered project as {format}"
            
        except Exception as e:
            return f"Failed to render: {str(e)}"
    
    # Track Duplication
    
    @mcp.tool()
    async def dsl_track_duplicate(
        track: Union[str, int, Dict[str, Any]]
    ) -> str:
        """
        Duplicate a track with all settings. Use for 'duplicate', 'copy track', 'make another'.
        
        Args:
            track: Track to duplicate
            
        Examples:
            - "duplicate this track"
            - "copy the bass track"
            - "make another drums track"
        """
        try:
            from .resolvers import resolve_track
            resolved_track = await resolve_track(bridge, track)
            track_index = resolved_track.index
            
            # Unselect all tracks first so only the target track is duplicated
            await bridge.call_lua("Main_OnCommand", [40297, 0])
            await bridge.call_lua("SetTrackSelected", [track_index, True])
            await bridge.call_lua("Main_OnCommand", [40062, 0])  # Track: Duplicate tracks
            
            return f"Duplicated track {track_index + 1}"
            
        except Exception as e:
            return f"Failed to duplicate track: {str(e)}"
    
    # Selection Tools
    
    @mcp.tool()
    async def dsl_select(
        what: Union[str, Dict[str, Any]]
    ) -> str:
        """
        Select items or tracks. Use for 'select all', 'select none', 'select drums'.
        
        Args:
            what: What to select - "all", "none", or track/time specification
            
        Examples:
            - "select all"
            - "select nothing"
            - "select all items"
        """
        try:
            from server.tools.tracks import select_all_media_items, unselect_all_media_items
            
            if isinstance(what, str):
                if what.lower() in ["all", "everything"]:
                    result = await select_all_media_items()
                    return "Selected all items"
                elif what.lower() in ["none", "nothing"]:
                    result = await unselect_all_media_items()
                    return "Deselected all items"
                else:
                    return f"Unknown selection: {what}"
            else:
                # TODO: Implement track/time-based selection
                return "Complex selections not yet implemented"
                
        except Exception as e:
            return f"Failed to select: {str(e)}"
    
    # Track Organization
    
    @mcp.tool()
    async def dsl_track_color(
        track: Union[str, int, Dict[str, Any]],
        color: str
    ) -> str:
        """
        Color tracks for organization. Use for 'color the drums red', 'make it blue', 'color code'.
        
        Args:
            track: Track to color
            color: Color name - "red", "green", "blue", "yellow", "purple", "orange"
            
        Examples:
            - "color the drums red"
            - "make the bass track green"
            - "color this blue"
        """
        try:
            from .resolvers import resolve_track
            from server.tools.tracks import set_track_color
            
            resolved_track = await resolve_track(bridge, track)
            track_index = resolved_track.index
            
            color_rgb_map = {
                "red": (255, 0, 0),
                "green": (0, 200, 80),
                "blue": (0, 120, 255),
                "yellow": (255, 220, 0),
                "purple": (170, 0, 255),
                "orange": (255, 128, 0),
                "cyan": (0, 220, 220),
                "pink": (255, 105, 180),
                "white": (255, 255, 255),
                "black": (20, 20, 20),
                "gray": (128, 128, 128),
                "grey": (128, 128, 128),
            }
            r, g, b = color_rgb_map.get(color.lower(), (255, 0, 0))
            res = await bridge.call_lua("SetTrackColorRGB", [track_index, r, g, b])
            if not res.get("ok"):
                return f"Failed to color track: {res.get('error', 'unknown')}"
            
            dsl_context.update_track(resolved_track)
            return f"Colored track {track_index + 1} {color}"
            
        except Exception as e:
            return f"Failed to color track: {str(e)}"
    
    @mcp.tool()
    async def dsl_group_tracks(
        tracks: Optional[List[Union[str, int]]] = None,
        name: Optional[str] = None
    ) -> str:
        """
        Group tracks into folders. Use for 'group these tracks', 'make a drum folder', 'organize tracks'.
        
        Args:
            tracks: List of tracks to group (None = selected tracks)
            name: Name for the folder track
            
        Examples:
            - "group the drum tracks"
            - "make a folder for these"
            - "organize into groups"
        """
        try:
            from .resolvers import resolve_track
            indices = []
            if tracks:
                for t in tracks:
                    rt = await resolve_track(bridge, t)
                    indices.append(rt.index)
            else:
                all_res = await bridge.call_lua("GetAllTracksInfo", [])
                all_tracks = all_res.get("tracks", []) if all_res.get("ok") else []
                for info in all_tracks:
                    sel_res = await bridge.call_lua("GetMediaTrackInfo_Value", [info["index"], "I_SELECTED"])
                    if sel_res.get("ok") and sel_res.get("ret", 0) > 0:
                        indices.append(info["index"])
                if not indices and all_tracks:
                    indices = [info["index"] for info in all_tracks]
            if not indices:
                return "No tracks specified or selected to group"
            res = await bridge.call_lua("GroupTracksIntoFolder", [indices, name or "Group"])
            if res.get("ok"):
                folder_name = res.get("folder_name", name or "Group")
                return f"Grouped tracks into folder '{folder_name}' ({len(indices)} tracks, track {res.get('folder_track_index', 0) + 1})"
            return f"Failed to group tracks: {res.get('error', 'unknown')}"
        except Exception as e:
            return f"Failed to group tracks: {str(e)}"
    
    # Regions and Markers Extended
    
    @mcp.tool()
    async def dsl_region(
        action: str = "create",
        name: Optional[str] = None,
        start: Optional[float] = None,
        end: Optional[float] = None
    ) -> str:
        """
        Work with regions. Use for 'create region', 'name this section verse', 'mark the chorus'.
        
        Args:
            action: "create", "delete", or "name"
            name: Name for the region
            start: Start position (None = use selection)
            end: End position (None = use selection)
            
        Examples:
            - "create a region called verse"
            - "mark this section as chorus"
            - "name this intro"
        """
        try:
            if action == "create":
                from server.tools.markers import add_project_marker

                # Get current time selection if positions not specified
                if start is None or end is None:
                    ts_res = await bridge.call_lua("GetTimeSelection", [])
                    sel_start = float(ts_res.get("start", 0.0)) if ts_res.get("ok") else 0.0
                    sel_end = float(ts_res.get("end", 0.0)) if ts_res.get("ok") else 0.0
                    if sel_end > sel_start:
                        if start is None:
                            start = sel_start
                        if end is None:
                            end = sel_end
                    else:
                        if start is None:
                            start = 0.0
                        if end is None:
                            end = start + 10.0

                if not name:
                    name = f"Region {int(start)}-{int(end)}"

                await add_project_marker(True, start, name, end)
                return f"Created region '{name}' from {start:.1f} to {end:.1f} seconds"

            elif action == "delete":
                if not name:
                    return "Region name required for delete action"
                cnt_res = await bridge.call_lua("CountProjectMarkers", [0])
                total = (cnt_res.get("num_markers", 0) + cnt_res.get("num_regions", 0)) if cnt_res.get("ok") else 0
                deleted = 0
                for idx in range(total - 1, -1, -1):
                    em = await bridge.call_lua("EnumProjectMarkers", [idx])
                    if em.get("ok") and em.get("retval", 0) > 0 and em.get("isrgn") and em.get("name") == name:
                        await bridge.call_lua("DeleteProjectMarker", [0, em["markrgnindexnumber"], True])
                        deleted += 1
                if deleted:
                    return f"Deleted region '{name}'"
                return f"Region '{name}' not found"

            else:
                return f"Region action '{action}' not yet implemented"
                
        except Exception as e:
            return f"Failed to {action} region: {str(e)}"
    
    # Routing/Sends
    
    @mcp.tool()
    async def dsl_send(
        from_track: Union[str, int, Dict[str, Any]],
        to_track: Union[str, int, Dict[str, Any]],
        amount: Optional[float] = 0.0
    ) -> str:
        """
        Create sends between tracks. Use for 'send drums to reverb', 'route to bus', 'create send'.
        
        Args:
            from_track: Source track
            to_track: Destination track
            amount: Send amount in dB (default 0.0)
            
        Examples:
            - "send the vocals to reverb"
            - "route drums to bus 1"
            - "create a send to the delay track"
        """
        try:
            from .resolvers import resolve_track
            from server.tools.routing_sends import create_track_send
            
            # Resolve tracks
            source = await resolve_track(bridge, from_track)
            dest = await resolve_track(bridge, to_track)
            
            result = await create_track_send(source.index, dest.index)
            import re as _re
            match = _re.search(r'send index: (\d+)', result)
            if match and amount is not None:
                send_idx = int(match.group(1))
                gain = math.pow(10.0, float(amount) / 20.0)
                await bridge.call_lua("SetTrackSendInfo_Value", [source.index, 0, send_idx, "D_VOL", gain])
            
            # Update context
            dsl_context.update_track(source)
            
            db_str = f" at {float(amount):+.1f} dB" if amount else ""
            return f"Created send from track {source.index + 1} to track {dest.index + 1}{db_str}"
            
        except Exception as e:
            return f"Failed to create send: {str(e)}"
    
    # FX/Effects Tools
    
    @mcp.tool()
    async def dsl_add_effect(
        track: Union[str, int, Dict[str, Any]],
        effect: str,
        preset: Optional[str] = None
    ) -> str:
        """
        Add an effect to a track. Use for 'add reverb to vocals', 'put compression on drums', 
        'add eq to bass', 'insert delay on guitar'. Common effects: reverb, compression, eq, 
        delay, chorus, distortion, limiter.
        """
        try:
            from .resolvers import resolve_track
            from server.tools.fx import track_fx_add_by_name
            
            resolved_track = await resolve_track(bridge, track)
            track_index = resolved_track.index
            
            fx_name = EFFECT_MAP.get(effect.lower(), effect)
            
            # Add the effect
            result = await track_fx_add_by_name(track_index, fx_name)
            
            dsl_context.update_track(resolved_track)
            
            # Apply preset if specified
            preset_msg = ""
            if preset:
                fx_idx = await _find_fx_on_track(bridge, track_index, fx_name)
                if fx_idx is not None:
                    pr = await bridge.call_lua("TrackFX_SetPreset", [track_index, fx_idx, preset])
                    if pr.get("ok") and pr.get("ret"):
                        preset_msg = f" with preset '{preset}'"
                    else:
                        preset_msg = f" (preset '{preset}' not found)"
                else:
                    preset_msg = f" (could not locate FX to apply preset '{preset}')"
            
            return f"Added {effect} to track {track_index + 1}{preset_msg}"
            
        except Exception as e:
            return f"Failed to add effect: {str(e)}"
    
    @mcp.tool()
    async def dsl_adjust_effect(
        track: Union[str, int, Dict[str, Any]],
        effect: str,
        setting: str,
        value: Union[float, str]
    ) -> str:
        """
        Adjust effect parameters. Use for 'make reverb wetter', 'increase compression ratio',
        'boost highs on eq', 'set delay time to 1/8'. Setting can be: amount, mix, ratio,
        threshold, frequency, time, feedback, etc.
        """
        try:
            from .resolvers import resolve_track

            resolved_track = await resolve_track(bridge, track)
            track_index = resolved_track.index

            # Find the FX on the track
            fx_index = await _find_fx_on_track(bridge, track_index, effect)
            if fx_index is None:
                return f"Could not find {effect} on track {track_index + 1}"

            # Find the matching parameter
            param_index = await _fuzzy_match_param(bridge, track_index, fx_index, setting)
            if param_index is None:
                return f"Could not find parameter '{setting}' on {effect}"

            # Get current value and range
            param_result = await bridge.call_lua("TrackFX_GetParam", [track_index, fx_index, param_index])
            if not param_result.get("ok"):
                return f"Failed to read parameter '{setting}'"

            old_value = param_result.get("value", 0.0)
            min_val = param_result.get("min", 0.0)
            max_val = param_result.get("max", 1.0)

            # Map descriptive values to numeric (normalized 0-1, then scaled to param range)
            if isinstance(value, str):
                value_map = {
                    'wet': 0.7, 'wetter': 0.8, 'dry': 0.2,
                    'subtle': 0.3, 'heavy': 0.8, 'gentle': 0.3,
                    'strong': 0.7, 'max': 1.0, 'min': 0.0,
                    'half': 0.5, 'full': 1.0, 'off': 0.0,
                }
                normalized = value_map.get(value.lower())
                if normalized is not None:
                    new_value = min_val + normalized * (max_val - min_val)
                else:
                    try:
                        new_value = float(value)
                    except ValueError:
                        new_value = min_val + 0.5 * (max_val - min_val)
            else:
                new_value = float(value)

            # Clamp to valid range
            new_value = max(min_val, min(max_val, new_value))

            # Set the parameter
            set_result = await bridge.call_lua("TrackFX_SetParam", [track_index, fx_index, param_index, new_value])
            if not set_result.get("ok"):
                return f"Failed to set parameter '{setting}'"

            # Get param name for display
            name_result = await bridge.call_lua("TrackFX_GetParamName", [track_index, fx_index, param_index, "", 256])
            param_display = name_result.get("ret", setting) if name_result.get("ok") else setting

            dsl_context.update_track(resolved_track)

            return f"Adjusted {effect} {param_display} from {old_value:.3f} to {new_value:.3f} on track {track_index + 1}"

        except Exception as e:
            return f"Failed to adjust effect: {str(e)}"
    
    @mcp.tool()
    async def dsl_effect_bypass(
        track: Union[str, int, Dict[str, Any]],
        effect: str,
        bypass: bool = True
    ) -> str:
        """
        Bypass or enable effects. Use for 'bypass reverb', 'turn off compression',
        'disable all effects', 'unmute the delay'.
        """
        try:
            from .resolvers import resolve_track

            resolved_track = await resolve_track(bridge, track)
            track_index = resolved_track.index

            # Find the FX on the track
            fx_index = await _find_fx_on_track(bridge, track_index, effect)
            if fx_index is None:
                return f"Could not find {effect} on track {track_index + 1}"

            # Set enabled state (bypass is inverse of enabled)
            result = await bridge.call_lua("TrackFX_SetEnabled", [track_index, fx_index, not bypass])
            if not result.get("ok"):
                return f"Failed to {'bypass' if bypass else 'enable'} {effect}: {result.get('error', 'Unknown error')}"

            dsl_context.update_track(resolved_track)

            action = "Bypassed" if bypass else "Enabled"
            return f"{action} {effect} on track {track_index + 1}"

        except Exception as e:
            return f"Failed to bypass effect: {str(e)}"
    
    # Routing Tools
    
    @mcp.tool()
    async def dsl_create_send(
        from_track: Union[str, int, Dict[str, Any]],
        to_track: Union[str, int, Dict[str, Any]],
        amount: float = 0.5,
        pre_fader: bool = False
    ) -> str:
        """
        Create a send between tracks. Use for 'send vocals to reverb', 'route drums to bus',
        'create reverb send at 30%', 'add pre-fader send'. Amount is 0-1 (0% to 100%).
        """
        try:
            from .resolvers import resolve_track
            from server.tools.routing_sends import create_track_send, set_track_send_ui_vol
            
            source = await resolve_track(bridge, from_track)
            dest = await resolve_track(bridge, to_track)
            
            # Create the send
            result = await create_track_send(source.index, dest.index)
            
            # Extract send index from result
            import re
            match = re.search(r'send index: (\d+)', result)
            if not match:
                raise Exception("Failed to get send index from create result")
            send_index = int(match.group(1))
            
            # Set send amount (convert 0-1 to normalized volume)
            await set_track_send_ui_vol(source.index, send_index, amount)
            
            # Set pre-fader mode if requested
            if pre_fader:
                from server.tools.routing_sends import set_send_mode
                await set_send_mode(source.index, send_index, 1)  # 1 = pre-fader
            
            # Update context
            dsl_context.update_track(source)
            
            mode = "pre-fader" if pre_fader else "post-fader"
            return f"Created {mode} send from track {source.index + 1} to track {dest.index + 1} at {int(amount * 100)}%"
            
        except Exception as e:
            return f"Failed to create send: {str(e)}"
    
    @mcp.tool()
    async def dsl_create_bus(
        name: str,
        source_tracks: Union[str, List[str]],
        add_effect: Optional[str] = None
    ) -> str:
        """
        Create a bus and route tracks to it. Use for 'create drum bus', 'make vocal bus with compression',
        'group all guitars', 'create reverb bus'. Can specify track names or patterns like 'all drums'.
        """
        try:
            from .resolvers import resolve_track, resolve_tracks_pattern
            from server.tools.routing_sends import create_track_send
            
            # Resolve source tracks BEFORE creating the bus so the bus can never match itself
            if isinstance(source_tracks, str):
                if source_tracks.startswith('all '):
                    tracks = await resolve_tracks_pattern(bridge, source_tracks)
                else:
                    tracks = [await resolve_track(bridge, source_tracks)]
            else:
                tracks = []
                for t in source_tracks:
                    tracks.append(await resolve_track(bridge, t))

            # Create the bus track
            await dsl_track_create(name)
            bus_track = dsl_context.last_track
            
            if not bus_track:
                return "Failed to create bus track"
            
            # Route source tracks to the bus (guarding against self-sends) and disable direct master send
            routed = []
            errors = []
            for track in tracks:
                if track.index == bus_track.index or (track.guid and bus_track.guid and track.guid == bus_track.guid):
                    continue
                try:
                    await create_track_send(track.index, bus_track.index)
                    await bridge.call_lua("SetMediaTrackInfo_Value", [track.index, "B_MAINSEND", 0])
                    routed.append(track.name)
                except Exception as route_err:
                    errors.append(f"{track.name}: {route_err}")
            
            # Add effect if specified
            effect_msg = ""
            if add_effect:
                try:
                    await dsl_add_effect(bus_track.index, add_effect)
                    effect_msg = f" with {add_effect}"
                except Exception as fx_err:
                    effect_msg = f" (failed to add {add_effect}: {fx_err})"
            
            err_msg = f" (errors: {'; '.join(errors)})" if errors else ""
            bus_label = name if name.lower().endswith("bus") else f"{name} bus"
            return f"Created {bus_label}{effect_msg}, routed {len(routed)} tracks: {', '.join(routed)}{err_msg}"
            
        except Exception as e:
            return f"Failed to create bus: {str(e)}"
    
    # Automation Tools
    
    @mcp.tool()
    async def dsl_automate(
        track: Union[str, int, Dict[str, Any]],
        parameter: str,
        automation_type: str,
        details: Optional[str] = None
    ) -> str:
        """
        Create automation. Use for 'automate volume', 'fade in over 4 bars', 'pan left to right',
        'filter sweep up', 'automate reverb mix'. Types: fade_in, fade_out, sweep_up, sweep_down,
        pan_sweep, custom. Details like '4 bars' or 'during chorus'.
        """
        try:
            from .resolvers import resolve_track
            from server.tools.automation import insert_envelope_point, get_track_envelope_by_name
            
            resolved_track = await resolve_track(bridge, track)
            track_index = resolved_track.index
            
            # Map parameters to envelope types
            param_map = {
                'volume': 'Volume',
                'pan': 'Pan',
                'mute': 'Mute',
                'width': 'Width',
                'reverb mix': 'FX: ReaVerbate - Wet',
                'filter': 'FX: ReaEQ - Frequency'
            }
            
            envelope_name = param_map.get(parameter.lower(), parameter)
            
            # Get or create the automation envelope
            envelope_result = await get_track_envelope_by_name(track_index, envelope_name)
            
            # Create automation based on type
            current_pos = await bridge.call_lua("GetCursorPosition", [])
            current_time = current_pos.get('ret', 0.0) if current_pos.get('ok') else 0.0
            
            # Parse duration from details
            duration = 4.0  # Default 4 seconds
            if details:
                if 'bar' in details:
                    bars = float(details.split()[0])
                    # Get tempo directly from bridge
                    tempo_result = await bridge.call_lua("GetTempo", [])
                    tempo = tempo_result.get("ret", 120.0) if tempo_result.get("ok") else 120.0
                    # Assuming 4/4 time
                    duration = (bars * 4 * 60) / tempo
            
            # Create automation points in a single atomic batch call
            if automation_type == 'fade_in':
                pts = [{"time": current_time, "value": 0.0}, {"time": current_time + duration, "value": 1.0}]
                msg = f"Created fade in over {duration:.1f} seconds"
            elif automation_type == 'fade_out':
                pts = [{"time": current_time, "value": 1.0}, {"time": current_time + duration, "value": 0.0}]
                msg = f"Created fade out over {duration:.1f} seconds"
            elif automation_type == 'pan_sweep':
                pts = [{"time": current_time, "value": -1.0}, {"time": current_time + duration, "value": 1.0}]
                msg = f"Created pan sweep over {duration:.1f} seconds"
            elif automation_type == 'sweep_up':
                pts = [{"time": current_time, "value": 0.0}, {"time": current_time + duration, "value": 1.0}]
                msg = f"Created sweep up over {duration:.1f} seconds"
            elif automation_type == 'sweep_down':
                pts = [{"time": current_time, "value": 1.0}, {"time": current_time + duration, "value": 0.0}]
                msg = f"Created sweep down over {duration:.1f} seconds"
            else:
                pts = [{"time": current_time, "value": 1.0}]
                msg = f"Created {automation_type} automation"

            batch_res = await bridge.call_lua("InsertEnvelopePointsBatch", [track_index, envelope_name, pts, False])
            if not batch_res.get("ok"):
                return f"Failed to create automation: {batch_res.get('error', 'unknown')}"
            
            return f"{msg} on {parameter} for track {track_index + 1}"
            
        except Exception as e:
            return f"Failed to create automation: {str(e)}"
    
    # Item Copy/Paste Tools

    @mcp.tool()
    async def dsl_item_copy_paste(
        track: Union[str, int, Dict[str, Any]],
        src_start: float,
        src_end: float,
        dest_start: float,
        tolerance: Optional[float] = 0.1
    ) -> str:
        """
        Copy items from one position on a track and paste them at a new position.
        Use this to duplicate sections, fill bars, or extend loops.

        Args:
            track: Track name, number, or dict reference
            src_start: Start of source range in seconds
            src_end: End of source range in seconds (exclusive — items starting at or after this are not included)
            dest_start: Destination paste position in seconds
            tolerance: Position match tolerance in seconds (default 0.1)

        Examples:
            - "copy bars 1-8 of drums and paste at bar 9"
            - "duplicate the first 8 bars of bass to bar 17"
            - "repeat the verse section"
        """
        try:
            from .resolvers import resolve_track

            resolved_track = await resolve_track(bridge, track)
            track_index = resolved_track.index

            result = await bridge.call_lua("CopyItemsToPosition", [
                track_index, src_start, src_end, dest_start, tolerance
            ])

            if result.get("ok"):
                count = result.get("ret", 0)
                return f"Copied {count} item(s) from {src_start:.2f}s–{src_end:.2f}s to {dest_start:.2f}s on track {track_index + 1} ({resolved_track.name})"
            else:
                return f"Failed to copy items: {result.get('error', 'unknown error')}"

        except Exception as e:
            return f"Failed to copy/paste items: {str(e)}"

    # Count registered tools dynamically
    return len([t for t in mcp._tool_manager.list_tools() if t.name.startswith("dsl_")])