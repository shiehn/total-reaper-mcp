# AGENTS.md — Guide for AI Coding & Music Agents Using `total-reaper-mcp`

Guidelines for Claude Code, Codex, Antigravity, Cursor, and other MCP clients driving REAPER through this server.

## Recommended Workflow

1. **Inspect once with `get_project_snapshot()`** before mutating tracks, items, FX, or tempo. It returns tempo, time signature, cursor (seconds/bars/beats), markers, regions, track tree (with GUIDs, folder depth, dB volume, pan, sends, FX), and item MIDI note counts in **one IPC call**.
2. **Compose & inspect MIDI in musical time** instead of raw PPQ/seconds loops:
   - `midi_write_notes(track, notes, start_bar=1, length_bars=4)` accepts scientific pitch names (`"C4"`, `"F#3"`, `"Bb2"`) or MIDI ints and beat offsets.
   - `midi_read_notes(track)` reads notes back in beats with pitch range summaries.
   - `midi_note_stats(track)` returns pitch histogram + frequencies in Hz to catch register clashes/masking before mixing.
   - `midi_transpose_notes(track, semitones, below_pitch=..., above_pitch=...)` transposes a pitch range in one undoable step with pooled-take deduplication.
   - `dsl_quantize(items=..., grid="1/16", strength=1.0)` performs real project-QN quantization.
3. **Discover, add, inspect, and tweak FX in minimal calls**:
   - `list_installed_fx(query="...", fx_type="instrument"|"effect"|"all")` performs ranked multi-token search across installed VST/VST3/AU/CLAP/JSFX plugins.
   - `add_fx_by_search(track, query="ReaComp")` inserts the top match and returns runners-up.
   - `inspect_track_fx(track, fx_index)` returns every parameter (index, name, raw, normalized, formatted string) in one call.
   - `set_track_fx_params(track, fx_index, params={"Wet": 0.35})` sets multiple parameters atomically.
4. **Use `execute_lua(code, undo_label)`** for custom multi-step ReaScript logic inside REAPER in one Undo block. `os`, `io`, `package`, `require`, `dofile`, `loadfile`, and modal-dialog functions are blocked by the sandbox.
5. **Load extra tool categories on demand** via `list_capabilities()` and `enable_capability(category)`.

## Safety Rules

- **Never trigger modal dialogs** — they block REAPER's single-threaded `reaper.defer()` loop. Always use non-modal `dsl_save(name=...)` / `save_project(filename=...)` and `render_project(filename=...)`.
- **Track indices are 0-based** (`-1` = master track in low-level calls). Re-check `get_project_snapshot()` after inserting/deleting tracks or folders.
- **Avoid mutating user project tabs during automated tests** — `tests/conftest.py` opens a dedicated scratch tab (`41929`) and resets it via `ResetTestProject`.
