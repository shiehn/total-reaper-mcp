# Changelog

All notable changes to `total-reaper-mcp` are documented in this file.

## v0.2.0 — 2026-12-29

A major reliability, performance, and agentic-ergonomics release — developed and verified end-to-end live against **REAPER 7.86 (macOS arm64)**.

### Community Thank You & Fork Credits

Huge thanks to everyone starring, using, and building on `total-reaper-mcp` (93+ stars, 18 forks!). This release brings together previously merged PRs and great ideas from the community fork ecosystem:

- **Merged PR contributors:** `@fortunto2`, `@andyg5000-agent`, `@wildflowers315`, `@Glebuar`, `@sdill1973a`, and `@p3terp4N`.
- **Fork additions integrated in v0.2.0:**
  - **`@fortunto2`** (`b1bbce7`): `midi_note_stats` (register & Hz histogram before mixing), `midi_transpose_notes` (range-selective transposition with pooled-take hash deduplication & collision handling), and the in-REAPER Lua execution pattern.
  - **`@jtmack6`** (`80bac05`): Multi-token ranked FX search (`ListInstalledFX` upgraded with token matching, format/vendor parsing, and scoring) and `add_fx_by_search` (adds top match and surfaces runners-up).
  - **`@k0t0vich`** (`codex/reaper-reliability`) & **`@jakubklos77`** (`REDESIGN.md`): Live scratch-tab E2E test architecture, bridge reliability discipline, and `AGENTS.md` workflow guidelines.
  - **`@hrukalive`**: Tracking and bundling upstream fixes cleanly.

### 10 New High-Leverage Agentic Tools

All 10 tools live in the new `Agentic` category (included in `dsl`, `dsl-production`, `midi-production`, `mixing`, and `full` profiles):

- `get_project_snapshot(include_fx_params=False, include_midi_notes=False)` — Complete structured JSON snapshot of tempo, time signature, transport, cursor (seconds/bar/beat), time/loop selection, markers, regions, tracks, sends, FX, and items in **one IPC call**.
- `midi_write_notes(track, notes, start_bar=1, length_bars=4, clear_existing=False, item_index=None)` — Batch-write MIDI notes in musical beats using scientific pitch names (`"C4"`, `"F#3"`, `"Bb2"`) or MIDI ints in one atomic Undo block.
- `midi_read_notes(track=None, item_index=None)` — Read MIDI notes back across a track, item, or entire project with note names, beat offsets, durations, velocities, and pitch range summary.
- `midi_note_stats(track)` — Pitch range and histogram (with frequencies in Hz) for diagnosing register clashes/masking.
- `midi_transpose_notes(track, semitones, below_pitch=None, above_pitch=None, drop_doubled=True, dry_run=False)` — Range-selective MIDI transposition in one undoable step with pooled-take deduplication.
- `list_installed_fx(query="", fx_type="all", limit=50)` — Multi-token ranked search across installed VST/VST3/AU/CLAP/JSFX plugins with format and developer metadata.
- `add_fx_by_search(track, query, fx_type="all")` — Find and instantiate the top-matching plugin on a track and report runners-up.
- `inspect_track_fx(track, fx_index=0)` — Full single-call parameter dump (index, name, raw value, normalized 0..1, min/max, formatted string).
- `set_track_fx_params(track, fx_index, params, normalized=True)` — Batch-set FX parameters by index or name in one atomic call.
- `execute_lua(code, undo_label="MCP Lua Script")` — Sandboxed ReaScript Lua execution inside REAPER in one undoable tick (`os`, `io`, `package`, `require`, `dofile`, `loadfile`, and modal-dialog APIs are blocked; disable with `REAPER_MCP_ALLOW_LUA_EXEC=0`).

### Core Lua–Python Bridge v0.2.0 Overhaul

