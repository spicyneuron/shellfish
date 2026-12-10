# /// script
# requires-python = ">=3.11"
# dependencies = ["prompt-toolkit==3.0.52"]
# ///
"""Exercise Shellfish's inline client boundary through prompt_toolkit."""
import asyncio
import json
import os
import re
import shlex
import signal
import sys
import tempfile
import unicodedata
from contextlib import nullcontext
from pathlib import Path

from picker import Picker, header
from prompt_toolkit import Application, print_formatted_text
from prompt_toolkit.application import in_terminal, run_in_terminal
from prompt_toolkit.filters import Condition
from prompt_toolkit.formatted_text import ANSI
from prompt_toolkit.input.vt100 import Vt100Input
from prompt_toolkit.key_binding import KeyBindings
from prompt_toolkit.keys import Keys
from prompt_toolkit.layout import (
    ConditionalContainer,
    FormattedTextControl,
    HSplit,
    Layout,
    Window,
)
from prompt_toolkit.utils import get_cwidth
from prompt_toolkit.widgets import TextArea


class InlineInput(Vt100Input):
    def cooked_mode(self):
        # Printing above the editor must not echo keys into scrollback.
        return nullcontext()


def clean(text):
    return "".join(c for c in text.replace("\t", "    ")
                   if c == "\n" or unicodedata.category(c) != "Cc")


def row_end(text, start, width):
    cells = 0
    for i in range(start, len(text)):
        size = get_cwidth(text[i])
        if i > start and cells + size > width:
            return i
        cells += size
    return len(text)


FENCE = re.compile(r"^( {0,3})(\x60{3,}|~{3,}) *(\S*)")
PROSE = re.compile(r"^ {0,3}(?:#{1,6}|>|[-*+]|[0-9]+[.)]) +"
                   r"|\*\*[^*]+\*\*|\x60[^\x60]+\x60|\[[^]]+\]\([^)]+\)|\|")
CODE = re.compile(r'''"[^"]*"|'[^']*'|//.*|#.*|'''
                  r"\b(?:def|class|return|if|else|for|import|package|func|var|const|let"
                  r"|true|false|null)\b|\b[0-9]+\b")


def style(text, sgr):
    return f"\x1b[{sgr}m{text}\x1b[0m"


class Markdown:
    def __init__(self):
        self.tail = self.fence = self.language = self.comment = ""
        self.continued = False

    def row(self, row, *, end=False, commit=False):
        if not self.continued and end and (mark := FENCE.match(row)):
            if not self.fence:
                self.fence, self.language = mark[2], mark[3]
                return style(row, "36")
            if mark[2].startswith(self.fence) and not row[mark.end(2):].strip():
                self.fence = self.language = self.comment = ""
                return style(row, "36")
        if not self.fence:
            return PROSE.sub(
                lambda m: m[0] if self.continued and m[0].endswith(" ") else style(m[0], "1;36"),
                row,
            )

        comment = self.comment
        opener, closer = {
            "go": ("/*", "*/"), "js": ("/*", "*/"), "javascript": ("/*", "*/"),
            "ts": ("/*", "*/"), "typescript": ("/*", "*/"),
            "py": ('"""', '"""'), "python": ('"""', '"""'),
        }.get(self.language, ("", ""))
        out = []
        while row:
            if comment:
                end = row.find(comment)
                if end < 0:
                    out.append(style(row, "32"))
                    break
                end += len(comment)
                out.append(style(row[:end], "32"))
                row, comment = row[end:], ""
                continue
            end = row.find(opener) if opener else -1
            out.append(CODE.sub(
                lambda m: style(m[0], "32" if m[0].startswith(('"', "'", "#", "//")) else "35"),
                row if end < 0 else row[:end],
            ))
            if end < 0:
                break
            out.append(style(opener, "32"))
            row, comment = row[end + len(opener):], closer
        if commit:
            self.comment = comment
        return "".join(out)

    def feed(self, text, width, final=False):
        lines = (self.tail + clean(text)).split("\n")
        self.tail = ""
        rows = []
        for i, line in enumerate(lines):
            start = 0
            while (end := row_end(line, start, width)) < len(line):
                space = line.rfind(" ", start, end)
                if not self.fence and space > start and line[end] != " ":
                    end = space + 1
                rows.append(self.row(line[start:end], commit=True))
                self.continued = True
                start = end
            line = line[start:]
            if i < len(lines) - 1 or final:
                if line or i < len(lines) - 1:
                    rows.append(self.row(line, end=True, commit=True))
                self.continued = False
            else:
                self.tail = line
        return rows


