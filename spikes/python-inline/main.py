# /// script
# requires-python = ">=3.11"
# dependencies = ["prompt-toolkit==3.0.52"]
# ///
"""Stream one Shellfish turn above an editable inline draft."""
import asyncio
import json
import re
import signal
import sys
import unicodedata
from contextlib import nullcontext

from prompt_toolkit import Application, print_formatted_text
from prompt_toolkit.application import run_in_terminal
from prompt_toolkit.formatted_text import ANSI
from prompt_toolkit.input.vt100 import Vt100Input
from prompt_toolkit.key_binding import KeyBindings
from prompt_toolkit.layout import FormattedTextControl, HSplit, Layout, Window
from prompt_toolkit.utils import get_cwidth
from prompt_toolkit.widgets import TextArea


class InlineInput(Vt100Input):
    def cooked_mode(self):
        # Printing above the editor must not echo keys into scrollback.
        return nullcontext()


def wrap_rows(text, width):
    rows = []
    row = ""
    cells = 0
    for char in text.replace("\t", "    "):
        if char == "\n":
            rows.append(row)
            row, cells = "", 0
        elif unicodedata.category(char) != "Cc":
            size = get_cwidth(char)
            if row and cells + size > width:
                rows.append(row)
                row, cells = "", 0
            row += char
            cells += size
    return rows, row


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
        lines = (self.tail + text).split("\n")
        self.tail = ""
        rows = []
        for i, line in enumerate(lines):
            line = "".join(c for c in line.replace("\t", "    ") if unicodedata.category(c) != "Cc")
            wrapped, _ = wrap_rows(line, width)
            while wrapped:
                row = wrapped[0]
                space = row.rfind(" ")
                if not self.fence and space > 0 and line[len(row)] != " ":
                    row = row[:space + 1]
                rows.append(self.row(row, commit=True))
                self.continued = True
                line = line[len(row):]
                wrapped, _ = wrap_rows(line, width)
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
        yield json.loads(pending)


async def main(shellfish, prompt):
    draft = TextArea(height=3, get_line_prefix=lambda line, wrap: "> ")
    markdown = Markdown()
    status = "Streaming"
    keys = KeyBindings()

    @keys.add("c-c")
    def quit_app(event):
        event.app.exit()

    app = Application(
        layout=Layout(
            HSplit([
                Window(FormattedTextControl(lambda: ANSI(markdown.row(markdown.tail))), height=1),
                Window(
                    FormattedTextControl(lambda: f"{status} | Draft (Ctrl+C quits)"),
                    height=1,
                ),
                draft,
            ]),
            focused_element=draft,
        ),
        input=InlineInput(sys.stdin),
        key_bindings=keys,
        full_screen=False,
        erase_when_done=True,
    )

    async def commit(rows):
        await run_in_terminal(
            lambda: print_formatted_text(ANSI("\n".join(rows)), output=app.output)
        )

    async def stream_turn():
        nonlocal status
        try:
            proc.stdin.write((json.dumps({
                "type": "user",
                "content": [{"type": "text", "text": prompt}],
            }) + "\n").encode())
            await proc.stdin.drain()
            proc.stdin.close()
            async for event in events(proc.stdout):
                if event["type"] != "_assistant_message_delta":
                    continue
                width = max(1, app.output.get_size().columns - 1)
                rows = markdown.feed(event["text"], width)
                if rows:
                    await commit(rows)
                else:
                    app.invalidate()
            code = await proc.wait()
            status = "Turn finished" if code == 0 else f"Turn failed: exit {code}"
        except (OSError, ValueError):
            status = "Turn failed: could not read the turn stream"
        if rows := markdown.feed("", max(1, app.output.get_size().columns - 1), final=True):
            markdown.tail = ""
            await commit(rows)
        app.invalidate()

    proc = await asyncio.create_subprocess_exec(
        shellfish, "run", "--jsonl",
        stdin=asyncio.subprocess.PIPE,
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL,
    )
    try:
        await app.run_async(pre_run=lambda: app.create_background_task(stream_turn()))
    finally:
        if proc.returncode is None:
            try:
                proc.send_signal(signal.SIGUSR1)
            except ProcessLookupError:
                pass
        await proc.communicate()


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit("usage: main.py /path/to/shellfish 'initial prompt'")
    asyncio.run(main(*sys.argv[1:]))
