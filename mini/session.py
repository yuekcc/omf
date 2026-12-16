"""Session directories: a conversation is a folder, so it can be inspected and resumed."""
from __future__ import annotations

import contextlib
import json
import os
import time
import uuid
from pathlib import Path
from typing import Any

PACKAGE_DIR = Path(__file__).resolve().parent
PROMPT_FILE = PACKAGE_DIR / "prompt.md"
_PRIVATE_HOMES: set[str] = set()


def home() -> Path:
    """Where sessions live: $MINI_FREEHAND_HOME (default ~/.freehand-mini), private to its owner (0700).

    Sessions and logs are plain text; the directory is what keeps other local accounts out. A home left wider by
    an earlier version is tightened the first time this process uses it."""
    path = Path(os.environ.get("MINI_FREEHAND_HOME") or (Path.home() / ".freehand-mini"))
    key = str(path)
    if key not in _PRIVATE_HOMES:
        _PRIVATE_HOMES.add(key)
        with contextlib.suppress(OSError):
            path.mkdir(parents=True, exist_ok=True, mode=0o700)
            # os.getuid is absent on Windows, where chmod modes are advisory anyway.
            getuid = getattr(os, "getuid", None)
            if path.stat().st_mode & 0o077 and (getuid is None or path.stat().st_uid == getuid()):
                path.chmod(0o700)
    return path


def sessions_dir() -> Path:
    return home() / "sessions"


def default_config(cwd: Path, *, interactive: bool = False) -> dict[str, Any]:
    return {
        "model": "gpt-6-astra",
        "api_base": "http://127.0.0.1:8788/v1",
        "api_key": "sk-1234",
        "api_key_env": "OPENAI_API_KEY",
        "workdir": str(cwd),
        "bash_timeout_s": 120,
        "tool_output_max_chars": 40000,
        "max_turns": None if interactive else 50,   # headless runs need a bound; a person can interrupt
        "request_timeout_s": 600,
        "image_max_bytes": 4_000_000,               # a named image bigger than this is not attached
    }


def write_json(path: Path, data: Any) -> bytes:
    raw = (json.dumps(data, indent=2, ensure_ascii=False) + "\n").encode("utf-8")
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_bytes(raw)
    os.replace(tmp, path)
    return raw


def read_json(path: Path, default: Any) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (FileNotFoundError, OSError, ValueError):
        return default


def create(cwd: Path, *, interactive: bool) -> Path:
    """Make a new session folder and copy the system prompt into it."""
    sid = time.strftime("%Y%m%d-%H%M%S") + "-" + uuid.uuid4().hex[:6]
    d = sessions_dir() / sid
    d.mkdir(parents=True)
    (d / "log" / "outputs").mkdir(parents=True)
    (d / "prompt.md").write_text(PROMPT_FILE.read_text(encoding="utf-8"), encoding="utf-8")
    write_json(d / "config.json", default_config(cwd.resolve(), interactive=interactive))
    write_json(d / "session.json", {
        "id": sid,
        "cwd": str(cwd.resolve()),
        "created": time.strftime("%Y-%m-%dT%H:%M:%S"),
        "interactive": interactive,
    })
    return d


def info(d: Path) -> dict[str, Any]:
    data = read_json(d / "session.json", {})
    if not isinstance(data, dict):
        data = {}
    meta = read_json(d / ".state" / "meta.json", {})
    data["turns"] = int(meta.get("turn") or 0) if isinstance(meta, dict) else 0
    data["path"] = d
    data["id"] = data.get("id") or d.name
    return data


def all_sessions() -> list[dict[str, Any]]:
    root = sessions_dir()
    if not root.is_dir():
        return []
    return [info(d) for d in sorted(root.iterdir(), reverse=True) if d.is_dir()]


def same_dir(a: str, b: Path) -> bool:
    return os.path.normcase(os.path.abspath(a)) == os.path.normcase(os.path.abspath(b))


def latest(cwd: Path) -> Path | None:
    for row in all_sessions():
        if same_dir(str(row.get("cwd") or ""), cwd):
            return row["path"]
    return None


def find(prefix: str) -> Path | None:
    matches = [row for row in all_sessions() if str(row.get("id") or "").startswith(prefix)]
    return matches[0]["path"] if len(matches) == 1 else None