async def events(out):
    pending = b""
    while chunk := await out.read(65536):
        *lines, pending = (pending + chunk).split(b"\n")
        for line in lines:
            yield json.loads(line)
    if pending:
        raise ValueError("incomplete event")


def user(text):
    return {"type": "user", "content": [{"type": "text", "text": text}]}


def execution_text(record):
    text = record.get("user_text", record.get("name", ""))
    if access := record.get("sandbox_access"):
        text += f" [sandbox access {access}]"
    return text


def permission_rows(p, review):
    access = p["access"]
    unrestricted = access.get("unrestricted", False)
    description = "Unrestricted (this call only)" if unrestricted else " ".join(
        f"{key} {json.dumps(value, ensure_ascii=False)}" for key, value in sorted(access.items())
        if key != "unrestricted" and value
    )
    choices = "[a]pprove [d]eny [s]top" + ("" if unrestricted else " [t]his session")
    rows = [
        "Permission: " + p["tool"]["name"],
        "Operation: " + json.dumps(p["tool"]["input"], ensure_ascii=False),
        "Access: " + description,
        choices,
        f'Default: {p.get("decision", "deny")} ({p["timeout"]} s)',
    ]
    if review or p.get("reason"):
        rows.append(f'{review} {p.get("reason", "")}')
    return rows


