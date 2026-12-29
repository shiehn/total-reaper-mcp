"""
REAPER File Bridge - Shared communication module

This module provides the file-based bridge for communicating with REAPER.
It's shared across all tool modules to maintain a single connection point.
"""

import asyncio
import contextvars
import json
import logging
import os
import sys
import tempfile
import time
from pathlib import Path
from typing import Any, Dict, List, Optional

logger = logging.getLogger(__name__)


def get_reaper_resource_dir() -> Path:
    """Return the default REAPER resource directory for the current platform."""
    if sys.platform == "darwin":
        return Path.home() / "Library" / "Application Support" / "REAPER"
    if sys.platform == "win32":
        appdata = os.environ.get("APPDATA")
        if appdata:
            return Path(appdata) / "REAPER"
        return Path.home() / "AppData" / "Roaming" / "REAPER"
    # Linux / other POSIX
    xdg_config = os.environ.get("XDG_CONFIG_HOME")
    if xdg_config:
        return Path(xdg_config) / "REAPER"
    return Path.home() / ".config" / "REAPER"


# Bridge directory configuration
_env_bridge_dir = os.environ.get("REAPER_MCP_BRIDGE_DIR")
BRIDGE_DIR = Path(_env_bridge_dir) if _env_bridge_dir else (get_reaper_resource_dir() / "Scripts" / "mcp_bridge_data")
BRIDGE_DIR.mkdir(parents=True, exist_ok=True)

# ReaScript logging configuration
REASCRIPT_LOGGING_ENABLED = os.environ.get("REASCRIPT_LOGGING", "").lower() in ("1", "true", "yes")
_env_log_file = os.environ.get("REASCRIPT_LOG_FILE")
REASCRIPT_LOG_FILE = Path(_env_log_file) if _env_log_file else (Path(tempfile.gettempdir()) / "reascript_calls.jsonl")

# Context-local tracking so concurrent async tool calls don't clobber each other
_active_call_trace: contextvars.ContextVar[Optional[List[Dict[str, Any]]]] = contextvars.ContextVar(
    "reaper_active_call_trace", default=None
)

# Consider leftover IPC files stale only after this many seconds so two
# concurrent Python clients never delete each other's in-flight requests.
_STALE_FILE_AGE_SECONDS = 60.0


