"""Skills, and the block of environment and instructions a session opens with.

A skill is a directory holding a `SKILL.md` that starts with `name:` and `description:` in its front matter (the Agent
Skills format). The person's own skills are looked for first, then the project's, where one of the same name replaces
it. Only the name, the description and the path go into the context: the file is read when a task matches it, so a long
skill costs nothing until it is used.
"""
from __future__ import annotations

import os
import platform
import subprocess
import time
from pathlib import Path

from mini import session

PROJECT_FILES = ("AGENTS.md", "CLAUDE.md")


def git_root(cwd: Path) -> Path | None:
    try:
        out = subprocess.run(["git", "rev-parse", "--show-toplevel"], cwd=cwd, capture_output=True, text=True,
                             timeout=5)
    except (OSError, subprocess.SubprocessError):
        return None
    return Path(out.stdout.strip()) if out.returncode == 0 and out.stdout.strip() else None


def front_matter(text: str) -> dict[str, str]:
    """The `key: value` lines between the two `---` lines that open a SKILL.md; a value may be quoted, or run over
    indented lines after `>` or `|`. Nothing else of YAML is read: a skill needs its name and description only."""
    lines = text.splitlines()
    if not lines or lines[0].strip() != "---":
        return {}
    out: dict[str, str] = {}
    key = None
    for line in lines[1:]:
        if line.strip() == "---":
            break
        if key and line[:1] in (" ", "\t"):
            out[key] = (out[key] + " " + line.strip()).strip()
            continue
        name, sep, value = line.partition(":")
        if not sep or not name.strip() or name.lstrip().startswith("#"):
            continue
        key, value = name.strip(), value.strip()
        out[key] = "" if value in (">", "|", ">-", "|-") else value.strip("\"'")
    return out


def skill_dirs(cwd: Path) -> list[Path]:
    """Where skills are looked for: the person's own (this harness's home, and the shared `~/.agents/skills`), then the
    repository's and the cwd's — in that order, so a project can replace a skill it relies on."""
    cwd = cwd.resolve()
    dirs = [session.home() / "skills", Path.home() / ".agents" / "skills"]
    for base in dict.fromkeys([git_root(cwd) or cwd, cwd]):
        dirs += [base / ".agents" / "skills", base / ".freehand-mini" / "skills"]
    return dirs


def skills(cwd: Path) -> list[dict[str, str]]:
    """Skills as the Agent Skills format has them: a directory with a SKILL.md that opens with a name and a
    description. One entry per name; a later directory (the project's) replaces an earlier one (the person's)."""
    found: dict[str, dict[str, str]] = {}
    for root in skill_dirs(cwd):
        for f in sorted(root.glob("*/SKILL.md")) if root.is_dir() else []:
            try:
                meta = front_matter(f.read_text(encoding="utf-8", errors="replace")[:8000])
            except OSError:
                continue
            name = meta.get("name") or f.parent.name
            found[name] = {"name": name, "description": " ".join((meta.get("description") or "").split())[:500],
                           "path": str(f), "model_invocation": _model_invocation(meta.get("disable-model-invocation"))}
    return list(found.values())


def _model_invocation(value: str | None) -> bool:
    """Whether a skill may be offered to the model. `disable-model-invocation: true` (or yes) in a SKILL.md's front
    matter keeps it out of the model's context while leaving it available to the person as a slash command."""
    return (value or "").strip().lower() not in ("true", "yes", "1")


def project_files(cwd: Path) -> list[Path]:
    """AGENTS.md (or CLAUDE.md) from the repository root down to cwd, outermost first."""
    cwd = cwd.resolve()
    root = git_root(cwd) or cwd
    dirs = [cwd] + [p for p in cwd.parents if root == p or root in p.parents]
    found = []
    for d in reversed(dirs):
        for name in PROJECT_FILES:
            if (d / name).is_file():
                found.append(d / name)
                break
    return found


def user_file() -> Path | None:
    """The person's own instructions for every session: AGENTS.md in the harness home."""
    f = session.home() / "AGENTS.md"
    return f if f.is_file() else None


def environment(cwd: Path) -> str:
    system = platform.system()
    os_name = f"macOS {platform.mac_ver()[0]}" if system == "Darwin" else f"{system} {platform.release()}"
    shell = Path(os.environ.get("SHELL") or "sh").name
    lines = [f"cwd: {cwd}", f"os: {os_name} ({platform.machine()})", f"shell: {shell} (commands run in bash -lc)",
             f"date: {time.strftime('%Y-%m-%d')}"]
    root = git_root(cwd)
    if root:
        lines.append(f"git repository: {root}")
    return "\n".join(lines)


def context_block(cwd: Path, max_chars: int = 40000) -> str:
    """Environment and instructions, sent once with a session's first message: the person's own AGENTS.md, the
    project's, and where the skills are. Nothing is added for what is not there, so a session without these files
    starts as it always did."""
    parts = [f"<environment>\n{environment(cwd)}\n</environment>"]
    mine = user_file()
    for f, tag in ([(mine, "user_instructions")] if mine else []) + [
            (f, "project_instructions") for f in project_files(cwd)]:
        text = f.read_text(encoding="utf-8", errors="replace")
        if len(text) > max_chars:
            text = text[:max_chars] + f"\n…[truncated; full file: {f}]"
        parts.append(f'<{tag} path="{f}">\n{text.strip()}\n</{tag}>')
    listed = [s for s in skills(cwd) if s["model_invocation"]]
    if listed:
        rows = "\n".join(f"- {s['name']}: {s['description']} ({s['path']})" for s in listed)
        parts.append("<skills>\nInstructions the person keeps for particular kinds of task, one file each. Read a "
                     f"file when your task matches its description.\n{rows}\n</skills>")
    return "<context>\n" + "\n".join(parts) + "\n</context>\n\n"


def expand(cwd: Path, text: str) -> str | None:
    """What `/name arguments` stands for when a skill has that name, or None when *text* is not one: the model is
    pointed at the skill's file, and what follows the name is what the skill is asked for."""
    name, _, rest = text.partition(" ")
    if not name.startswith("/") or " " in name:
        return None
    for skill in skills(cwd):
        if "/" + skill["name"].lower() == name.lower():
            return (f"Use the `{skill['name']}` skill: read {skill['path']} first and follow it.\n\n{rest.strip()}")
    return None


def describe(cwd: Path) -> str:
    """The skills a session started here would be told about, and where they are looked for."""
    found = skills(cwd)
    dirs = "\n".join(f"  {d}" for d in skill_dirs(cwd))
    if not found:
        return "No skills. A skill is a directory with a SKILL.md that opens with `name:` and `description:`, in:\n" + dirs
    rows = [f"{s['name']}: {s['description'] or '(no description)'}  ({s['path']})" for s in found]
    noted = [s["name"] for s in found if not s["model_invocation"]]
    tail = [f"Not offered to the model ({', '.join(noted)}): disable-model-invocation is set."] if noted else []
    return "\n".join(rows + ["", "Looked for in:", dirs] + tail)
