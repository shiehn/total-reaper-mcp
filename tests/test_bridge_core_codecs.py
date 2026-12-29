"""Core Lua bridge codec, handle registry, multi-return, and single-instance tests."""

import shutil
import subprocess

import pytest

from server.bridge import bridge


def test_lua_single_instance_and_hot_reload():
    """Offline Lua unit test for single-instance guard and hot-reload generation bump."""
    if not shutil.which("lua"):
        pytest.skip("lua interpreter not installed")
    res = subprocess.run(
        ["lua", "tests/lua/bridge_single_instance.lua"],
        capture_output=True,
        text=True,
        check=False,
    )
    assert res.returncode == 0, f"stdout={res.stdout}\nstderr={res.stderr}"
    assert "PASS: duplicate refused" in res.stdout
    assert "PASS: hot-reload bumped generation" in res.stdout


@pytest.mark.asyncio
async def test_bridge_ping(_reaper_scratch_tab):
    res = await bridge.call_lua("__bridge_ping", [])
    assert res["ok"] is True
    assert res["version"] == "0.2.0"
    assert "7." in res["reaper_version"] or "6." in res["reaper_version"]


@pytest.mark.asyncio
async def test_json_codec_edge_cases(_reaper_scratch_tab):
    """Commas, brackets, braces, quotes, Unicode, newlines, null holes, empty arrays, NaN/Inf."""
    await bridge.call_lua("ResetTestProject", [])
    await bridge.call_lua("InsertTrackAtIndex", [0, True])

    tricky_name = 'Drums, [Lead] {v2} "Live" Café'
    res = await bridge.call_lua("SetTrackName", [0, tricky_name])
    assert res["ok"] is True
    got = await bridge.call_lua("GetTrackName", [0])
    assert got["ok"] is True
    assert got["ret"] == tricky_name

    # Empty array [] must decode in Python as list, NOT dict
    snap = await bridge.call_lua("GetProjectSnapshot", [False, False])
    assert snap["ok"] is True
    assert isinstance(snap["snapshot"]["markers"], list)
    assert isinstance(snap["snapshot"]["regions"], list)
    assert isinstance(snap["snapshot"]["tracks"][0]["fx"], list)
    assert isinstance(snap["snapshot"]["tracks"][0]["items"], list)

    # -inf from SLIDER2DB(0) must emit valid JSON null instead of bare -inf
    inf_res = await bridge.call_lua("SLIDER2DB", [0])
    assert inf_res["ok"] is True
    assert inf_res["ret"] is None or isinstance(inf_res["ret"], (int, float))

    # Null hole in args array must preserve trailing arguments
    null_res = await bridge.call_lua(
        "ExecuteLua",
        ["return {a = true, b = 'ok', c = json_array({})}", "null test"],
    )
    assert null_res["ok"] is True
    assert null_res["ret"]["a"] is True
    assert null_res["ret"]["b"] == "ok"
    assert null_res["ret"]["c"] == []

    # Newlines & tabs round-trip safely
    multiline = "line1\nline2\tindented\\backslash"
    await bridge.call_lua("SetProjectNotes", [0, multiline])
    notes = await bridge.call_lua("GetProjectNotes", [0])
    assert notes["ok"] is True
    assert notes["ret"] == multiline


@pytest.mark.asyncio
async def test_pointer_registry_hydration_and_stale_rejection(_reaper_scratch_tab):
    """Live userdata handles hydrate across IPC calls and fail safely after deletion."""
    await bridge.call_lua("ResetTestProject", [])
    await bridge.call_lua("InsertTrackAtIndex", [0, True])

    tr_res = await bridge.call_lua("GetTrack", [0, 0])
    assert tr_res["ok"] is True
    tr_ptr = tr_res["ret"]
    assert isinstance(tr_ptr, dict) and "__ptr" in tr_ptr

    # Reuse the hydrated MediaTrack* pointer in a subsequent call
    vol_res = await bridge.call_lua("GetMediaTrackInfo_Value", [tr_ptr, "D_VOL"])
    assert vol_res["ok"] is True
    assert abs(vol_res["ret"] - 1.0) < 1e-6

    # Delete track -> pointer must now be rejected cleanly via ValidatePtr2
    del_res = await bridge.call_lua("DeleteTrackByIndex", [0])
    assert del_res["ok"] is True
    stale_res = await bridge.call_lua("GetMediaTrackInfo_Value", [tr_ptr, "D_VOL"])
    assert stale_res["ok"] is False
    assert "stale" in stale_res.get("error", "").lower() or "expired" in stale_res.get("error", "").lower()


@pytest.mark.asyncio
async def test_generic_multireturn_capture(_reaper_scratch_tab):
    """Generic reaper[fname] fallback preserves all return values (not just #1)."""
    # TimeMap_GetTimeSigAtTime(0, 0) -> [4, 4, 120.0]
    ts = await bridge.call_lua("TimeMap_GetTimeSigAtTime", [0, 0.0])
    assert ts["ok"] is True
    assert isinstance(ts["ret"], list) and len(ts["ret"]) >= 3
    assert ts["ret"][0] == 4 and ts["ret"][1] == 4 and abs(ts["ret"][2] - 120.0) < 0.01

    # EnumProjects(-1, "") -> [ReaProject*, projfn]
    ep = await bridge.call_lua("EnumProjects", [-1, ""])
    assert ep["ok"] is True
    assert isinstance(ep["ret"], list) and len(ep["ret"]) == 2
    assert isinstance(ep["ret"][0], dict) and "__ptr" in ep["ret"][0]

    # ColorToNative + ColorFromNative round-trip -> [r, g, b]
    native = await bridge.call_lua("ColorToNative", [12, 180, 240])
    assert native["ok"] is True
    rgb = await bridge.call_lua("ColorFromNative", [native["ret"]])
    assert rgb["ok"] is True
    assert rgb["ret"] == [12, 180, 240]
