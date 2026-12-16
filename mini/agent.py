"""The agent loop: send the transcript, run the tool calls, append the results, repeat.

A session is a folder:

  prompt.md        system prompt, loaded once at startup
  config.json      settings, loaded once at startup
  task.md          headless runs: the task statement
  transcript.json  the items sent to the model, rewritten after every turn; an edit of the file is adopted
  log/             journal.jsonl (every call and tool), outputs/ (full tool outputs)
  .state/          meta.json (turn, tokens, status), transcript.last_good.json

The model stops a turn by replying without a tool call. Nothing else decides for it.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import sys
import time
import traceback
import uuid
from pathlib import Path
from typing import Any, Callable

from mini import images, providers, session, skills, tools
from mini.render import PlainRenderer, clean

VERSION = "0.1.1-mini"
NO_RESULT = "[harness] this tool call has no result: the agent process stopped before it returned"


def now() -> float:
    return time.time()


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


class Agent:
    def __init__(self, root: Path, *, interactive: bool = False) -> None:
        self.h = root
        self.log_dir = root / "log"
        self.out_dir = self.log_dir / "outputs"
        self.state_dir = root / ".state"
        for d in (self.log_dir, self.out_dir, self.state_dir):
            d.mkdir(parents=True, exist_ok=True)
        self.cfg: dict[str, Any] = {}
        self.prompt: str = ""
        self.items: list[dict[str, Any]] = []
        self.fresh = True                       # nothing sent yet: the next message carries the context block
        self.interactive = interactive
        self.transcript_sha = ""
        self.saved_len = 0
        self.notes: list[str] = []
        self.provider = providers.get("openai-responses")
        self.observer: Callable[[str, dict[str, Any]], Any] | None = None
        self.meta: dict[str, Any] = {
            "turn": 0, "t0": now(), "status": "running", "finish_summary": None, "model_calls": 0,
            "input_tokens": 0, "cached_tokens": 0, "output_tokens": 0, "tool_calls": 0, "bash_calls": 0,
            "last_context_tokens": 0, "session_id": uuid.uuid4().hex, "version": VERSION,
        }

    # ---- files ---------------------------------------------------------------------------------------------- #
    def log(self, msg: str) -> None:
        line = f"{time.strftime('%H:%M:%S')} {msg}"
        with open(self.log_dir / "harness.log", "a", encoding="utf-8") as f:
            f.write(line + "\n")

    def journal(self, kind: str, **fields: Any) -> None:
        rec = {"ts": round(now(), 3), "turn": self.meta["turn"], "kind": kind, **fields}
        with open(self.log_dir / "journal.jsonl", "a", encoding="utf-8") as f:
            f.write(json.dumps(rec, ensure_ascii=False) + "\n")

    def observe(self, kind: str, **data: Any) -> None:
        if self.observer:
            try:
                self.observer(kind, data)
            except Exception:  # noqa: BLE001  (a display problem must never stop the agent)
                pass

    def load_config(self) -> None:
        data = session.read_json(self.h / "config.json", {})
        if not isinstance(data, dict):
            self.notes.append("[harness] config.json must be a JSON object; the defaults are used.")
            data = {}
        self.cfg = {**session.default_config(Path(str(data.get("workdir") or self.h))), **data}

    def load_prompt(self) -> None:
        p = self.h / "prompt.md"
        if not p.exists():
            shutil.copyfile(session.PROMPT_FILE, p)
        self.prompt = (p.read_text(encoding="utf-8").replace("{transcript_path}", str(self.h / "transcript.json"))
                       .replace("{image_part}", self.provider.image_part))

    def save_transcript(self, good: bool = True) -> None:
        raw = session.write_json(self.h / "transcript.json", {"items": self.items})
        self.transcript_sha = sha(raw)
        self.saved_len = len(self.items)
        if good:
            shutil.copyfile(self.h / "transcript.json", self.state_dir / "transcript.last_good.json")

    def load_transcript_if_edited(self) -> None:
        """Adopt an edited transcript.json before the next call; keep this turn's later items after it."""
        p = self.h / "transcript.json"
        try:
            raw = p.read_bytes()
        except FileNotFoundError:
            return
        if sha(raw) == self.transcript_sha:
            return
        tail = self.items[self.saved_len:]
        try:
            data = json.loads(raw.decode("utf-8"))
            items = data["items"] if isinstance(data, dict) else data
            if not isinstance(items, list) or not all(isinstance(i, dict) for i in items):
                raise ValueError('expected {"items": [ {...}, ... ]}')
        except Exception as exc:  # noqa: BLE001
            self.transcript_sha = sha(raw)
            self.notes.append(f"[harness] transcript.json was edited but could not be loaded ({exc}); "
                              "the previous transcript is used.")
            return
        before = self.saved_len
        self.items = items + tail
        self.transcript_sha = sha(raw)
        self.meta["transcript_edits"] = int(self.meta.get("transcript_edits") or 0) + 1
        kept = f"; the {len(tail)} items of the current turn were appended after them" if tail else ""
        self.notes.append(f"[harness] loaded your edited transcript.json ({before} -> {len(items)} items{kept}).")
        self.journal("transcript_edit", items_before=before, items_after=len(items), tail=len(tail))
        self.observe("notice", text=f"transcript edited by the model: {before} -> {len(items)} items")

    def save_meta(self) -> None:
        self.meta["elapsed_s"] = round(now() - self.meta["t0"], 1)
        session.write_json(self.state_dir / "meta.json", self.meta)

    def load_state(self) -> bool:
        meta = session.read_json(self.state_dir / "meta.json", None)
        if not isinstance(meta, dict) or not meta:
            return False
        self.meta.update(meta)
        p = self.h / "transcript.json"
        if p.exists():
            raw = p.read_bytes()
            try:
                self.items = json.loads(raw.decode("utf-8"))["items"]
                self.transcript_sha = sha(raw)
            except Exception:  # noqa: BLE001
                good = self.state_dir / "transcript.last_good.json"
                self.items = json.loads(good.read_text(encoding="utf-8"))["items"]
                self.transcript_sha = ""
            self.saved_len = len(self.items)
        return True

    def start(self) -> bool:
        """Load state, config and prompt. Returns whether an earlier run was resumed."""
        resumed = self.load_state()
        self.load_config()
        self.load_prompt()
        self.fresh = not resumed
        if resumed and self.provider.pair_calls(self.items, NO_RESULT):
            self.notes.append("[harness] a tool call had no result because the process stopped before it returned; "
                              "it got an error result. Re-run it if still needed.")
            self.save_transcript()
        return resumed

    # ---- model ----------------------------------------------------------------------------------------------- #
    def credentials(self) -> str | None:
        env = str(self.cfg.get("api_key_env") or "")
        if env and os.environ.get(env):
            return os.environ[env]
        return str(self.cfg.get("api_key") or "") or None

    def call_model(self, *, items: list[dict[str, Any]] | None = None,
                   instructions: str | None = None) -> dict[str, Any]:
        t1 = now()
        resp = self.provider.call(self.cfg, self.items if items is None else items, tools.TOOLS,
                                  self.prompt if instructions is None else instructions, self.credentials())
        resp["_latency_s"] = now() - t1
        self.meta["model_calls"] = int(self.meta["model_calls"]) + 1
        self.account(resp)
        return resp

    def account(self, resp: dict[str, Any]) -> None:
        u = resp.get("usage") or {}
        inp = int(u.get("input_tokens") or 0)
        out = int(u.get("output_tokens") or 0)
        self.meta["input_tokens"] = int(self.meta["input_tokens"]) + inp
        self.meta["output_tokens"] = int(self.meta["output_tokens"]) + out
        self.meta["cached_tokens"] = int(self.meta["cached_tokens"]) + int(
            (u.get("input_tokens_details") or {}).get("cached_tokens") or 0)
        self.meta["last_context_tokens"] = inp
        self.meta["model_latency_s"] = round(float(self.meta.get("model_latency_s") or 0) + resp["_latency_s"], 1)
        self.journal("model_call", model=resp.get("model"), request_model=self.cfg.get("model"),
                     status=resp.get("status"), input_tokens=inp, output_tokens=out,
                     latency_s=round(resp["_latency_s"], 1))

    def status_line(self) -> str:
        m = self.meta
        return (f"[harness] turn {m['turn']} | context {m['last_context_tokens']:,} tokens | "
                f"total in {m['input_tokens']:,} (cached {m['cached_tokens']:,}) out {m['output_tokens']:,} | "
                f"{(now() - m['t0']) / 60:.1f} min elapsed")

    # ---- tools ----------------------------------------------------------------------------------------------- #
    def out_path(self, k: int) -> Path:
        return self.out_dir / f"t{self.meta['turn']:03d}_c{k}.txt"

    def run_tool(self, name: str | None, args: dict[str, Any], k: int) -> str:
        if name == "bash":
            return tools.run_bash(self, args, k)
        return f"unknown tool {name}"

    # ---- loop ------------------------------------------------------------------------------------------------ #
    def run_turn(self) -> tuple[str, str]:
        """Call the model and run its tools until it replies without a tool call. Returns (status, summary)."""
        start_turn = self.meta["turn"]
        empty_replies = 0
        while True:
            m = self.meta
            if m["turn"] - start_turn >= int(self.cfg.get("max_turns") or 10**9):
                return "stopped_max_turns", f"max_turns={self.cfg.get('max_turns')} reached"
            self.load_transcript_if_edited()
            if self.notes:
                self.items.append(self.provider.note("\n".join(self.notes)))
                self.notes = []
            m["turn"] += 1
            self.observe("model_call", turn=m["turn"])
            try:
                resp = self.call_model()
            except providers.ApiError as exc:
                return "error", self.failure_text(exc)
            new_items, calls, reply = self.provider.digest(resp)
            if not calls and not reply.strip() and resp.get("status") != "incomplete":
                # A completed request can still contain nothing; retry without adding an empty assistant turn.
                empty_replies += 1
                if empty_replies >= 3:
                    return "error", "the model returned no text or tool calls in 3 consecutive responses"
                time.sleep(0.2)
                continue
            empty_replies = 0
            self.items.extend(new_items)
            if resp.get("status") == "incomplete":
                self.notes.append("[harness] the model response was cut off: "
                                  f"{json.dumps(resp.get('incomplete_details'))}")
            if reply:
                self.journal("assistant", text=reply)
                if calls:
                    self.observe("reply", text=reply)   # running commentary before the tool calls
            for k, call in enumerate(calls, 1):
                name = call.get("name")
                try:
                    args = json.loads(call.get("arguments") or "{}")
                except json.JSONDecodeError as exc:
                    args, result = {}, f"{name}: arguments are not valid JSON ({exc})"
                else:
                    result = tools.invalid_arguments(name, args)
                m["tool_calls"] = int(m["tool_calls"]) + 1
                self.journal("tool_call", tool=name, args=json.dumps(args, ensure_ascii=False))
                self.observe("tool_start", name=name, command=args.get("command") if name == "bash" else None,
                             args=args)
                if result is None:
                    try:
                        result = self.run_tool(name, args, k)
                    except KeyboardInterrupt:
                        raise
                    except Exception as exc:  # noqa: BLE001  -- a tool error is the model's to see, not a crash
                        result = f"{name}: the tool call failed ({exc.__class__.__name__}: {exc})"
                        self.journal("tool_error", tool=name, error=result[:3000])
                self.items.append(self.provider.tool_result(call.get("call_id"), result))
                self.observe("tool_end", name=name, result=result)
            self.load_transcript_if_edited()   # edited through bash during this turn: keep the edit
            if self.cfg.get("status_line", True):
                self.notes.append(self.status_line())
            self.save_transcript()
            self.save_meta()
            self.log(self.status_line()[10:] + f" | {len(calls)} tool calls | {len(self.items)} items")
            if not calls and resp.get("status") != "incomplete":
                return ("replied" if self.interactive else "done"), reply

    @staticmethod
    def failure_text(exc: providers.ApiError) -> str:
        if exc.status == 0:
            return exc.body
        if exc.status == 401:
            return f"the API did not accept the key (HTTP 401): {exc.body[:1000]}"
        return f"the API answered HTTP {exc.status}: {exc.body[:2000]}"

    def workdir(self) -> Path:
        return Path(str(self.cfg.get("workdir") or self.h))

    def ask(self, text: str) -> None:
        """Append one message from the person: the context block on a session's first message, and the images the
        message names. A new session's first message is the only one with the block, as in the full harness."""
        found, problems = images.find_images(text, self.workdir(),
                                             int(self.cfg.get("image_max_bytes") or 4_000_000))
        for problem in problems:
            self.observe("notice", text=f"[harness] {problem}")
        if found:
            self.observe("notice", text="[harness] attached " + ", ".join(str(p) for p, _ in found))
        context = skills.context_block(self.workdir()) if self.fresh else ""
        self.fresh = False
        self.items.append(self.provider.user(context + text, [part for _, part in found]))
        self.journal("user", text=text, images=len(found))

    def submit(self, text: str) -> tuple[str, str]:
        """Add the person's message and run one turn. Returns (status, summary or reply text)."""
        self.load_transcript_if_edited()
        if self.notes:
            self.items.append(self.provider.note("\n".join(self.notes)))
            self.notes = []
        self.ask(text)
        self.meta["status"] = "running"
        self.save_transcript()
        status, summary = self.run_turn()
        self.meta["status"] = "idle" if status in ("replied", "done") else status
        self.save_meta()
        return status, summary

    def run_headless(self, task: str | None = None) -> int:
        """Work on *task* (or task.md) until the model replies without a tool call. A resumed session takes the task
        as its next message; a new one starts from it."""
        resumed = self.start()
        if resumed:
            if task is not None:
                self.ask(task)
                self.save_transcript()
        else:
            if task is None:
                tf = self.h / "task.md"
                task = tf.read_text(encoding="utf-8") if tf.exists() else "No task given."
            self.ask(task)
            self.save_transcript()
        self.log(f"start: model={self.cfg.get('model')} workdir={self.cfg.get('workdir')}")
        try:
            status, summary = self.run_turn()
        except KeyboardInterrupt:
            self.interrupted()
            return 130
        self.finish(status, summary)
        return 1 if status == "error" else 0

    def finish(self, status: str, summary: str) -> None:
        self.meta["status"] = status
        self.meta["finish_summary"] = summary
        (self.log_dir / "result.md").write_text(f"# {status}\n\n{summary}\n", encoding="utf-8")
        self.journal("finish", status=status, summary=summary[:2000])
        self.save_transcript()
        self.save_meta()
        self.log(f"finished: {status} after {self.meta['turn']} turns")

    # ---- interruption ---------------------------------------------------------------------------------------- #
    def interrupted(self) -> None:
        """Close tool calls left without a result so the transcript stays valid."""
        for call_id in self.provider.open_calls(self.items):
            self.items.append(self.provider.tool_result(call_id, "[interrupted by the user before this finished]"))
        self.notes.append("[harness] the user interrupted the previous turn.")
        self.journal("interrupt")
        self.meta["status"] = "idle"
        self.save_transcript()
        self.save_meta()


