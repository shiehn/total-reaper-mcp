"""Synchronous bridge wrapper for legacy sync tool modules.

Runs sync tool functions in a worker thread via ``wrap_sync_tool`` and marshals
``bridge.call_lua`` calls back onto FastMCP's running asyncio event loop via
``asyncio.run_coroutine_threadsafe``.
"""

import asyncio
from functools import wraps
from typing import Any, Callable, Dict, List, Optional
from ..bridge import bridge


def _build_args(action: str, req: Dict[str, Any]) -> List[Any]:
    """Map request dict keys into positional ReaScript Lua arguments."""
    if action == "Main_OnCommand":
        return [req.get("command", 0), req.get("project", req.get("flag", 0))]
    if action == "CountTracks":
        return [req.get("proj", req.get("project", 0))]
    if action == "GetTrack":
        return [req.get("proj", req.get("project", 0)), req.get("trackidx", req.get("index", 0))]
    if action == "InsertTrackAtIndex":
        return [req.get("idx", req.get("index", 0)), req.get("wantDefaults", True)]
    if action == "CreateTrackSend":
        return [req.get("tr", req.get("track")), req.get("desttrInOptional", req.get("desttr"))]
    if action == "GetTrackNumSends":
        return [req.get("tr", req.get("track")), req.get("category", 0)]
    if action == "GetTrackSendInfo_Value":
        return [
            req.get("tr", req.get("track")),
            req.get("category", 0),
            req.get("sendidx", req.get("idx", 0)),
            req.get("parmname", ""),
        ]
    if action == "SetTrackSendInfo_Value":
        return [
            req.get("tr", req.get("track")),
            req.get("category", 0),
            req.get("sendidx", req.get("idx", 0)),
            req.get("parmname", ""),
            req.get("newvalue", req.get("value", 0.0)),
        ]
    if action == "GetMediaTrackInfo_Value":
        return [req.get("tr", req.get("track")), req.get("parmname", "")]
    if action == "SetMediaTrackInfo_Value":
        return [req.get("tr", req.get("track")), req.get("parmname", ""), req.get("newvalue", req.get("value", 0.0))]
    if action == "GetSetMediaTrackInfo_String":
        return [
            req.get("tr", req.get("track")),
            req.get("parmname", ""),
            req.get("stringNeedBig", req.get("str", "")),
            req.get("setnewvalue", req.get("is_set", False)),
        ]
    if action == "TrackFX_AddByName":
        return [
            req.get("track", req.get("tr")),
            req.get("fxname", ""),
            req.get("recFX", False),
            req.get("instantiate", -1),
        ]
    if action == "TrackFX_SetParam":
        return [
            req.get("track", req.get("tr")),
            req.get("fx", req.get("fxidx", 0)),
            req.get("param", req.get("paramidx", 0)),
            req.get("val", req.get("value", 0.0)),
        ]
    if action == "CountTrackMediaItems":
        return [req.get("track", req.get("tr"))]
    if action == "GetTrackMediaItem":
        return [req.get("track", req.get("tr")), req.get("itemidx", req.get("idx", 0))]
    if action == "CountSelectedMediaItems":
        return [req.get("proj", req.get("project", 0))]
    if action == "GetSelectedMediaItem":
        return [req.get("proj", req.get("project", 0)), req.get("selitem", req.get("idx", 0))]
    if action == "GetMediaItemInfo_Value":
        return [req.get("item"), req.get("parmname", "")]
    if action == "SetMediaItemInfo_Value":
        return [req.get("item"), req.get("parmname", ""), req.get("newvalue", req.get("value", 0.0))]
    if action == "GetActiveTake":
        return [req.get("item")]
    if action == "TakeIsMIDI":
        return [req.get("take")]
    if action == "GetMediaItemTakeInfo_Value":
        return [req.get("take"), req.get("parmname", "")]
    if action == "SetMediaItemTakeInfo_Value":
        return [req.get("take"), req.get("parmname", ""), req.get("newvalue", req.get("value", 0.0))]
    if action == "CreateNewMIDIItemInProj":
        return [
            req.get("track", req.get("tr")),
            req.get("starttime", 0.0),
            req.get("endtime", 4.0),
            req.get("qnInOptional", False),
        ]
    if action == "MIDI_InsertNote":
        return [
            req.get("take"),
            req.get("selected", False),
            req.get("muted", False),
            req.get("startppqpos", 0.0),
            req.get("endppqpos", 480.0),
            req.get("chan", 0),
            req.get("pitch", 60),
            req.get("vel", 100),
            req.get("noSortInOptional", req.get("noSortIn", False)),
        ]
    if action == "SplitMediaItem":
        return [req.get("item"), req.get("position", 0.0)]
    if action == "GetSet_LoopTimeRange":
        return [
            req.get("isSet", False),
            req.get("isLoop", True),
            req.get("startOut", 0.0),
            req.get("endOut", 0.0),
            req.get("allowautoseek", False),
        ]
    if action == "GetSetProjectGrid":
        return [
            req.get("project", req.get("proj", 0)),
            req.get("set", req.get("is_set", False)),
            req.get("division", 0.25),
            req.get("swingmode", 0),
            req.get("swingamt", 0.0),
        ]
    if action == "GetSetProjectInfo":
        return [
            req.get("project", req.get("proj", 0)),
            req.get("desc", ""),
            req.get("value", 0.0),
            req.get("is_set", False),
        ]
    if action == "GetSetProjectInfo_String":
        return [
            req.get("project", req.get("proj", 0)),
            req.get("desc", ""),
            req.get("valuestrNeedBig", req.get("str", req.get("value", ""))),
            req.get("is_set", req.get("setnewvalue", False)),
        ]
    if action == "GetSetRepeat":
        return [req.get("val", -1)]
    if action == "SetCurrentBPM":
        return [req.get("proj", req.get("project", 0)), req.get("bpm", 120.0), req.get("wantUndo", True)]
    if action == "SetTempoTimeSigMarker":
        return [
            req.get("proj", req.get("project", 0)),
            req.get("ptidx", -1),
            req.get("timepos", -1.0),
            req.get("measurepos", -1),
            req.get("beatpos", -1.0),
            req.get("bpm", 120.0),
            req.get("timesig_num", 0),
            req.get("timesig_denom", 0),
            req.get("lineartempo", False),
        ]
    if action == "CountTempoTimeSigMarkers":
        return [req.get("proj", req.get("project", 0))]
    if action == "DeleteTempoTimeSigMarker":
        return [req.get("proj", req.get("project", 0)), req.get("markeridx", 0)]
    if action == "TimeMap2_timeToBeats":
        return [req.get("proj", req.get("project", 0)), req.get("tpos", req.get("time", 0.0))]
    if action == "TimeMap2_beatsToTime":
        return [
            req.get("proj", req.get("project", 0)),
            req.get("tpos", req.get("beats", 0.0)),
            req.get("measuresInOptional", req.get("measures", None)),
        ]
    if action == "TimeMap_GetTimeSigAtTime":
        return [req.get("proj", req.get("project", 0)), req.get("time", 0.0)]
    if action == "SnapToGrid":
        return [req.get("proj", req.get("project", 0)), req.get("time_pos", req.get("time", 0.0))]
    if action == "format_timestr":
        return [req.get("tpos", req.get("time", 0.0)), req.get("buf", "")]
    if action == "parse_timestr":
        return [req.get("buf", "")]
    if action in ("Master_GetTempo", "GetPlayState", "GetPlayPosition", "GetPlayPosition2"):
        return []

    # Fallback: preserve insertion order excluding "action"
    return [v for k, v in req.items() if k != "action"]


