# REAPER MCP Server (`total-reaper-mcp`)

An MCP (Model Context Protocol) server that gives AI agents direct, reliable control over [REAPER DAW](https://www.reaper.fm/) through a unified Lua–Python file bridge.

![REAPER MCP Server](assets/repo-readme-image.png)

## Requirements

- [REAPER](https://www.reaper.fm/) 6.83+ (tested live on REAPER 7.86, macOS arm64; cross-platform support for macOS, Windows, and Linux)
- Python 3.10+
- `mcp>=1.1.2,<2` (installed automatically)

## Architecture

- **Lua Bridge (`lua/mcp_bridge.lua`)**: Single self-contained script running inside REAPER via `reaper.defer()`. Features:
  - Hot-reload + single-instance guard via ExtState heartbeat & generation counter
  - RFC-8259 recursive-descent JSON codec (handles commas/brackets/braces, `\uXXXX` Unicode, `null` in arrays, empty arrays `[]`, `NaN`/`Inf`, and control characters)
  - Atomic temp-file + rename IPC writes (no partial reads or dropped requests)
  - Bounded `ptr_registry` with `reaper.ValidatePtr2` handle validation across calls
  - Multi-return capture & smart index coercion on generic `reaper.*` API calls
  - Single-call agentic batch operations (`GetProjectSnapshot`, `WriteMIDINotesBatch`, `ReadMIDINotesBatch`, `ListInstalledFX`, `InspectTrackFX`, `SetTrackFXParams`, `InsertEnvelopePointsBatch`, `ExecuteLua` sandbox)
- **Python MCP Server (`server/app.py`)**: Exposes curated tool profiles, deduplicates overlapping tool registrations, supports dynamic capability loading (`list_capabilities` / `enable_capability`), and uses cross-platform REAPER resource directory detection.

## Quick Start

### 1. Install the package

```bash
uv venv --python 3.12 .venv
source .venv/bin/activate
uv pip install -e ".[dev]"
```

(Or standard `python3 -m venv .venv && source .venv/bin/activate && pip install -e ".[dev]"`.)

### 2. Install the Lua bridge into REAPER (macOS / Windows / Linux)

```bash
reaper-mcp --install-bridge
```

This copies `lua/mcp_bridge.lua` to `<REAPER resource dir>/Scripts/mcp_bridge_file_v2.lua` and installs `Scripts/__startup.lua` **only if one does not already exist** (if you already have a custom `__startup.lua`, it leaves it untouched and prints the single line to append).

On macOS/Linux you can also run `./scripts/install_bridge.sh` (or `./scripts/install.sh` for full setup).

### 3. Verify live connection

With REAPER running:

```bash
reaper-mcp --ping
```

To inject/reload the bridge into an already-running REAPER instance without clicking through the Actions dialog:

```bash
/Applications/REAPER.app/Contents/MacOS/REAPER -nonewinst -noactivate \
  "$HOME/Library/Application Support/REAPER/Scripts/mcp_bridge_file_v2.lua"
```

### 4. Connect an MCP client

```bash
# Claude Code
claude mcp add reaper-mcp -- /path/to/total-reaper-mcp/.venv/bin/python -m server.app

# Or specify a profile explicitly
claude mcp add reaper-mcp -- /path/to/total-reaper-mcp/.venv/bin/python -m server.app --profile dsl
```

## Tool Profiles

Every profile automatically includes the 2 capability-gate meta-tools (`list_capabilities` and `enable_capability`) so agents can load additional categories mid-session without restarting. Duplicate tool names across categories are deduplicated so primary working implementations are never overwritten.

| Profile | Total Tools | Included Categories |
|---------|------------:|---------------------|
| `dsl-production` *(default)* | 92 | Agentic, DSL, Advanced MIDI Generation, FX, Rendering & Freezing + capability gates |
| `dsl` | 54 | Agentic, DSL + capability gates |
| `minimal` | 95 | Tracks, Transport, Project + capability gates |
| `groq-essential` | 114 | Tracks, Transport, Media Items, FX + capability gates (fits ≤ 128 tool cap) |
| `mixing` | 158 | Agentic, Tracks, FX, Track FX Extended, Routing & Sends, Bus Routing, Automation, Rendering + capability gates |
| `groq-extended` | 171 | Tracks, Transport, Media Items, FX, MIDI, Project, Time Selection, Markers + capability gates |
| `midi-production` | 184 | Agentic, Tracks, Transport, MIDI, MIDI Editor, Advanced MIDI Analysis/Generation, Time Selection, Tempo & Time Sig + capability gates |
| `full` | 747 | All categories (deduplicated) + capability gates |

```bash
python -m server.app --list-profiles
python -m server.app --profile dsl-production
```

## High-Leverage Agentic Tools

Included in `dsl`, `dsl-production`, `midi-production`, `mixing`, and `full` profiles to minimize round-trips and speak musical time:

- **`get_project_snapshot(include_fx_params=False, include_midi_notes=False)`** — Full structured JSON project state in one call (tempo, time signature, cursor in seconds/bars/beats, time/loop selection, markers, regions, track tree, dB levels, sends, FX chain, items, and MIDI note counts).
- **`midi_write_notes(track, notes, start_bar=1, length_bars=4, clear_existing=False, item_index=None)`** — Batch-write MIDI notes in musical beats with scientific pitch names (`"C4"`, `"F#3"`, `"Bb2"`) or MIDI numbers in one atomic undoable call.
- **`midi_read_notes(track=None, item_index=None)`** — Read notes back across a track, item, or whole project with note names, beat offsets, durations, velocities, and pitch range summary.
- **`midi_note_stats(track)`** — Note range and pitch histogram (with Hz) to diagnose register clashes/masking before mixing *(inspired by `@fortunto2`)*.
- **`midi_transpose_notes(track, semitones, below_pitch=None, above_pitch=None, drop_doubled=True, dry_run=False)`** — Range-selective MIDI transposition with pooled-take deduplication and collision handling in one undo step *(inspired by `@fortunto2`)*.
- **`list_installed_fx(query="", fx_type="all", limit=50)`** — Ranked multi-token search across installed VST/VST3/AU/CLAP/JSFX plugins *(inspired by `@jtmack6`)*.
- **`add_fx_by_search(track, query, fx_type="all")`** — Search installed plugins, instantiate the top match, and return runners-up *(inspired by `@jtmack6`)*.
- **`inspect_track_fx(track, fx_index=0)`** — Single-call inspection of an FX plugin's preset, state, and all parameters (raw, normalized, min/max, formatted string).
- **`set_track_fx_params(track, fx_index, params, normalized=True)`** — Batch-set FX parameters by index or name in one call.
- **`execute_lua(code, undo_label="MCP Lua Script")`** — Run sandboxed ReaScript Lua inside REAPER in one undoable tick (`os`, `io`, `package`, `require`, `dofile`, `loadfile`, and modal-dialog APIs are blocked). Disable with `REAPER_MCP_ALLOW_LUA_EXEC=0`.

## Environment Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `REAPER_MCP_BRIDGE_DIR` | Platform REAPER `Scripts/mcp_bridge_data` | Override IPC bridge directory |
| `REAPER_MCP_PROJECT_DIR` | `~/Music/REAPER Projects` | Directory for non-modal saves (`dsl_save` / `save_project`) |
| `REAPER_MCP_TIMEOUT` | `15` | Per-call bridge timeout in seconds |
| `REAPER_MCP_ALLOW_LUA_EXEC` | `1` | Set to `0` to disable `execute_lua` |
| `REASCRIPT_LOGGING` | `0` | Set to `1` to append JSONL call logs |

## Testing

The test suite runs offline Lua unit tests plus live E2E tests against an open REAPER instance inside an isolated scratch project tab (leaving your existing open project tab untouched and routing test recordings/saves to temporary directories):

```bash
# Lua single-instance & hot-reload unit test (no REAPER required)
lua tests/lua/bridge_single_instance.lua

# Core codec & full agentic E2E tests (requires running REAPER + bridge)
.venv/bin/pytest tests/test_bridge_core_codecs.py tests/test_e2e_agentic_workflow.py -v

# Full suite
./run_tests.sh
```

> **Note on background latency:** On macOS, App Nap throttles an unfocused REAPER window's `reaper.defer()` timer to ~2 Hz (~500 ms/tick). Focusing REAPER restores normal ~30 Hz (~16–33 ms) responsiveness. The batch agentic tools minimize round-trips so workflows stay fast either way.

## License

See [LICENSE](LICENSE).