class ReaperFileBridge:
    """File-based bridge for communicating with REAPER."""

    def __init__(self, bridge_dir: Optional[Path] = None):
        self.bridge_dir = Path(bridge_dir) if bridge_dir is not None else BRIDGE_DIR
        self.bridge_dir.mkdir(parents=True, exist_ok=True)
        # Partition request IDs per process so concurrent MCP servers or test
        # runners sharing one bridge_dir never collide on request_N.json.
        self.request_id = (os.getpid() % 100_000) * 1_000_000
        self.call_tracking: List[Dict[str, Any]] = []  # Fallback / legacy tracker
        self.tracking_enabled = False
        self._purge_stale_files()

    def _purge_stale_files(self, max_age_seconds: float = _STALE_FILE_AGE_SECONDS) -> None:
        now = time.time()
        try:
            for pattern in ("request_*.json*", "response_*.json*"):
                for f in self.bridge_dir.glob(pattern):
                    try:
                        if now - f.stat().st_mtime > max_age_seconds:
                            f.unlink(missing_ok=True)
                    except OSError:
                        pass
        except Exception as e:
            logger.debug(f"Bridge dir purge skipped: {e}")

    def _record_call(self, entry: Dict[str, Any]) -> None:
        trace = _active_call_trace.get()
        if trace is not None:
            trace.append(entry)
        elif self.tracking_enabled:
            self.call_tracking.append(entry)

    async def call_lua(
        self,
        func_name: str,
        args: Optional[List[Any]] = None,
        timeout: Optional[float] = None,
    ) -> Dict[str, Any]:
        """Call a Lua function and wait for its JSON response."""
        self.request_id += 1
        req_id = self.request_id
        request_file = self.bridge_dir / f"request_{req_id}.json"
        tmp_request_file = self.bridge_dir / f"request_{req_id}.json.tmp.{os.getpid()}"
        response_file = self.bridge_dir / f"response_{req_id}.json"

        # Clean slate for this exact ID
        request_file.unlink(missing_ok=True)
        tmp_request_file.unlink(missing_ok=True)
        response_file.unlink(missing_ok=True)

        request_data = {
            "id": req_id,
            "func": func_name,
            "args": args if args is not None else [],
        }

        call_start_time = time.time()

        if REASCRIPT_LOGGING_ENABLED:
            log_entry = {
                "timestamp": call_start_time,
                "request_id": req_id,
                "type": "call",
                "function": func_name,
                "args": request_data["args"],
                "dsl_tool": os.environ.get("CURRENT_DSL_TOOL", "unknown"),
            }
            try:
                with open(REASCRIPT_LOG_FILE, "a", encoding="utf-8") as f:
                    f.write(json.dumps(log_entry) + "\n")
            except Exception as e:
                logger.debug(f"Failed to log ReaScript call: {e}")

        if timeout is None:
            try:
                timeout = float(os.environ.get("REAPER_MCP_TIMEOUT", "15"))
            except ValueError:
                timeout = 15.0

        try:
            # Atomic write so REAPER's defer loop never reads a half-written file
            payload = json.dumps(request_data, ensure_ascii=True)
            with open(tmp_request_file, "w", encoding="utf-8") as f:
                f.write(payload)
                f.flush()
            os.replace(tmp_request_file, request_file)

            loop = asyncio.get_running_loop()
            start_time = loop.time()

            while True:
                elapsed = loop.time() - start_time
                if elapsed >= timeout:
                    break

                if response_file.exists():
                    try:
                        with open(response_file, "r", encoding="utf-8") as f:
                            response = json.load(f)
                        request_file.unlink(missing_ok=True)
                        response_file.unlink(missing_ok=True)

                        duration_ms = (time.time() - call_start_time) * 1000
                        self._record_call({
                            "timestamp": call_start_time,
                            "function": func_name,
                            "args": request_data["args"],
                            "response": response,
                            "duration_ms": duration_ms,
                            "success": response.get("ok", False),
                        })

                        if REASCRIPT_LOGGING_ENABLED:
                            log_entry = {
                                "timestamp": time.time(),
                                "request_id": req_id,
                                "type": "response",
                                "function": func_name,
                                "response": response,
                                "duration_ms": duration_ms,
                                "success": response.get("ok", False),
                                "dsl_tool": os.environ.get("CURRENT_DSL_TOOL", "unknown"),
                            }
                            try:
                                with open(REASCRIPT_LOG_FILE, "a", encoding="utf-8") as f:
                                    f.write(json.dumps(log_entry) + "\n")
                            except Exception as e:
                                logger.debug(f"Failed to log ReaScript response: {e}")

                        return response
                    except (json.JSONDecodeError, OSError):
                        # File is being replaced right now; retry very shortly
                        await asyncio.sleep(0.002)
                        continue

                # Adaptive polling: ultra-low latency for normal calls, low CPU for long ones
                if elapsed < 0.06:
                    await asyncio.sleep(0.002)
                elif elapsed < 0.5:
                    await asyncio.sleep(0.005)
                else:
                    await asyncio.sleep(0.02)

            # Timeout — remove all files for this ID
            tmp_request_file.unlink(missing_ok=True)
            request_file.unlink(missing_ok=True)
            response_file.unlink(missing_ok=True)
            logger.error(f"Timeout ({timeout}s) waiting for REAPER response to {func_name}")
            timeout_response = {"ok": False, "error": "Timeout waiting for REAPER response"}

            duration_ms = (time.time() - call_start_time) * 1000
            self._record_call({
                "timestamp": call_start_time,
                "function": func_name,
                "args": request_data["args"],
                "response": timeout_response,
                "duration_ms": duration_ms,
                "success": False,
                "timeout": True,
            })

            if REASCRIPT_LOGGING_ENABLED:
                log_entry = {
                    "timestamp": time.time(),
                    "request_id": req_id,
                    "type": "timeout",
                    "function": func_name,
                    "duration_ms": duration_ms,
                    "dsl_tool": os.environ.get("CURRENT_DSL_TOOL", "unknown"),
                }
                try:
                    with open(REASCRIPT_LOG_FILE, "a", encoding="utf-8") as f:
                        f.write(json.dumps(log_entry) + "\n")
                except Exception as e:
                    logger.debug(f"Failed to log ReaScript timeout: {e}")

            return timeout_response

        except Exception as e:
            tmp_request_file.unlink(missing_ok=True)
            logger.error(f"Bridge error calling {func_name}: {e}")
            error_response = {"ok": False, "error": str(e)}

            duration_ms = (time.time() - call_start_time) * 1000
            self._record_call({
                "timestamp": call_start_time,
                "function": func_name,
                "args": request_data["args"],
                "response": error_response,
                "duration_ms": duration_ms,
                "success": False,
                "error": str(e),
            })

            if REASCRIPT_LOGGING_ENABLED:
                log_entry = {
                    "timestamp": time.time(),
                    "request_id": req_id,
                    "type": "error",
                    "function": func_name,
                    "error": str(e),
                    "duration_ms": duration_ms,
                    "dsl_tool": os.environ.get("CURRENT_DSL_TOOL", "unknown"),
                }
                try:
                    with open(REASCRIPT_LOG_FILE, "a", encoding="utf-8") as f:
                        f.write(json.dumps(log_entry) + "\n")
                except Exception as e:
                    logger.debug(f"Failed to log ReaScript error: {e}")

            return error_response

    def start_tracking(self) -> None:
        """Start tracking ReaScript calls in the current async context."""
        _active_call_trace.set([])
        self.tracking_enabled = True
        self.call_tracking = []

    def stop_tracking(self) -> List[Dict[str, Any]]:
        """Stop tracking and return collected calls for the current context."""
        trace = _active_call_trace.get()
        if trace is not None:
            _active_call_trace.set(None)
            self.tracking_enabled = False
            return trace
        self.tracking_enabled = False
        calls = self.call_tracking.copy()
        self.call_tracking = []
        return calls

    def get_tracked_calls(self) -> List[Dict[str, Any]]:
        """Get tracked calls without clearing."""
        trace = _active_call_trace.get()
        if trace is not None:
            return trace.copy()
        return self.call_tracking.copy()


# Singleton instance
bridge = ReaperFileBridge()