class Client:
    def __init__(self, shellfish, path, prompt):
        self.shellfish = str(Path(shellfish).absolute())
        self.path = path
        self.initial = None if prompt == "--pick" else prompt
        self.cwd = Path.cwd().resolve()
        self.update_cwd()
        self.picker = Picker(self.cwd) if prompt == "--pick" else None
        self.picker_at_launch = self.picker is not None
        self.draft = TextArea(height=3, get_line_prefix=lambda line, wrap: "> ")
        self.markdown = Markdown()
        self.live = []
        self.opening = False
        self.status = "Ready"
        self.queue = []
        self.steer = ""
        self.cancelled = self.immediate = self.loading = self.running = self.quitting = False
        self.switched = False
        self.switch_draft = None
        self.switch_notice = ""
        self.permission = None
        self.review = self.preview = self.execution_id = ""
        self.commands, self.completions = [], []
        self.completion_index = -1
        self.completing = False
        self.draft.buffer.on_text_changed += self.clear_completions
        self.draft.buffer.on_cursor_position_changed += self.clear_completions
        self.proc = None
        self.pending_signal = None
        self.exit_code = 0
        self.picker_control = FormattedTextControl(self.picker_text, focusable=True)
        self.app = Application(
            layout=Layout(HSplit([
                ConditionalContainer(Window(self.picker_control), Condition(lambda: self.picker is not None)),
                ConditionalContainer(HSplit([
                    Window(FormattedTextControl(self.tail), height=1),
                    Window(FormattedTextControl(self.status_text), height=1),
                    ConditionalContainer(
                        Window(FormattedTextControl(self.preview_text), dont_extend_height=True),
                        Condition(lambda: bool(self.preview or self.permission or self.completions)),
                    ),
                    self.draft,
                ]), Condition(lambda: self.picker is None)),
            ]), focused_element=self.picker_control if self.picker is not None else self.draft),
            input=InlineInput(sys.stdin),
            key_bindings=self.bindings(),
            full_screen=False,
            erase_when_done=True,
        )

    def update_cwd(self):
        if self.path:
            try:
                if cwd := header(self.path).get("cwd"):
                    self.cwd = Path(cwd).expanduser().resolve()
            except (OSError, ValueError):
                pass

    @property
    def width(self):
        return max(2, self.app.output.get_size().columns - 1)

    def clip(self, text):
        text = clean(text.replace("\n", " "))
        end = row_end(text, 0, self.width - 1)
        return text[:end] + "…" if end < len(text) else text

    def tail(self):
        # Resize can leave a wider uncommitted row until another delta arrives.
        tail = self.markdown.tail
        return ANSI(self.markdown.row(tail[:row_end(tail, 0, self.width)]))

    def status_text(self):
        queue = f" | Queued {len(self.queue)}" if self.queue else ""
        return self.clip(self.status + queue)

    def preview_text(self):
        if self.permission:
            rows = permission_rows(self.permission, self.review)
        else:
            rows = [self.preview] if self.preview else []
            if self.completions:
                rows.append("Completions: " + " ".join(self.completions))
        return "\n".join(map(self.clip, rows))

    def picker_text(self):
        if self.picker is None:
            return ""
        return "\n".join(map(self.clip, self.picker.view(self.app.output.get_size().rows)))

    def set_draft(self, text):
        self.draft.text = text
        self.draft.buffer.cursor_position = len(text)

    def clear_completions(self, _):
        if not self.completing:
            self.completions = []

    def complete(self, backwards):
        if not self.completions:
            prefix = self.draft.text
            if not prefix.startswith("/") or any(c.isspace() for c in prefix):
                return
            names = {"/queue", "/quit", "/resume", "/verbose", *self.commands}
            self.completions = sorted(n for n in names if n.startswith(prefix))
            self.completion_index = -1
            if len(self.completions) != 1:
                return
        if backwards and self.completion_index < 0:
            self.completion_index = 0
        self.completion_index = (self.completion_index + (-1 if backwards else 1)) % len(self.completions)
        self.completing = True
        try:
            self.set_draft(self.completions[self.completion_index])
        finally:
            self.completing = False

    def send(self, value):
        if self.proc and self.proc.stdin and not self.proc.stdin.is_closing():
            try:
                self.proc.stdin.write((json.dumps(value) + "\n").encode())
                return True
            except (OSError, ValueError):
                pass
        return False

    def interrupt(self, sig, quit_after=False):
        if quit_after or not self.running or self.loading:
            self.exit_code = 128 + (signal.SIGINT if sig == signal.SIGUSR1 else sig)
        if not self.running or self.loading:
            self.app.exit()
            return
        self.quitting |= quit_after
        if self.cancelled:
            return
        self.cancelled, self.status = True, "Cancelling"
        if self.proc is None:
            self.pending_signal = sig
        else:
            self.signal_process(sig)
        self.app.invalidate()

    def signal_process(self, sig):
        try:
            self.proc.send_signal(sig)
        except ProcessLookupError:
            pass

    def bindings(self):
        keys = KeyBindings()
        editing = Condition(lambda: self.picker is None and self.permission is None and not self.loading)
        permission = Condition(lambda: self.permission is not None)
        picker = Condition(lambda: self.picker is not None)

        @keys.add("tab", filter=editing)
        def complete(event):
            self.complete(False)

        @keys.add("s-tab", filter=editing)
        def complete_back(event):
            self.complete(True)

        @keys.add("escape", filter=editing & Condition(lambda: bool(self.completions)))
        def close_drawer(event):
            self.completions = []

        @keys.add("c-c")
        def cancel(event):
            if self.picker is not None:
                self.close_picker()
            else:
                self.interrupt(signal.SIGUSR1)

        @keys.add("c-o", filter=editing)
        def newline(event):
            self.draft.buffer.insert_text("\n")

        @keys.add("c-g", filter=editing)
        def edit(event):
            command = os.environ.get("VISUAL") or os.environ.get("EDITOR") or "vi"
            self.app.create_background_task(self.external(command, self.draft.text, edit=True))

        @keys.add("enter", filter=editing)
        def submit(event):
            text = self.draft.text
            if not text:
                return
            self.set_draft("")
            if self.running:
                self.queue.append(text)
            else:
                self.start(text)

        @keys.add("c-x", filter=editing, eager=True)
        def send_now(event):
            if self.draft.text:
                self.queue.insert(0, self.draft.text)
                self.set_draft("")
            if not self.queue:
                return
            if self.running:
                self.immediate = True
                self.interrupt(signal.SIGUSR1)
            else:
                self.start(self.queue.pop(0))

        @keys.add("c-]", filter=editing, eager=True)
        def steer(event):
            if (not self.cancelled and not self.steer and self.draft.text
                    and self.send(user(self.draft.text))):
                self.steer = self.draft.text
                self.set_draft("")

        @keys.add(Keys.BracketedPaste, filter=editing)
        def paste(event):
            self.draft.buffer.insert_text(event.data.replace("\r\n", "\n").replace("\r", "\n"))

        @keys.add(Keys.Any, filter=permission)
        def permission_key(event):
            key = event.data
            if key == "s":
                self.interrupt(signal.SIGUSR1)
                return
            if key == "t" and self.permission["access"].get("unrestricted"):
                return
            decision = {"a": "approve", "d": "deny", "t": "approve_session"}.get(key, "hold")
            self.send({"type": "_tool_permission_response", "id": self.permission["id"],
                       "decision": decision})

        @keys.add(Keys.BracketedPaste, filter=permission | picker)
        def ignore_paste(event):
            pass

        for key in ("up", "down", "left", "right", "enter", *"0123456789"):
            def move(event, key=key):
                path = self.picker.key(key, self.app.output.get_size().rows)
                if path:
                    self.path, self.picker = path, None
                    self.picker_at_launch = False
                    self.app.layout.focus(self.draft)
                    self.load()

            keys.add(key, filter=picker)(move)

        @keys.add("escape", filter=picker)
        @keys.add("c-d", filter=picker)
        def leave(event):
            self.close_picker()

        return keys

    def close_picker(self):
        if self.picker_at_launch:
            self.app.exit()
        else:
            self.picker = None
            self.app.layout.focus(self.draft)

    async def external(self, command, text, edit=False):
        try:
            with tempfile.NamedTemporaryFile() as file:
                file.write(text.encode())
                file.flush()
                async with in_terminal():
                    with Vt100Input.cooked_mode(self.app.input):
                        proc = await asyncio.create_subprocess_exec(*shlex.split(command), file.name)
                        status = await proc.wait()
                if edit and status == 0:
                    self.set_draft(Path(file.name).read_bytes().decode())
        except (OSError, ValueError) as err:
            self.status = str(err)
        self.app.invalidate()

    async def page(self, prompt):
        args = prompt.split()
        try:
            target = int(args[1]) if len(args) == 2 else None
            if len(args) > 2 or target is not None and target < 1:
                raise ValueError("invalid record")
            rows = []
            with self.path.open("rb") as file:
                for line_number, line in enumerate(file, 1):
                    if target and target != line_number:
                        continue
                    record = json.loads(line)
                    if record["type"] in ("user", "assistant"):
                        rows.append("User:" if record["type"] == "user" else "Assistant:")
                        for part in record["content"]:
                            if part["type"] in ("text", "reasoning"):
                                rows += Markdown().feed(part["text"], self.width, final=True)
                    else:
                        rows += self.lines(execution_text(record))
            if not rows:
                raise ValueError("missing record")
        except (AttributeError, OSError, ValueError, KeyError):
            await self.commit(self.lines("Cannot view record"))
            return
        await self.external(os.environ.get("PAGER") or "less -R", "\n".join(rows) + "\n")

    async def commit(self, rows):
        if rows:
            await run_in_terminal(
                lambda: print_formatted_text(ANSI("\n".join(rows)), output=self.app.output)
            )
        self.app.invalidate()

    def lines(self, text):
        if not text:
            return []
        rows = []
        for line in clean(text).split("\n"):
            start = 0
            while (end := row_end(line, start, self.width)) < len(line):
                rows.append(line[start:end])
                start = end
            rows.append(line[start:])
        return rows

    def flush(self):
        rows = self.markdown.feed("", self.width, final=True)
        self.markdown = Markdown()
        return rows

    def delta(self, kind, text):
        rows = []
        if not self.live or self.live[-1][0] != kind:
            rows += self.flush()
            self.live.append([kind, ""])
            if kind == "reasoning":
                rows.append("Reasoning:")
        self.live[-1][1] += text
        return rows + self.markdown.feed(text, self.width)

    def assistant(self, record):
        rows = [] if self.opening else ["Assistant:"]
        index = 0
        for part in record.get("content", []):
            kind = part["type"]
            if kind not in ("text", "reasoning"):
                continue
            text = part["text"]
            if index < len(self.live):
                drawn_kind, drawn = self.live[index]
                if kind != drawn_kind or not text.startswith(drawn) or (
                    index < len(self.live) - 1 and text != drawn
                ):
                    return self.uncertain()
                if index == len(self.live) - 1:
                    rows += self.markdown.feed(text[len(drawn):], self.width)
            else:
                rows += self.delta(kind, text)
            index += 1
        if index < len(self.live):
            return self.uncertain()
        self.live, self.opening = [], False
        return rows + self.flush()

    def uncertain(self):
        self.live, self.opening, self.markdown = [], False, Markdown()
        self.switched = True
        self.switch_notice = "Live stream disagreed. Replayed durable history."
        return []

    def project(self, record):
        kind = record["type"]
        if kind == "_session_switch":
            self.path, self.switched = Path(record["path"]), True
            self.switch_draft = record.get("draft")
            self.live, self.opening, self.markdown = [], False, Markdown()
        elif kind == "_session_load":
            self.path = Path(record["path"])
        elif kind == "_tool_permission_request":
            self.permission = record
            self.review = "Reviewer: checking" if record.get("reviewing") else ""
        elif self.permission and record.get("id") == self.permission["id"]:
            if kind == "_tool_permission_review":
                self.review = f'Reviewer: {record.get("decision", "")} {record.get("reason", "")}'
            elif kind == "_tool_permission_update":
                self.permission.update(decision=record["decision"], timeout=record["timeout"])
            elif kind == "_tool_permission_end":
                self.permission = None
        if self.switched:
            if kind == "_notice":
                self.switch_notice = record["user_text"]
            return []
        if kind == "session":
            self.commands = ["/" + Path(path).name for path in record.get("profile", {}).get("commands", [])]
        if kind == "_assistant_start":
            self.opening = True
            return ["Assistant:"]
        if kind in ("_assistant_message_delta", "_assistant_reasoning_delta"):
            return self.delta("reasoning" if "reasoning" in kind else "text", record["text"])
        if kind == "assistant":
            return self.assistant(record)
        if kind == "user":
            prompt = "".join(part["text"] for part in record["content"] if part["type"] == "text")
            if self.steer == prompt:
                self.steer = ""
            return [self.clip("User: " + prompt)]
        if kind == "_execution_start":
            self.execution_id, self.preview = record["id"], execution_text(record).replace("\n", " ")
        if kind in ("tool_result", "hook_result", "command_context", "_notice", "error"):
            if self.execution_id == record.get("id", ""):
                self.execution_id = self.preview = ""
            return self.lines(execution_text(record))
        return []

    def load(self):
        self.update_cwd()
        self.running = self.loading = True
        self.status = "Loading session"
        self.app.create_background_task(self.replay())

    async def replay(self):
        error = None
        try:
            await self.commit(self.lines(f"Session: {self.path}"))
            with self.path.open("rb") as file:
                for line in file:
                    if not line.endswith(b"\n"):
                        raise ValueError("incomplete session")
                    await self.commit(self.project(json.loads(line)))
        except (OSError, ValueError, KeyError) as err:
            error = err
        await self.done(0, error)

    def start(self, prompt):
        if prompt == "/resume":
            self.picker = Picker(self.cwd)
            self.app.layout.focus(self.picker_control)
            return
        if prompt.split()[:1] in (["/verbose"], ["/v"]):
            self.app.create_background_task(self.page(prompt))
            return
        if prompt == "/quit":
            self.app.exit()
            return
        if prompt == "/queue":
            self.app.create_background_task(self.commit(self.lines("Enter queues. Ctrl+X sends now.")))
            return
        self.running = True
        self.cancelled = self.immediate = False
        self.status = "Streaming"
        self.app.create_background_task(self.turn(prompt))

    async def turn(self, prompt):
        args = ["run", "--jsonl"]
        parts = prompt.split(maxsplit=1)
        command = self.path and parts and parts[0] in self.commands
        if command:
            args = ["command", str(self.path), parts[0][1:], parts[1] if len(parts) > 1 else ""]
        elif self.path:
            args += ["--session", str(self.path)]
        error = None
        code = 1
        try:
            self.proc = await asyncio.create_subprocess_exec(
                self.shellfish, *args, cwd=self.cwd,
                stdin=asyncio.subprocess.DEVNULL if command else asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
            )
            if self.pending_signal:
                self.signal_process(self.pending_signal)
                self.pending_signal = None
            if not command:
                self.send(user(prompt))
            async for record in events(self.proc.stdout):
                await self.commit(self.project(record))
            code = await self.proc.wait()
        except (OSError, ValueError, KeyError) as err:
            error = err
        finally:
            if self.proc and self.proc.returncode is None:
                self.signal_process(signal.SIGTERM)
                await self.proc.communicate()
            self.proc = None
        await self.done(code, error)

    async def done(self, code, error):
        if self.quitting:
            self.app.exit()
            return
        if error:
            self.markdown = Markdown()
            self.queue = []
            if not self.loading:
                self.switch_notice = "Live stream interrupted. Replayed durable history."
        else:
            await self.commit(self.flush())
        self.live, self.opening = [], False
        self.permission, self.preview, self.execution_id = None, "", ""
        if self.steer:
            self.set_draft(self.steer + ("\n" + self.draft.text if self.draft.text else ""))
            self.steer = ""
        if self.switched or (error and not self.loading and self.path):
            self.switched = False
            self.load()
            return
        if self.loading:
            self.loading = False
            await self.commit(self.lines(self.switch_notice))
            self.switch_notice = ""
            if self.switch_draft is not None:
                self.set_draft(self.switch_draft)
                self.switch_draft = None
        self.running = False
        self.status = ("Turn failed: " + str(error) if error else
                       "Cancelled." if code == 130 else
                       f"Turn failed: exit {code}" if code else "Turn finished")
        if not error and (code == 0 or code == 130 and self.immediate):
            if self.initial:
                prompt, self.initial = self.initial, None
                self.start(prompt)
            elif self.queue:
                self.start(self.queue.pop(0))
        if code not in (0, 130):
            self.queue = []
        self.app.invalidate()

    def begin(self):
        if self.picker is not None:
            return
        if self.path:
            self.load()
        elif self.initial:
            prompt, self.initial = self.initial, None
            self.start(prompt)

    async def run(self):
        loop = asyncio.get_running_loop()
        signals = (signal.SIGTERM, signal.SIGHUP, signal.SIGINT)
        for sig in signals:
            loop.add_signal_handler(sig, self.interrupt, sig, True)
        try:
            await self.app.run_async(pre_run=self.begin, handle_sigint=False)
        finally:
            for sig in signals:
                loop.remove_signal_handler(sig)
            if self.proc and self.proc.returncode is None:
                self.signal_process(signal.SIGTERM)
                await self.proc.communicate()
        return self.exit_code


if __name__ == "__main__":
    args = sys.argv[1:]
    path = None
    if len(args) >= 2 and args[0] == "--session":
        path, args = Path(args[1]).absolute(), args[2:]
    if not 1 <= len(args) <= 2:
        sys.exit("usage: main.py [--session FILE] SHELLFISH [--pick | PROMPT]")
    sys.exit(asyncio.run(Client(args[0], path, args[1] if len(args) == 2 else None).run()))