def _unpack_response(action: str, result: Any) -> Dict[str, Any]:
    """Normalize a Lua bridge response dict into the shape sync tools expect."""
    if not isinstance(result, dict):
        return {"result": False, "error": f"Unexpected bridge response: {result!r}"}

    ok = bool(result.get("ok", False))
    response: Dict[str, Any] = dict(result)
    response["result"] = ok
    ret = result.get("ret")

    if action == "GetSet_LoopTimeRange" and isinstance(ret, list) and len(ret) >= 2:
        response["startOut"] = ret[0]
        response["endOut"] = ret[1]
    elif action == "GetSetProjectGrid" and isinstance(ret, list):
        if len(ret) >= 2:
            response["divisionOut"] = ret[1]
            response["division"] = ret[1]
        if len(ret) >= 3:
            response["swingmodeOut"] = ret[2]
            response["swingmode"] = ret[2]
        if len(ret) >= 4:
            response["swingamtOut"] = ret[3]
            response["swingamt"] = ret[3]
    elif action == "TimeMap2_timeToBeats" and isinstance(ret, list):
        if len(ret) >= 1:
            response["beats"] = ret[0]
        if len(ret) >= 2:
            response["measures"] = ret[1]
        if len(ret) >= 3:
            response["cml"] = ret[2]
        if len(ret) >= 4:
            response["fullbeats"] = ret[3]
        if len(ret) >= 5:
            response["cdenom"] = ret[4]
    elif action == "TimeMap_GetTimeSigAtTime" and isinstance(ret, list):
        if len(ret) >= 1:
            response["timesig_num"] = ret[0]
        if len(ret) >= 2:
            response["timesig_denom"] = ret[1]
        if len(ret) >= 3:
            response["tempo"] = ret[2]
    elif action == "GetTrack" or action == "GetMediaItem_Track":
        response["track"] = ret
    elif action in ("GetTrackMediaItem", "GetSelectedMediaItem", "CreateNewMIDIItemInProj", "SplitMediaItem"):
        response["item"] = ret
    elif action == "GetActiveTake":
        response["take"] = ret
    elif action in ("CountTracks", "CountTrackMediaItems", "CountSelectedMediaItems", "CountTempoTimeSigMarkers", "GetTrackNumSends"):
        response["count"] = ret if isinstance(ret, (int, float)) else 0
    elif action == "TrackFX_AddByName":
        response["fx_idx"] = ret
        response["ret"] = ret
    elif action == "CreateTrackSend":
        response["send_idx"] = ret
    elif action == "GetSetMediaTrackInfo_String" and isinstance(ret, list) and len(ret) >= 2:
        response["stringNeedBig"] = ret[1]
        response["value"] = ret[1]
    elif action == "GetSetProjectInfo_String" and ret is not None:
        response["valuestrNeedBig"] = ret
        response["value"] = ret
    elif action in ("Master_GetTempo", "GetPlayState", "GetPlayPosition", "GetPlayPosition2",
                    "GetMediaTrackInfo_Value", "GetMediaItemInfo_Value", "GetMediaItemTakeInfo_Value",
                    "GetTrackSendInfo_Value", "GetSetProjectInfo", "GetSetRepeat", "SnapToGrid",
                    "TimeMap2_beatsToTime", "format_timestr", "parse_timestr", "TakeIsMIDI"):
        response["value"] = ret

    return response


