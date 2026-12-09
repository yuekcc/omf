"""The one model provider: the OpenAI Responses API, over urllib (standard library only).

The transcript keeps the API's own item format, so what the model reads and edits in transcript.json is exactly what
is sent. A plain JSON request and reply: no streaming, no WebSockets, no retries.
"""
from __future__ import annotations

import json
import urllib.error
import urllib.request
from typing import Any


class ApiError(Exception):
    """The API answered with an error, or did not answer at all (status 0)."""

    def __init__(self, status: int, body: str) -> None:
        super().__init__(f"HTTP {status}: {body[:2000]}")
        self.status = status
        self.body = body


class Responses:
    """OpenAI Responses API. A reply's output items are appended to the transcript unchanged (minus ids)."""

    name = "openai-responses"
    image_part = "an input_image part"         # how the prompt names one: it fills {image_part}

    def user(self, text: str, images: list[dict[str, Any]] | None = None) -> dict[str, Any]:
        return {"type": "message", "role": "user",
                "content": [{"type": "input_text", "text": text}, *(images or [])]}

    def note(self, text: str) -> dict[str, Any]:
        return {"type": "message", "role": "developer", "content": [{"type": "input_text", "text": text}]}

    def tool_result(self, call_id: str | None, output: str) -> dict[str, Any]:
        return {"type": "function_call_output", "call_id": call_id, "output": output}

    @staticmethod
    def sendable(items: list[dict[str, Any]]) -> list[dict[str, Any]]:
        """Output items go back without their ids: with store=false nothing refers to them."""
        return [{k: v for k, v in it.items() if k != "id"}
                if it.get("type") in ("message", "function_call") else it for it in items]

    def call(self, cfg: dict[str, Any], items: list[dict[str, Any]], tools: list[dict[str, Any]],
             instructions: str, token: str | None) -> dict[str, Any]:
        body = {
            "model": cfg.get("model"),
            "instructions": instructions,
            "input": self.sendable(items),
            "tools": tools,
            "store": False,
            "stream": False,
        }
        headers = {"Content-Type": "application/json"}
        if token:
            headers["Authorization"] = f"Bearer {token}"
        url = str(cfg.get("api_base") or "").rstrip("/") + "/responses"
        req = urllib.request.Request(url, data=json.dumps(body).encode("utf-8"), headers=headers, method="POST")
        try:
            with urllib.request.urlopen(req, timeout=float(cfg.get("request_timeout_s") or 600)) as resp:
                raw = resp.read().decode("utf-8", "replace")
        except urllib.error.HTTPError as exc:
            raise ApiError(exc.code, exc.read().decode("utf-8", "replace")) from None
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            raise ApiError(0, f"no answer from {url}: {exc}") from None
        try:
            out = json.loads(raw)
        except ValueError:
            raise ApiError(200, f"the reply was not JSON: {raw[:500]}") from None
        if isinstance(out, dict) and out.get("error"):
            err = out["error"]
            raise ApiError(200, json.dumps(err) if isinstance(err, dict) else str(err))
        if not isinstance(out, dict):
            raise ApiError(200, f"the reply was {type(out).__name__}, not a response object")
        return out

    @staticmethod
    def digest(resp: dict[str, Any]) -> tuple[list[dict[str, Any]], list[dict[str, Any]], str]:
        """(items to append, tool calls, assistant text) from a response."""
        kept: list[dict[str, Any]] = []
        text = ""
        calls: list[dict[str, Any]] = []
        for it in resp.get("output") or []:
            if not isinstance(it, dict):
                continue
            kind = it.get("type")
            if kind == "message":
                kept.append({"type": "message", "role": it.get("role") or "assistant",
                             "content": it.get("content") or []})
                for part in it.get("content") or []:
                    if isinstance(part, dict) and part.get("type") == "output_text":
                        text += str(part.get("text") or "")
            elif kind == "function_call":
                kept.append({k: it.get(k) for k in ("type", "id", "call_id", "name")}
                            | {"arguments": it.get("arguments") or "{}"})
                calls.append({"call_id": it.get("call_id"), "name": it.get("name"),
                              "arguments": it.get("arguments") or "{}"})
        return kept, calls, text

    @staticmethod
    def open_calls(items: list[dict[str, Any]]) -> list[str]:
        answered = {it.get("call_id") for it in items if it.get("type") == "function_call_output"}
        return [it["call_id"] for it in items
                if it.get("type") == "function_call" and it.get("call_id") not in answered]

    @classmethod
    def pair_calls(cls, items: list[dict[str, Any]], text: str) -> int:
        """Give every call without a result an error result right after it, so the next request is valid."""
        have = {it.get("call_id") for it in items if it.get("type") == "function_call_output"}
        out: list[dict[str, Any]] = []
        pending: list[str] = []
        added = 0
        for it in items + [{}]:
            if pending and it.get("type") not in ("function_call", "function_call_output"):
                out += [{"type": "function_call_output", "call_id": c, "output": text} for c in pending]
                added += len(pending)
                pending = []
            if it:
                out.append(it)
            if it.get("type") == "function_call" and it.get("call_id") not in have:
                pending.append(it.get("call_id"))
        items[:] = out
        return added


def get(name: str | None = None) -> Responses:
    """The provider registry, kept for symmetry with the full harness. Only Responses exists here."""
    if name and name != Responses.name:
        raise ValueError(f"mini has one provider ({Responses.name}), not {name!r}")
    return Responses()
