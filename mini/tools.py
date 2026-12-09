"""The tool set: one bash command per call, run in the session's workdir."""
from __future__ import annotations

import json
import os
import shutil
import signal
import subprocess
import time
from pathlib import Path
from typing import Any

TOOLS: list[dict[str, Any]] = [
    {
        "type": "function",
        "name": "bash",
        "description": (
            "Run a bash command (bash -lc) in the workdir from config.json. Returns combined stdout+stderr and the "
            "exit code; the process group is killed after timeout_s seconds (default from config.json). For a job "
            "that should keep running, start it detached and log to a file: nohup CMD > LOG 2>&1 & then read LOG later."
        ),
        "parameters": {
            "type": "object",
            "properties": {
                "command": {"type": "string"},
                "timeout_s": {"type": "integer", "description": "seconds before the command is killed"},
            },
            "required": ["command"],
            "additionalProperties": False,
        },
    },
]

REQUIRED_ARGS = {"bash": ("command",)}


def invalid_arguments(name: str | None, args: Any) -> str | None:
    """Why a tool call cannot run as given, or None."""
    if not isinstance(args, dict):
        return f"{name}: arguments must be a JSON object; nothing was run"
    missing = [k for k in REQUIRED_ARGS.get(str(name), ()) if not isinstance(args.get(k), str)]
    if missing:
        return f"{name}: missing or invalid argument(s) {', '.join(missing)}; nothing was run"
    t = args.get("timeout_s")
    if t is not None and not (isinstance(t, (int, float)) or (isinstance(t, str) and t.strip().isdigit())):
        return "bash: timeout_s must be a number of seconds; nothing was run"
    return None


def kill_group(proc: subprocess.Popen) -> None:
    """Kill the command and anything it started. os.killpg is POSIX; on Windows this kills the shell only."""
    if proc.poll() is not None:
        return
    try:
        if os.name == "nt":
            proc.kill()
        else:
            os.killpg(proc.pid, getattr(signal, "SIGKILL", signal.SIGTERM))
    except (ProcessLookupError, PermissionError, OSError):
        pass


def truncate_middle(text: str, limit: int, full_path: str) -> str:
    """Keep the head and the tail of a long tool output; the whole text stays on disk."""
    if limit <= 0 or len(text) <= limit:
        return text
    half = limit // 2
    return (text[:half] + f"\n…[{len(text) - limit} chars omitted; full output: {full_path}]…\n"
            + text[-(limit - half):])


def run_bash(agent: Any, args: dict[str, Any], k: int) -> str:
    cmd = str(args.get("command") or "")
    raw_timeout = args.get("timeout_s") if args.get("timeout_s") is not None else (
        agent.cfg.get("bash_timeout_s") or 120)
    try:
        timeout = int(float(raw_timeout))
    except (TypeError, ValueError):
        return f"bash: timeout_s must be a number of seconds, got {json.dumps(raw_timeout)[:200]}; nothing was run"
    if timeout < 1 or timeout > 86400:
        return f"bash: timeout_s must be between 1 and 86400 seconds, got {timeout}; nothing was run"
    shell = shutil.which("bash") or shutil.which("sh")
    if shell is None:
        return "bash: no bash or sh found on this machine"
    cwd = Path(str(agent.cfg.get("workdir") or agent.h))
    cwd.mkdir(parents=True, exist_ok=True)
    outfile = agent.out_path(k)
    outfile.parent.mkdir(parents=True, exist_ok=True)
    t1 = time.time()
    with open(outfile, "wb") as out:          # binary: the header must match what is stripped below
        out.write(f"$ {cmd}\n".encode())
        out.flush()
        proc = subprocess.Popen([shell, "-lc", cmd], cwd=str(cwd), stdout=out, stderr=subprocess.STDOUT,
                                stdin=subprocess.DEVNULL, start_new_session=True)
        killed = False
        try:
            rc = proc.wait(timeout=timeout)
        except KeyboardInterrupt:
            kill_group(proc)
            proc.wait()
            raise
        except subprocess.TimeoutExpired:
            killed = True
            kill_group(proc)
            rc = proc.wait()
    dur = time.time() - t1
    size = outfile.stat().st_size
    with open(outfile, "rb") as f:
        if size <= 4_000_000:
            raw = f.read()
        else:
            raw = f.read(2_000_000) + f"\n…[{size - 4_000_000} bytes omitted here; full output: {outfile}]…\n".encode()
            f.seek(size - 2_000_000)
            raw += f.read()
    text = raw.decode("utf-8", errors="replace")
    prefix = f"$ {cmd}\n"
    text = text[len(prefix):] if text.startswith(prefix) else text
    agent.meta["bash_calls"] = int(agent.meta.get("bash_calls") or 0) + 1
    shown = truncate_middle(text, int(agent.cfg.get("tool_output_max_chars") or 40000), str(outfile))
    tail = f"[killed after {timeout}s timeout]" if killed else f"[exit {rc}, {dur:.1f}s]"
    agent.journal("tool_result", tool="bash", exit_code=rc, killed=killed, duration_s=round(dur, 1),
                  chars=len(text), output=str(outfile))
    return (shown.rstrip("\n") + "\n" if shown.strip() else "") + tail
