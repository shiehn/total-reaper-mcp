"""
Rendering & Freezing Tools for REAPER MCP

This module contains tools for rendering and freezing operations.
"""

from typing import Optional
from ..bridge import bridge


# ============================================================================
# Rendering Operations (2 tools)
# ============================================================================

async def render_project(bounds: str = "entire_project", filename: Optional[str] = None, 
                        add_to_project: bool = False, close_when_done: bool = True) -> str:
    """Configure render settings and render non-interactively (never opens a blocking modal dialog)."""
    import os
    bounds_map = {
        "custom": 0,
        "entire_project": 1,
        "time_selection": 2,
        "project_regions": 3,
        "selected_items": 4,
    }
    bounds_flag = bounds_map.get(bounds, 1)
    if filename:
        out_dir = os.path.dirname(filename)
        base = os.path.splitext(os.path.basename(filename))[0]
        if out_dir:
            os.makedirs(out_dir, exist_ok=True)
            await bridge.call_lua("GetSetProjectInfo_String", [0, "RENDER_FILE", out_dir, True])
        if base:
            await bridge.call_lua("GetSetProjectInfo_String", [0, "RENDER_PATTERN", base, True])
    await bridge.call_lua("GetSetProjectInfo", [0, "RENDER_BOUNDSFLAG", bounds_flag, True])
    await bridge.call_lua("GetSetProjectInfo", [0, "RENDER_ADDTOPROJ", 1 if add_to_project else 0, True])
    # 42230 = File: Render project, using the most recent render settings, auto-close dialog
    # Avoid calling 41824 (interactive modal dialog) which blocks the single-threaded Lua bridge.
    if filename:
        result = await bridge.call_lua("Main_OnCommand", [42230, 0])
        if result.get("ok"):
            return f"Rendered {bounds.replace('_', ' ')} to {filename}"
        raise Exception(f"Failed to render project: {result.get('error', 'Unknown error')}")
    return f"Configured render bounds for '{bounds.replace('_', ' ')}'. Pass an explicit filename to render non-interactively without a modal dialog."


async def bounce_tracks(add_to_project: bool = True) -> str:
    """Bounce selected tracks to new track"""
    # Bounce selected tracks (action 40914)
    result = await bridge.call_lua("Main_OnCommand", [40914, 0])
    
    if result.get("ok"):
        return "Bounced selected tracks" + (" to new track" if add_to_project else "")
    else:
        raise Exception(f"Failed to bounce tracks: {result.get('error', 'Unknown error')}")


async def render_time_selection(add_to_project: bool = True) -> str:
    """Render time selection to new track or file"""
    if add_to_project:
        # Render to new track (action 42006)
        result = await bridge.call_lua("Main_OnCommand", [42006, 0])
        
        if result.get("ok"):
            return "Rendered time selection to new track"
        else:
            raise Exception(f"Failed to render time selection: {result.get('error', 'Unknown error')}")
    else:
        return "Render time selection to file requires an explicit filename via render_project(bounds='time_selection', filename=...) to avoid blocking modal dialogs"


async def apply_fx_to_items(track_index: int) -> str:
    """Apply track FX to items destructively"""
    # Get track
    track_result = await bridge.call_lua("GetTrack", [0, track_index])
    if not track_result.get("ok") or not track_result.get("ret"):
        raise Exception(f"Track {track_index} not found")
    
    # Unselect all tracks first
    await bridge.call_lua("Main_OnCommand", [40297, 0])  # Track: Unselect all tracks
    
    # Select only this track
    await bridge.call_lua("SetTrackSelected", [track_index, True])
    
    # Apply track FX to items as new take (action 40209)
    result = await bridge.call_lua("Main_OnCommand", [40209, 0])
    
    if result.get("ok"):
        return f"Applied FX to items on track {track_index}"
    else:
        raise Exception("Failed to apply FX to items")


# ============================================================================
# Freezing Operations (3 tools)
# ============================================================================

