"""Images in a message: files named in it (dragged into the terminal, quoted, or typed) become `input_image` parts.

An image goes inline as a `data:` URL, and the part stays in transcript.json, so the model can add one itself by
editing the transcript. The MIME type is sniffed from the bytes: a `.png` that is really an HTML error page would make
the API reject the whole request, and the part would keep failing every later turn.
"""
from __future__ import annotations

import base64
import re
from pathlib import Path
from typing import Any

MIME = ((b"\x89PNG\r\n\x1a\n", "image/png"), (b"\xff\xd8\xff", "image/jpeg"),
        (b"GIF87a", "image/gif"), (b"GIF89a", "image/gif"))

# Unquoted, a path runs to the first space a shell would split it at. No-break spaces are not such a space: macOS
# names screenshots "Screenshot 2026-11-03 at 11.27.37\u202fAM.png", and a terminal escapes the plain spaces of a
# dragged-in file but not that one.
IMAGE_RE = re.compile(r"""'([^']+?\.(?:png|jpe?g|gif|webp))'|"([^"]+?\.(?:png|jpe?g|gif|webp))"|"""
                      r"""((?:[^\s'"\\]|[\u00a0\u202f]|\\.)+\.(?:png|jpe?g|gif|webp))(?=$|[\s,.;:)!?])""", re.I)


def image_mime(data: bytes) -> str:
    """Supported image MIME sniffed from the leading bytes, or "" when the payload is not one."""
    if data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        return "image/webp"
    for head, mime in MIME:
        if data.startswith(head):
            return mime
    return ""


def image_part(data: bytes) -> dict[str, Any] | None:
    """An input_image part for *data*, or None when it is not a png/jpeg/gif/webp image."""
    mime = image_mime(data)
    if not mime:
        return None
    return {"type": "input_image", "image_url": f"data:{mime};base64,{base64.b64encode(data).decode('ascii')}",
            "detail": "auto"}


def existing(raw: str, cwd: Path) -> Path | None:
    """The file *raw* names, relative to *cwd* unless absolute; a typed or copied screenshot name with a plain space
    before AM/PM also finds the file macOS wrote with a narrow no-break space there, and the other way round."""
    path = Path(raw).expanduser()
    path = path if path.is_absolute() else cwd / path
    if path.is_file():
        return path
    for a, b in ((" ", "\u202f"), ("\u202f", " ")):
        other = Path(re.sub(a + r"(?=[AP]M\.\w+$)", b, str(path)))
        if other != path and other.is_file():
            return other
    return None


def _image_file(raw: str, cwd: Path, *, shell_escaped: bool) -> Path | None:
    """Try the literal filename first: backslashes may be part of a POSIX name or a Windows path separator."""
    path = existing(raw, cwd)
    if path is not None:
        return path
    if shell_escaped:
        # two readings of a backslash: an escape of the next character, or (on Windows) a separator kept as it is
        for unescaped in dict.fromkeys([re.sub(r"\\(.)", r"\1", raw), re.sub(r"\\ ", " ", raw)]):
            if unescaped != raw:
                found = existing(unescaped, cwd)
                if found is not None:
                    return found
    return None


def find_images(text: str, cwd: Path, max_bytes: int = 4_000_000) -> tuple[list[tuple[Path, dict[str, Any]]], list[str]]:
    """Image files named in a message. Returns the images that were read, as (path, input_image part), and a note for
    each named image that could not be attached."""
    images: list[tuple[Path, dict[str, Any]]] = []
    problems: list[str] = []
    seen: set[Path] = set()
    for match in IMAGE_RE.finditer(text):
        raw = match.group(1) or match.group(2) or match.group(3)
        path = _image_file(raw, cwd, shell_escaped=match.group(3) is not None)
        if path is None or path in seen:
            continue
        seen.add(path)
        try:
            data = path.read_bytes()
        except OSError as exc:
            problems.append(f"{path} was not attached ({exc.strerror or exc})")
            continue
        part = image_part(data) if len(data) <= max_bytes else None
        if part:
            images.append((path, part))
        else:
            problems.append(f"{path} was not attached ({'too large' if len(data) > max_bytes else 'not a valid image'})")
    return images, problems
