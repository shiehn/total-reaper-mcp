#!/usr/bin/env python3
"""
REAPER MCP Server with Tool Profile Support

Supports curated tool profiles, dynamic capability loading, cross-platform
bridge installation, and duplicate-tool-overwrite protection.
"""

import argparse
import asyncio
import logging
import os
import shutil
import sys
from pathlib import Path

# Add parent directory to path
sys.path.insert(0, str(Path(__file__).parent.parent))

# Configure logging
logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s - %(name)s - %(levelname)s - %(message)s",
)
logger = logging.getLogger(__name__)

# MCP imports
from mcp.server.fastmcp import FastMCP

# Import bridge
from .bridge import BRIDGE_DIR, bridge, get_reaper_resource_dir

# Import tool profiles
from .tool_profiles import TOOL_PROFILES, get_profile_categories

# Import WebSocket client for relay
from .websocket_client import create_relay_client

# Initialize MCP server
mcp = FastMCP("reaper-mcp")

# Global reference to WebSocket client
relay_client = None

# Import all tool modules (we'll selectively register based on profile)
from .dsl.agentic_tools import register_agentic_tools
from .dsl.capability_tools import register_capability_tools
from .dsl.health_check import verify_dsl_installation
from .dsl.tools import register_dsl_tools
from .tools.action_management import register_action_management_tools
from .tools.advanced_midi_generation import register_advanced_midi_tools
from .tools.analysis_tools import register_analysis_tools
from .tools.audio_accessor import register_audio_accessor_tools
from .tools.automation import register_automation_tools
from .tools.bounce_render import register_bounce_render_tools
from .tools.bus_routing import register_bus_routing_tools
from .tools.color_management import register_color_management_tools
from .tools.core_api import register_core_api_tools
from .tools.envelope_extended import register_envelope_extended_tools
from .tools.file_io import register_file_io_tools
from .tools.fx import register_fx_tools
from .tools.fx_take import register_fx_take_tools
from .tools.fx_track_extended import register_fx_track_extended_tools
from .tools.groove_quantization import register_groove_quantization_tools
from .tools.gui import register_gui_tools
from .tools.layouts import register_layouts_tools
from .tools.loop_management import register_loop_management_tools
from .tools.markers import register_markers_tools
from .tools.media_items import register_media_items_tools
from .tools.media_items_extended import register_media_items_extended_tools
from .tools.midi import register_midi_tools
from .tools.midi_advanced import register_midi_advanced_tools
from .tools.midi_editor import register_midi_editor_tools
from .tools.peaks_waveform import register_peaks_waveform_tools
from .tools.project import register_project_tools
from .tools.project_state import register_project_state_tools
from .tools.project_tabs import register_project_tabs_tools
from .tools.recording import register_recording_tools
from .tools.regions_markers_extended import register_regions_markers_extended_tools
from .tools.rendering import register_rendering_tools
from .tools.routing_sends import register_routing_sends_tools
from .tools.script_extensions import register_script_extensions_tools
from .tools.take_management import register_take_management_tools
from .tools.tempo_time_management import register_tempo_time_tools
from .tools.tempo_time_signature import register_tempo_time_signature_tools
from .tools.time_selection import register_time_selection_tools
from .tools.time_tempo_extended import register_time_tempo_extended_tools
from .tools.track_management_extended import register_track_management_extended_tools
from .tools.tracks import register_track_tools
from .tools.transport import register_transport_tools
from .tools.video_media import register_video_media_tools

# Tracks which categories are loaded in this session (mutable set shared with capability_tools)
_loaded_categories: set = set()

# Category mapping (earlier entries win on duplicate tool name collisions)
CATEGORY_REGISTRY = {
    "Agentic": register_agentic_tools,
    "DSL": register_dsl_tools,
    "Core API": register_core_api_tools,
    "FX": register_fx_tools,
    "Routing & Sends": register_routing_sends_tools,
    "Automation & Envelopes": register_automation_tools,
    "Tracks": register_track_tools,
    "Media Items": register_media_items_tools,
    "MIDI": register_midi_tools,
    "Project": register_project_tools,
    "Transport": register_transport_tools,
    "Time Selection": register_time_selection_tools,
    "Markers": register_markers_tools,
    "Rendering & Freezing": register_rendering_tools,
    "GUI & Interface": register_gui_tools,
    "Take FX": register_fx_take_tools,
    "Track FX Extended": register_fx_track_extended_tools,
    "Project State Management": register_project_state_tools,
    "Media Items Extended": register_media_items_extended_tools,
    "Audio Accessor & Analysis": register_audio_accessor_tools,
    "MIDI Editor & Piano Roll": register_midi_editor_tools,
    "Color Management": register_color_management_tools,
    "Tempo & Time Signature": register_tempo_time_signature_tools,
    "Recording Operations": register_recording_tools,
    "Envelope Extended": register_envelope_extended_tools,
    "Time/Tempo Extended": register_time_tempo_extended_tools,
    "Track Management Extended": register_track_management_extended_tools,
    "Action Management": register_action_management_tools,
    "File I/O & Project Management": register_file_io_tools,
    "Layouts & Screensets": register_layouts_tools,
    "Take Management Extended": register_take_management_tools,
    "Regions & Markers Extended": register_regions_markers_extended_tools,
    "Analysis Tools": register_analysis_tools,
    "Video & Visual Media": register_video_media_tools,
    "Peak & Waveform Display": register_peaks_waveform_tools,
    "Script Extension Management": register_script_extensions_tools,
    "Project Tab Management": register_project_tabs_tools,
    "Advanced MIDI Analysis & Generation": register_midi_advanced_tools,
    "Loop & Time Selection Management": register_loop_management_tools,
    "Bounce & Render Operations": register_bounce_render_tools,
    "Groove & Quantization Tools": register_groove_quantization_tools,
    "Bus Routing & Mixing Workflows": register_bus_routing_tools,
    "Tempo & Time Management": register_tempo_time_tools,
    "Advanced MIDI Generation": register_advanced_midi_tools,
}