async def is_track_frozen(track_index: int) -> str:
    """Check if a track is frozen (checks REAPER freeze state chunk)."""
    res = await bridge.call_lua("GetTrackStateChunk", [track_index, "", False])
    if res.get("ok"):
        ret = res.get("ret")
        chunk = ret[1] if isinstance(ret, list) and len(ret) >= 2 else (ret or "")
        is_frozen = isinstance(chunk, str) and ("\n<FREEZE " in chunk or chunk.startswith("<FREEZE "))
        return f"Track frozen: {is_frozen}"
    raise Exception(f"Failed to check freeze state: {res.get('error', 'Unknown error')}")


async def freeze_track(track_index: int) -> str:
    """Freeze a track"""
    # Get track to verify it exists
    track_result = await bridge.call_lua("GetTrack", [0, track_index])
    if not track_result.get("ok") or not track_result.get("ret"):
        raise Exception(f"Track {track_index} not found")
    
    # Unselect all tracks first
    unselect_result = await bridge.call_lua("Main_OnCommand", [40297, 0])  # Track: Unselect all tracks
    if not unselect_result.get("ok"):
        raise Exception("Failed to unselect tracks")
    
    # Select only this track
    select_result = await bridge.call_lua("SetTrackSelected", [track_index, True])
    if not select_result.get("ok"):
        raise Exception(f"Failed to select track {track_index}")
    
    # Freeze track to stereo
    result = await bridge.call_lua("Main_OnCommand", [41223, 0])  # Track: Freeze to stereo
    
    if result and result.get("ok"):
        # Wait a moment for the freeze to complete
        import asyncio
        await asyncio.sleep(0.5)
        return f"Froze track {track_index}"
    else:
        error_msg = result.get("error", "Unknown error") if result else "No response"
        raise Exception(f"Failed to freeze track: {error_msg}")


async def unfreeze_track(track_index: int) -> str:
    """Unfreeze a track"""
    # Get track
    track_result = await bridge.call_lua("GetTrack", [0, track_index])
    if not track_result.get("ok") or not track_result.get("ret"):
        raise Exception(f"Track {track_index} not found")
    
    # Unselect all tracks first
    await bridge.call_lua("Main_OnCommand", [40297, 0])  # Track: Unselect all tracks
    
    # Select only this track
    await bridge.call_lua("SetTrackSelected", [track_index, True])
    
    # Unfreeze track
    result = await bridge.call_lua("Main_OnCommand", [41644, 0])  # Track: Unfreeze
    
    if result.get("ok"):
        return f"Unfroze track {track_index}"
    else:
        raise Exception("Failed to unfreeze track")


# ============================================================================
# Advanced Rendering Features (planned for future expansion)
# ============================================================================

# Future functions could include:
# - render_stems() - Render stems/multichannel
# - render_selected_tracks() - Render selected tracks as stems
# - apply_fx_to_items() - Apply track FX to items destructively
# - glue_items() - Glue selected items
# - normalize_items() - Normalize selected items
# - consolidate_tracks() - Consolidate selected tracks
# - freeze_to_multichannel() - Freeze track to multichannel
# - freeze_to_mono() - Freeze track to mono
# - get_render_queue_count() - Get number of items in render queue
# - add_to_render_queue() - Add project to render queue
# - start_render_queue() - Start rendering queue
# - get_render_progress() - Get current render progress
# - cancel_render() - Cancel current render operation


# ============================================================================
# Registration Function
# ============================================================================

def register_rendering_tools(mcp) -> int:
    """Register all rendering and freezing tools with the MCP instance"""
    tools = [
        # Rendering Operations
        (render_project, "Export your finished song. Use when users want to create MP3, WAV, or final audio files"),
        (bounce_tracks, "Combine multiple tracks into one. Use for merging, consolidating, or creating stems"),
        (render_time_selection, "Render time selection to new track or file"),
        (apply_fx_to_items, "Apply track FX to items destructively"),
        
        # Freezing Operations
        (is_track_frozen, "Check if a track is frozen"),
        (freeze_track, "Save computer resources. Use when users mention CPU issues, computer struggling, or need to reduce processing load"),
        (unfreeze_track, "Unfreeze a track"),
    ]
    
    # Register each tool
    for func, desc in tools:
        decorated = mcp.tool()(func)
    
    return len(tools)