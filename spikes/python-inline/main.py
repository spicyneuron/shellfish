# /// script
# requires-python = ">=3.11"
# dependencies = ["prompt-toolkit==3.0.52"]
# ///
"""Stream one Shellfish turn above an editable inline draft."""
import asyncio
import json
import signal
import sys
import unicodedata
from contextlib import nullcontext

from prompt_toolkit import Application, print_formatted_text
from prompt_toolkit.application import run_in_terminal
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
    tail = ""
    status = "Streaming"
    keys = KeyBindings()

    @keys.add("c-c")
    def quit_app(event):
        event.app.exit()

    app = Application(
        layout=Layout(
            HSplit([
                Window(FormattedTextControl(lambda: tail), height=1),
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
            lambda: print_formatted_text("\n".join(rows), output=app.output)
        )

    async def stream_turn():
        nonlocal tail, status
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
                rows, tail = wrap_rows(tail + event["text"], width)
                if rows:
                    await commit(rows)
                else:
                    app.invalidate()
            code = await proc.wait()
            status = "Turn finished" if code == 0 else f"Turn failed: exit {code}"
        except (OSError, ValueError):
            status = "Turn failed: could not read the turn stream"
        if tail:
            row, tail = tail, ""
            await commit([row])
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
