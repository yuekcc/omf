"""Plain terminal rendering: no colors, no spinners, no layout. Each event is a few print() calls."""
from __future__ import annotations

import re
import sys
from typing import Any, TextIO

# A model reply, a command or its output written raw could clear the screen, draw over the interface or set the
# clipboard. Strip terminal control sequences before printing; newlines and tabs stay. Keep in sync with ui.clean.
ESCAPES = re.compile(r"\x1b\[[0-9;?<>=]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b[()][A-Z0-9]"
                     r"|[\x00-\x08\x0b-\x1f\x7f]")


def clean(text: Any) -> str:
    return ESCAPES.sub("", str(text))


class PlainRenderer:
    """Prints agent events to one stream. Headless runs show tool activity on stderr and keep stdout for the reply."""

    def __init__(self, stream: TextIO = sys.stdout, *, show_output: bool = True, show_reply: bool = True) -> None:
        self.stream = stream
        self.show_output = show_output
        self.show_reply = show_reply

    def _say(self, text: str) -> None:
        print(clean(text), file=self.stream, flush=True)

    def __call__(self, kind: str, data: dict[str, Any]) -> None:
        if kind == "tool_start":
            if data.get("name") == "bash":
                self._say(f"$ {data.get('command') or ''}")
            else:
                self._say(f"[tool] {data.get('name')} {data.get('args') or ''}")
        elif kind == "tool_end":
            if self.show_output:
                text = str(data.get("result") or "").rstrip()
                if text:
                    self._say(text)
                self._say("")
        elif kind == "reply":
            if self.show_reply:
                text = str(data.get("text") or "").strip()
                if text:
                    self._say(text)
                    self._say("")
        elif kind == "notice":
            self._say(str(data.get("text") or ""))
        elif kind == "error":
            self._say(f"[error] {data.get('text')}")

    def banner(self, agent: Any, resumed: bool) -> None:
        state = "resumed" if resumed else "new"
        self._say(f"mini freehand | {state} session {agent.h.name}")
        self._say(f"model {agent.cfg.get('model')} | workdir {agent.cfg.get('workdir')}")
        self._say(f"transcript {agent.h / 'transcript.json'}")
        self._say("Type /quit to exit, /status for counters, /help for commands.")
        self._say("")
