import asyncio
import os
import sys
from pathlib import Path
from typing import Dict

import pytest
import pytest_asyncio
from mcp import ClientSession, StdioServerParameters
from mcp.client.stdio import stdio_client

from server.bridge import BRIDGE_DIR, bridge


def cleanup_bridge_directory():
    """Remove only leftover old IPC files (never delete another live client's requests)."""
    bridge._purge_stale_files(max_age_seconds=60.0)


def reaper_available() -> bool:
    """Ping the live REAPER bridge synchronously."""
    try:
        res = asyncio.run(bridge.call_lua("__bridge_ping", [], timeout=2.0))
        return bool(res.get("ok", False))
    except Exception:
        return False


class MCPClientManager:
    """Manages an MCP stdio ClientSession lifecycle."""

    def __init__(self, server_params: StdioServerParameters):
        self.server_params = server_params
        self.client_cm = None
        self.session_cm = None
        self.read = None
        self.write = None
        self.session = None

    async def __aenter__(self):
        self.client_cm = stdio_client(self.server_params)
        self.read, self.write = await self.client_cm.__aenter__()
        self.session_cm = ClientSession(self.read, self.write)
        self.session = await self.session_cm.__aenter__()
        await self.session.initialize()
        tools = await self.session.list_tools()
        self.session._available_tools = {t.name for t in tools.tools}
        return self.session

    async def __aexit__(self, exc_type, exc_val, exc_tb):
        if self.session_cm:
            try:
                await self.session_cm.__aexit__(exc_type, exc_val, exc_tb)
            except Exception:
                pass
        if self.client_cm:
            try:
                await self.client_cm.__aexit__(exc_type, exc_val, exc_tb)
            except Exception:
                pass


@pytest.fixture(scope="session")
def _test_project_dir(tmp_path_factory) -> Path:
    return tmp_path_factory.mktemp("reaper_mcp_projects")


@pytest_asyncio.fixture(scope="session")
async def _reaper_scratch_tab(_test_project_dir: Path):
    """Open a dedicated scratch project tab so user tabs are never modified or closed."""
    ping = await bridge.call_lua("__bridge_ping", [], timeout=2.5)
    if not ping.get("ok"):
        pytest.skip("REAPER MCP bridge is not running")

    # Record the user's currently active project pointer
    orig_res = await bridge.call_lua("EnumProjects", [-1, ""])
    orig_proj = None
    if orig_res.get("ok"):
        ret = orig_res.get("ret")
        orig_proj = ret[0] if isinstance(ret, list) and ret else ret

    # Open a brand-new scratch project tab (41929 = ignore default template)
    await bridge.call_lua("Main_OnCommand", [41929, 0])
    await bridge.call_lua("ResetTestProject", [])
    scratch_rpp = str(_test_project_dir / "_scratch_session.rpp")

    yield {"orig_proj": orig_proj, "project_dir": _test_project_dir, "scratch_rpp": scratch_rpp}

    # Teardown: clear dirty state via noprompt empty project before closing tab so 40860 never prompts
    try:
        await bridge.call_lua("ResetTestProject", [])
        await bridge.call_lua("Main_openProject", ["noprompt:"])
        await bridge.call_lua(
            "ExecuteLua",
            [
                "if reaper.IsProjectDirty(0) == 0 then reaper.Main_OnCommand(40860, 0) end; return true",
                "close scratch tab",
            ],
        )
        if orig_proj:
            await bridge.call_lua("SelectProjectInstance", [orig_proj])
    except Exception:
        pass


@pytest_asyncio.fixture(scope="session")
async def _mcp_client_pool(_reaper_scratch_tab):
    """Reuse one running MCP server subprocess per profile for the entire test session."""
    managers: Dict[str, MCPClientManager] = {}
    sessions: Dict[str, ClientSession] = {}

    async def get_session(profile: str) -> ClientSession:
        if profile not in sessions:
            env = dict(os.environ)
            env["REAPER_MCP_PROJECT_DIR"] = str(_reaper_scratch_tab["project_dir"])
            env["REAPER_MCP_BRIDGE_DIR"] = str(BRIDGE_DIR)
            params = StdioServerParameters(
                command=sys.executable,
                args=["-m", "server.app", "--profile", profile],
                env=env,
            )
            mgr = MCPClientManager(params)
            sessions[profile] = await mgr.__aenter__()
            managers[profile] = mgr
        return sessions[profile]

    yield get_session

    for mgr in reversed(list(managers.values())):
        await mgr.__aexit__(None, None, None)


def _select_profile(request) -> str:
    override = os.environ.get("MCP_TEST_PROFILE")
    if override:
        return override
    stem = Path(str(request.path)).name
    if stem.startswith("test_dsl_") or stem.startswith("test_e2e_agentic_"):
        return "dsl-production"
    return "full"


@pytest_asyncio.fixture
async def reaper_mcp_client(request, _reaper_scratch_tab, _mcp_client_pool):
    """Return a clean, isolated MCP client session for each test."""
    profile = _select_profile(request)
    session = await _mcp_client_pool(profile)
    # Reset the scratch tab to a known clean state before every test
    await bridge.call_lua("ResetTestProject", [])
    if "dsl_reset_context" in session._available_tools:
        await session.call_tool("dsl_reset_context", {})
    yield session


def call_tool(tool_name, arguments):
    """Synchronous helper disabled only when no loop is bound; tests should prefer async."""
    pytest.skip("Legacy synchronous call_tool helper — run async tests using reaper_mcp_client")


@pytest.fixture
def mock_project():
    """Compatibility fixture for older tests."""
    yield None