HELP = """commands:
  /quit            exit
  /status          turn and token counters
  /skills          list the skills this session is told about
  /transcript      show the transcript file path
  /help            this text
Any other /name that is a skill is sent as the message that asks for it. Anything else goes to the model."""


def run_interactive(agent: Agent, renderer: PlainRenderer) -> int:
    resumed = agent.start()
    agent.observer = renderer
    renderer.banner(agent, resumed)
    while True:
        try:
            line = input("> ")
        except EOFError:
            print()
            return 0
        except KeyboardInterrupt:
            print()                     # Ctrl-C at the prompt clears the line; it does not end the session
            continue
        text = line.strip()
        if not text:
            continue
        if text in ("/quit", "/exit", "/q"):
            return 0
        if text == "/help":
            print(HELP)
            continue
        if text == "/status":
            print(agent.status_line())
            continue
        if text == "/transcript":
            print(agent.h / "transcript.json")
            continue
        if text == "/skills":
            print(skills.describe(agent.workdir()))
            continue
        try:
            status, summary = agent.submit(skills.expand(agent.workdir(), text) or text)
        except KeyboardInterrupt:
            agent.interrupted()
            renderer("notice", {"text": "[interrupted]"})
            continue
        if status == "error":
            renderer("error", {"text": summary})
        elif summary.strip():
            renderer("reply", {"text": summary})