- **RFC-8259 recursive-descent JSON codec** (`lua/mcp_bridge.lua`): Properly parses commas/brackets/braces inside strings, `\uXXXX` Unicode & surrogate pairs, `null` slots in arrays (preserving `#args`), empty arrays `[]` (no longer `{}`), `NaN`/`Inf` → `null`, and control character escaping.
- **Validated live handle registry (`ptr_registry`)**: Serialized REAPER `userdata` handles (`MediaTrack*`, `MediaItem*`, `MediaItem_Take*`, `TrackEnvelope*`, `PCM_source*`, `AudioAccessor*`, `ReaProject*`) hydrate back into live pointers with `reaper.ValidatePtr2` staleness checks — unblocking 250+ pointer-based API tools (`TakeFX`, `TrackFX Extended`, `Automation`, `Routing & Sends`, `MIDI`, etc.).
- **Multi-return generic dispatch + smart index coercion**: Generic `reaper[fname]` fallback captures **all** return values (fixing `EnumProjects`, `ColorFromNative`, `TimeMap_GetTimeSigAtTime`, `TimeMap2_timeToBeats`, `GetSetProjectGrid`, etc.).
- **Atomic file IPC & multi-process safety**: Temp-file + rename writes on both Python and Lua sides, PID-partitioned request IDs, age-based stale file purge (>60s), adaptive 2ms/5ms/20ms polling, `contextvars` call tracing, and malformed-JSON error responses.
- **Hot-reload & quiet console**: Generation-counted heartbeat allows zero-click hot-reloading via `scripts/reload_bridge_in_reaper.lua` (`reload_requested=1`); per-request console spam is now gated behind `ExtState("mcp_bridge", "debug") == "1"`.
- **Removed 14 duplicate/shadowed `elseif` handlers** and fixed `GetProjectName`, `GetProjectPath`, `SetEditCurPos`, `CountProjectMarkers`, `EnumProjectMarkers`, `DeleteProjectMarker`, `GetTakeName`, `CopyItemsToPosition` (MIDI CC count + audio chunk cloning), `QuantizeItem` (real project-QN quantization), `TimeMap_GetTimeSigAtTime` (3-value signature without `retval`), `TrackFX_Get*`, `GetProjectNotes`/`SetProjectNotes`, and `GetProjectInfo`.

### Restored 72 `bridge_sync` Tools & Eliminated Modal Dialog Hangs

- Rewrote `server/tools/bridge_sync.py` with `wrap_sync_tool` (`asyncio.to_thread` + `asyncio.run_coroutine_threadsafe`), explicit argument builders (fixing reversed `Main_OnCommand` args), and proper multi-return unpacking.
- Rewrote `server/tools/advanced_midi_generation.py` as native `async def`.
- Eliminated blocking modal dialogs across `project.py` (`save_project`/`open_project`/`close_project`), `project_tabs.py` (fixed destructive `40859 + tab_index` bug), `rendering.py` (`41824` modal), `gui.py`, `file_io.py`, `action_management.py`, `time_tempo_extended.py`, `script_extensions.py` (fixed wrong `41824`), and `dsl_normalize`/`dsl_reverse` (skip MIDI/empty items so `40108`/`41051` never pop an alert dialog).

### DSL & Profile Fixes

- Fixed `dsl_track_create` (`CountTracks` instead of non-existent `GetTrackCount`), `dsl_track_delete_all`, `dsl_save` (preserves absolute paths while avoiding Save As modals), `dsl_quantize` (real QN quantization + flexible `items`/`target` track names), `dsl_create_bus` (fixed self-routing feedback bug!), `dsl_automate` (batch envelope points), `dsl_split`, `dsl_fade`, `dsl_marker`, `dsl_region`, `dsl_group_tracks`, `dsl_track_color`, `dsl_send`, `dsl_add_effect` (honest preset verification), and `_fuzzy_match_param` (1-call `InspectTrackFX` + audio parameter synonyms).
- Rewrote `resolve_track` to use a single `GetAllTracksInfo` call with conjunctive multi-criteria scoring and tie-breaker-only context boost (unmatched track names no longer silently hit `last_track`).
- Removed dead paywall/manual stubs (`dsl_generate`, `dsl_enhance`, `dsl_continue`, `dsl_automate_section`).
- Added deduplicating tool registration (`_DeduplicatingMCPProxy`) so earlier primary categories (`FX`, `Routing & Sends`, `Automation & Envelopes`) are never clobbered by extended modules, and fixed `routing_sends.py` category mapping (`-1` receives / `0` sends / `1` hardware outputs) and 5-arg `SetTrackUIVolume`/`SetTrackUIPan`.
- Fixed `groq-essential` tool count to **114** (≤ 128 tool cap) and added `Agentic` to `dsl` (54), `dsl-production` (92), `mixing` (158), `midi-production` (184), and `full` (747).

### Packaging, CLI, Repo Hygiene & Tests

- Cross-platform REAPER resource path detection (`darwin`, `win32`, `linux`).
- New CLI flags: `reaper-mcp --install-bridge` (safe: never overwrites custom `__startup.lua`) and `reaper-mcp --ping`.
- `pyproject.toml`: `requires-python = ">=3.10"`, removed unused `uvicorn`, added `[project.optional-dependencies] dev`, and bundled `lua/mcp_bridge.lua` + `scripts/startup/__startup.lua`.
- Fixed `server/websocket_client.py` signature and `await mcp.run_stdio_async()` in `server/app.py`.
- Removed dead/duplicate files, archived bridge copies, and misleading legacy docs; updated `scripts/*.sh`, `start_mcp_server.sh`, `run_tests.sh`, `README.md`, and added `AGENTS.md`.
- Overhauled `tests/conftest.py` with session-scoped scratch project tab isolation (`41929` + `ResetTestProject` + modal-proof teardown), persistent profile-keyed MCP subprocess pool, and new suites `tests/test_bridge_core_codecs.py` and `tests/test_e2e_agentic_workflow.py`.