class _DeduplicatingMCPProxy:
    """Wrap FastMCP so duplicate tool names from later categories never overwrite earlier ones."""

    def __init__(self, target: FastMCP):
        self._target = target
        self._existing = {t.name for t in target._tool_manager.list_tools()}
        self.added = 0
        self.skipped = 0

    def tool(self, *args, **kwargs):
        explicit_name = kwargs.get("name")
        inner_decorator = self._target.tool(*args, **kwargs)

        def decorator(func):
            tool_name = explicit_name or getattr(func, "__name__", None)
            if tool_name and tool_name in self._existing:
                self.skipped += 1
                logger.debug(f"Skipping duplicate tool registration: {tool_name}")
                return func
            res = inner_decorator(func)
            if tool_name:
                self._existing.add(tool_name)
                self.added += 1
            return res

        return decorator

    def __getattr__(self, item):
        return getattr(self._target, item)


def register_category_deduped(target_mcp: FastMCP, register_func) -> int:
    proxy = _DeduplicatingMCPProxy(target_mcp)
    register_func(proxy)
    return proxy.added


def register_tools_by_profile(profile_name: str) -> int:
    """Register tools based on the selected profile without duplicate overwrites."""
    allowed_categories = get_profile_categories(profile_name)

    if allowed_categories is None:
        logger.info(f"Using profile: {TOOL_PROFILES['full']['name']}")
        return register_all_tools()

    profile = TOOL_PROFILES.get(profile_name, TOOL_PROFILES["groq-essential"])
    logger.info(f"Using profile: {profile['name']} - {profile['description']}")
    logger.info(f"Categories to register: {', '.join(allowed_categories)}")

    total_tools = 0
    for category_name, register_func in CATEGORY_REGISTRY.items():
        if category_name in allowed_categories:
            try:
                count = register_category_deduped(mcp, register_func)
                total_tools += count
                _loaded_categories.add(category_name)
                logger.info(f"✓ {category_name}: {count} tools")
            except Exception as e:
                logger.error(f"✗ Failed to register {category_name}: {e}")
        else:
            logger.debug(f"⊘ Skipping {category_name} (not in profile)")

    cap_count = register_capability_tools(mcp, CATEGORY_REGISTRY, _loaded_categories)
    total_tools += cap_count
    logger.info(f"✓ Capability gates: {cap_count} tools (list_capabilities, enable_capability)")
    return total_tools


def register_all_tools() -> int:
    """Register all available tools (full profile) without duplicate overwrites."""
    total_tools = 0
    for category_name, register_func in CATEGORY_REGISTRY.items():
        try:
            count = register_category_deduped(mcp, register_func)
            total_tools += count
            _loaded_categories.add(category_name)
            logger.info(f"✓ {category_name}: {count} tools")
        except Exception as e:
            logger.error(f"✗ Failed to register {category_name}: {e}")

    cap_count = register_capability_tools(mcp, CATEGORY_REGISTRY, _loaded_categories)
    total_tools += cap_count
    return total_tools


def _find_bundled_asset(rel_path: str) -> Path:
    repo_candidate = Path(__file__).parent.parent / rel_path
    if repo_candidate.is_file():
        return repo_candidate
    pkg_candidate = Path(__file__).parent / "_assets" / Path(rel_path).name
    if pkg_candidate.is_file():
        return pkg_candidate
    raise FileNotFoundError(f"Could not locate bundled asset: {rel_path}")