class ReaperBridge:
    """Thread-safe synchronous facade over the async ``server.bridge.bridge``."""

    _main_loop: Optional[asyncio.AbstractEventLoop] = None

    @classmethod
    def set_main_loop(cls, loop: asyncio.AbstractEventLoop) -> None:
        cls._main_loop = loop

    @classmethod
    def send_request(cls, request: Dict[str, Any]) -> Dict[str, Any]:
        action = request.get("action", "")
        args = _build_args(action, request)

        try:
            if cls._main_loop is not None and cls._main_loop.is_running():
                fut = asyncio.run_coroutine_threadsafe(
                    bridge.call_lua(action, args),
                    cls._main_loop,
                )
                result = fut.result(timeout=20.0)
            else:
                try:
                    asyncio.get_running_loop()
                except RuntimeError:
                    result = asyncio.run(bridge.call_lua(action, args))
                else:
                    return {
                        "result": False,
                        "error": "ReaperBridge.send_request called directly on running event loop; use wrap_sync_tool()",
                    }
            return _unpack_response(action, result)
        except Exception as e:
            return {"result": False, "error": str(e)}


def wrap_sync_tool(func: Callable[..., Any]) -> Callable[..., Any]:
    """Wrap a synchronous tool function so FastMCP runs it safely in a worker thread."""
    @wraps(func)
    async def wrapper(**kwargs: Any) -> Any:
        ReaperBridge.set_main_loop(asyncio.get_running_loop())
        return await asyncio.to_thread(func, **kwargs)
    return wrapper
