"""End-to-end agentic music production workflow test against live REAPER 7.86."""

import json
import pytest


async def _call(client, name, args=None):
    res = await client.call_tool(name, args or {})
    text = res.content[0].text if res.content else ""
    if getattr(res, "isError", False):
        raise AssertionError(f"Tool '{name}' returned MCP error: {text}")
    return text


@pytest.mark.asyncio
async def test_full_agentic_production_workflow(reaper_mcp_client, tmp_path):
    # 1. Discover installed Cockos FX
    fx_raw = await _call(reaper_mcp_client, "list_installed_fx", {"query": "Rea", "limit": 40})
    fx_data = json.loads(fx_raw)
    assert fx_data["ok"] is True
    names = " ".join(p["name"] for p in fx_data["plugins"])
    assert "ReaSynth" in names and "ReaEQ" in names

    # 2. Build tracks + reverb bus + color + folder grouping
    await _call(reaper_mcp_client, "dsl_track_create", {"name": "Kick", "role": "drums"})
    await _call(reaper_mcp_client, "dsl_track_create", {"name": "Sub Bass", "role": "bass"})
    await _call(reaper_mcp_client, "dsl_track_create", {"name": "Keys", "role": "keys"})
    await _call(reaper_mcp_client, "dsl_track_create", {"name": "Reverb Bus", "role": "fx"})

    await _call(reaper_mcp_client, "dsl_track_color", {"track": "Sub Bass", "color": "blue"})
    await _call(reaper_mcp_client, "dsl_send", {"from_track": "Keys", "to_track": "Reverb Bus", "amount": -6.0})
    await _call(reaper_mcp_client, "dsl_group_tracks", {"tracks": ["Kick", "Sub Bass"], "name": "Rhythm"})

    # 3. Verify unmatched track selector never silently hits last_track!
    bad = await reaper_mcp_client.call_tool("dsl_track_mute", {"track": "NoSuchTrackXYZ999", "muted": True})
    bad_text = bad.content[0].text if bad.content else ""
    assert getattr(bad, "isError", False) or "not found" in bad_text.lower() or "no tracks" in bad_text.lower()

    # 4. Add ReaSynth + ReaEQ + inspect & batch-set parameters
    await _call(reaper_mcp_client, "dsl_add_effect", {"track": "Sub Bass", "effect": "ReaSynth"})
    await _call(reaper_mcp_client, "dsl_add_effect", {"track": "Sub Bass", "effect": "ReaEQ"})
    await _call(reaper_mcp_client, "dsl_add_effect", {"track": "Reverb Bus", "effect": "ReaVerbate"})

    inspected = json.loads(await _call(reaper_mcp_client, "inspect_track_fx", {"track": "Sub Bass", "fx_index": 0}))
    assert inspected["ok"] is True
    assert "ReaSynth" in inspected["name"]
    assert inspected["num_params"] > 0

    param_res = json.loads(await _call(reaper_mcp_client, "set_track_fx_params", {
        "track": "Sub Bass",
        "fx_index": 0,
        "params": {"0": 0.4},
        "normalized": True,
    }))
    assert param_res["ok"] is True
    assert len(param_res["updated"]) == 1

    # 5. Write musical MIDI notes in beats (including an intentionally off-grid note)
    write_res = json.loads(await _call(reaper_mcp_client, "midi_write_notes", {
        "track": "Sub Bass",
        "start_bar": 1,
        "length_bars": 2,
        "notes": [
            {"pitch": "C2", "start_beat": 0.0, "duration_beats": 1.0, "velocity": 110},
            {"pitch": "Eb2", "start_beat": 1.08, "duration_beats": 0.5, "velocity": 95},  # slightly late!
            {"pitch": "G2", "start_beat": 2.0, "duration_beats": 1.0, "velocity": 100},
        ],
    }))
    assert write_res["inserted"] == 3

    read_before = json.loads(await _call(reaper_mcp_client, "midi_read_notes", {"track": "Sub Bass"}))
    assert read_before["count"] == 3
    late_note_before = [n for n in read_before["notes"] if n["pitch"] == 39][0]
    assert abs(late_note_before["start_beat"] - 1.08) < 0.02

    # 6. Quantize with REAL QuantizeItem and verify the off-grid note moved to beat 1.0!
    q_res = await _call(reaper_mcp_client, "dsl_quantize", {"target": "Sub Bass", "grid": "1/16", "strength": 1.0})
    assert "Quantized" in q_res
    read_after = json.loads(await _call(reaper_mcp_client, "midi_read_notes", {"track": "Sub Bass"}))
    late_note_after = [n for n in read_after["notes"] if n["pitch"] == 39][0]
    assert abs(late_note_after["start_beat"] - 1.0) < 0.01, f"Expected note quantized to 1.0, got {late_note_after['start_beat']}"

    # 7. Fork-inspired agentic tools: ranked add_fx_by_search, midi_note_stats & midi_transpose_notes
    fx_search_res = json.loads(await _call(reaper_mcp_client, "add_fx_by_search", {
        "track": "Keys",
        "query": "ReaComp",
        "fx_type": "effect",
    }))
    assert fx_search_res["ok"] is True
    assert "ReaComp" in fx_search_res["added"]

    stats = json.loads(await _call(reaper_mcp_client, "midi_note_stats", {"track": "Sub Bass"}))
    assert stats["notes"] == 3
    assert stats["lowest"] == "C2"
    assert stats["highest"] == "G2"
    assert len(stats["histogram"]) == 3

    trans_res = json.loads(await _call(reaper_mcp_client, "midi_transpose_notes", {
        "track": "Sub Bass",
        "semitones": 12,
        "below_pitch": 40,
    }))
    assert trans_res["moved"] == 2  # C2 (36) -> C3 (48), Eb2 (39) -> Eb3 (51); G2 (43) untouched
    assert trans_res["dropped"] == 0
    stats_after = json.loads(await _call(reaper_mcp_client, "midi_note_stats", {"track": "Sub Bass"}))
    assert stats_after["lowest"] == "G2"
    assert stats_after["highest"] == "D#3"  # Eb3 / MIDI 51

    # 8. Markers, regions, and volume automation sweep
    await _call(reaper_mcp_client, "dsl_marker", {"action": "add", "name": "Intro", "position": 0.0})
    await _call(reaper_mcp_client, "dsl_region", {"action": "create", "name": "Loop", "start": 0.0, "end": 4.0})
    go_res = await _call(reaper_mcp_client, "dsl_marker", {"action": "go_to", "name": "Intro"})
    assert "Intro" in go_res
    auto_res = await _call(reaper_mcp_client, "dsl_automate", {
        "track": "Keys",
        "parameter": "volume",
        "automation_type": "fade_in",
        "details": "2 bars",
    })
    assert "fade in" in auto_res.lower()

    # 8. Sandboxed execute_lua: allowed computation works, unsafe APIs blocked!
    lua_val = json.loads(await _call(reaper_mcp_client, "execute_lua", {
        "code": "return {tracks = reaper.CountTracks(0), tempo = reaper.Master_GetTempo()}",
    }))
    assert lua_val["tracks"] == 5  # Rhythm folder + Kick + Sub Bass + Keys + Reverb Bus
    assert abs(lua_val["tempo"] - 120.0) < 0.01

    for bad_code in (
        "return os.execute('echo nope')",
        "return io.open('/etc/passwd')",
        "return reaper.ShowMessageBox('hi', 'title', 0)",
    ):
        err_res = await reaper_mcp_client.call_tool("execute_lua", {"code": bad_code})
        assert getattr(err_res, "isError", False), f"Expected sandbox to block: {bad_code}"

    # 9. Save non-modally to tmp_path and verify full project snapshot
    out_rpp = tmp_path / "e2e_demo.rpp"
    save_res = await _call(reaper_mcp_client, "dsl_save", {"name": str(out_rpp)})
    assert "saved project" in save_res.lower()
    assert out_rpp.is_file()

    snap = json.loads(await _call(reaper_mcp_client, "get_project_snapshot", {"include_midi_notes": True}))
    assert snap["track_count"] == 5
    assert snap["time_signature"] == {"numerator": 4, "denominator": 4}
    assert len(snap["markers"]) == 1 and snap["markers"][0]["name"] == "Intro"
    assert len(snap["regions"]) == 1 and snap["regions"][0]["name"] == "Loop"
    sub_bass = [t for t in snap["tracks"] if t["name"] == "Sub Bass"][0]
    assert sub_bass["role"] == "bass"
    assert len(sub_bass["fx"]) == 2
    assert sub_bass["items"][0]["note_count"] == 3