def parse_args(argv: list[str] | None) -> argparse.Namespace:
    p = argparse.ArgumentParser(prog="mini", description="A minimal agent loop with one tool, bash.")
    p.add_argument("task", nargs="?", help="a task to run headless (like -p)")
    p.add_argument("-p", "--print", dest="task_print", metavar="TASK", help="run one task headless")
    p.add_argument("--resume", metavar="ID", help="resume the session whose id starts with ID")
    p.add_argument("-c", "--continue", dest="cont", action="store_true",
                   help="continue the latest session started in this directory")
    p.add_argument("--model", help="model name for a new session")
    p.add_argument("--api-base", help="Responses API base URL for a new session")
    p.add_argument("--workdir", help="working directory for bash in a new session")
    p.add_argument("--sessions", action="store_true", help="list sessions and exit")
    p.add_argument("--skills", action="store_true", help="list the skills a session here is told about and exit")
    p.add_argument("--version", action="version", version=VERSION)
    return p.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    cwd = Path.cwd()
    if args.skills:
        print(skills.describe(Path(args.workdir) if args.workdir else cwd))
        return 0
    if args.sessions:
        for row in session.all_sessions():
            print(f"{row['id']}  {row.get('cwd', '')}  {row['turns']} turns")
        return 0
    d: Path | None = None
    if args.resume or args.cont:
        d = session.find(args.resume) if args.resume else session.latest(cwd)
        if args.resume and d is None:
            print(f"no single session matches {args.resume!r} (see --sessions)", file=sys.stderr)
            return 2
        if args.cont and d is None:
            print("no earlier session in this directory; starting a new one", file=sys.stderr)
        elif any((args.model, args.api_base, args.workdir)):
            print("model, api_base and workdir apply to new sessions only; the session keeps its own settings",
                  file=sys.stderr)
    task = args.task_print if args.task_print is not None else args.task
    if task is not None and task.strip() == "-":
        task = sys.stdin.read()
    if d is None:
        d = session.create(cwd, interactive=task is None)
        cfg = session.read_json(d / "config.json", {})
        for key, value in (("model", args.model), ("api_base", args.api_base), ("workdir", args.workdir)):
            if value:
                cfg[key] = value
        session.write_json(d / "config.json", cfg)
    d = Path(d)
    agent = Agent(d, interactive=task is None)
    if task is not None:
        (d / "task.md").write_text(task if task.strip() == "-" else task + "\n", encoding="utf-8")
        renderer = PlainRenderer(sys.stderr, show_output=True, show_reply=False)
        agent.observer = renderer
        try:
            rc = agent.run_headless()
        except BaseException:  # noqa: BLE001
            tb = traceback.format_exc()
            agent.log("crash:\n" + tb)
            (agent.state_dir / "last_error.txt").write_text(tb, encoding="utf-8")
            return 1
        if agent.meta.get("finish_summary"):
            print(clean(agent.meta["finish_summary"]), file=sys.stdout if rc == 0 else sys.stderr)
        return rc
    try:
        return run_interactive(agent, PlainRenderer())
    except BaseException:  # noqa: BLE001
        tb = traceback.format_exc()
        agent.log("crash:\n" + tb)
        (agent.state_dir / "last_error.txt").write_text(tb, encoding="utf-8")
        print(tb, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