def install_bridge() -> int:
    """Install mcp_bridge_file_v2.lua cross-platform without clobbering user startup scripts."""
    scripts_dir = get_reaper_resource_dir() / "Scripts"
    scripts_dir.mkdir(parents=True, exist_ok=True)
    target = scripts_dir / "mcp_bridge_file_v2.lua"
    src = _find_bundled_asset("lua/mcp_bridge.lua")

    if target.exists():
        backup = scripts_dir / "mcp_bridge_file_v2.lua.backup"
        shutil.copy2(target, backup)
        print(f"Backed up existing bridge to {backup}")

    shutil.copy2(src, target)
    print(f"Installed REAPER MCP bridge to {target}")

    startup = scripts_dir / "__startup.lua"
    startup_src = _find_bundled_asset("scripts/startup/__startup.lua")
    if not startup.exists():
        shutil.copy2(startup_src, startup)
        print(f"Installed auto-start hook to {startup}")
    elif "mcp_bridge_file_v2.lua" in startup.read_text(encoding="utf-8", errors="ignore"):
        print(f"Auto-start already configured in {startup}")
    else:
        print(f"NOTE: Existing {startup} was left untouched.")
        print("To auto-start the bridge on REAPER launch, append:")
        print("  dofile(reaper.GetResourcePath() .. '/Scripts/mcp_bridge_file_v2.lua')")
    return 0


async def ping_bridge() -> int:
    res = await bridge.call_lua("__bridge_ping", [], timeout=3.0)
    if res.get("ok"):
        print(f"Connected to REAPER {res.get('reaper_version')} (bridge v{res.get('version')}, gen {res.get('generation')})")
        return 0
    print(f"REAPER bridge unreachable: {res.get('error', 'unknown')}")
    return 1


async def main_async(args):
    """Run the MCP server with WebSocket relay support."""
    logger.info("=" * 60)
    logger.info("REAPER MCP Server")
    logger.info("=" * 60)
    logger.info(f"Bridge directory: {BRIDGE_DIR}")

    total = register_tools_by_profile(args.profile)
    if total == 0:
        logger.error("No tools registered! Exiting.")
        sys.exit(1)

    logger.info(f"Total tools registered: {total}")

    profile = TOOL_PROFILES.get(args.profile)
    if profile:
        await verify_dsl_installation(bridge, args.profile, profile.get("categories", []))

    relay_url = os.environ.get("MCP_RELAY_URL")
    auth_token = os.environ.get("MCP_AUTH_TOKEN")

    if relay_url and auth_token:
        logger.info(f"Connecting to MCP relay at {relay_url}")
        global relay_client
        relay_client = await create_relay_client(relay_url, auth_token, mcp)
        if relay_client:
            logger.info("Connected to MCP relay successfully")
        else:
            logger.error("Failed to connect to MCP relay")

    logger.info("Server ready. Waiting for connections...")
    logger.info("=" * 60)
    await mcp.run_stdio_async()


def main():
    """Entry point with argument parsing."""
    parser = argparse.ArgumentParser(description="REAPER MCP Server with Tool Profiles")
    parser.add_argument(
        "--profile",
        choices=list(TOOL_PROFILES.keys()),
        default="dsl-production",
        help="Tool profile to use (default: dsl-production)",
    )
    parser.add_argument(
        "--list-profiles",
        action="store_true",
        help="List available profiles and exit",
    )
    parser.add_argument(
        "--install-bridge",
        action="store_true",
        help="Install the Lua bridge into REAPER's Scripts directory and exit",
    )
    parser.add_argument(
        "--ping",
        action="store_true",
        help="Ping the running REAPER bridge and exit",
    )

    args = parser.parse_args()

    if args.install_bridge:
        sys.exit(install_bridge())

    if args.ping:
        sys.exit(asyncio.run(ping_bridge()))

    if args.list_profiles:
        print("\nAvailable Tool Profiles:")
        print("-" * 60)
        for name, profile in TOOL_PROFILES.items():
            print(f"\n{name}:")
            print(f"  Name: {profile['name']}")
            print(f"  Description: {profile['description']}")
            if profile["categories"]:
                print(f"  Categories: {len(profile['categories'])}")
                for cat in profile["categories"]:
                    print(f"    - {cat}")
        sys.exit(0)

    if os.environ.get("MCP_RELAY_URL"):
        try:
            asyncio.run(main_async(args))
        except KeyboardInterrupt:
            logger.info("Shutting down...")
    else:
        logger.info("=" * 60)
        logger.info("REAPER MCP Server")
        logger.info("=" * 60)
        logger.info(f"Bridge directory: {BRIDGE_DIR}")

        total = register_tools_by_profile(args.profile)
        if total == 0:
            logger.error("No tools registered! Exiting.")
            sys.exit(1)

        logger.info(f"Total tools registered: {total}")
        logger.info("Server ready. Waiting for connections...")
        logger.info("=" * 60)
        mcp.run(transport="stdio")


if __name__ == "__main__":
    main()
