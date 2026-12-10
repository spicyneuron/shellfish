# /// script
# requires-python = ">=3.11"
# dependencies = ["textual==8.2.8"]
# ///
"""Scout an app-owned transcript using Textual's own widgets."""
import argparse
from pathlib import Path
from typing import ClassVar

from textual.app import App, ComposeResult
from textual.binding import Binding
from textual.containers import VerticalScroll
from textual.widgets import Markdown, Static, TextArea


class Transcript(App):
    CSS = """
    #history { height: 1fr; }
    #draft { height: 3; border: none; padding: 0 1; }
    #status { height: 1; }
    Markdown { margin: 0 1; }
    """
    BINDINGS: ClassVar[list[Binding]] = [
        Binding("pageup", "browse(-1)", priority=True),
        Binding("pagedown", "browse(1)", priority=True),
        Binding("f2", "first", priority=True),
        Binding("f5", "copy_selection", priority=True),
        Binding("f6", "advance", priority=True),
        Binding("f7", "latest", priority=True),
        Binding("ctrl+s", "submit", priority=True),
        Binding("f10", "quit", priority=True),
    ]

    def __init__(self, source, manual, initial=26):
        super().__init__()
        self.source = source.splitlines()
        self.shown = min(initial, len(self.source))
        self.manual = manual
        self.step = 1

    def compose(self) -> ComposeResult:
        with VerticalScroll(id="history"):
            yield Markdown("\n".join(self.source[:self.shown]), open_links=False)
            yield Static(id="submitted", markup=False)
        yield Static(id="status")
        yield TextArea(id="draft")

    @property
    def history(self):
        return self.query_one("#history", VerticalScroll)

    def on_mount(self):
        self.query_one(TextArea).focus()
        self.history.anchor()
        self.show_status()
        if not self.manual:
            self.set_interval(0.24, self.action_advance)

    def show_status(self):
        mode = "COMPLETE" if self.shown == len(self.source) else f"LIVE {self.step}"
        self.query_one("#status", Static).update(f"{mode}  PgUp/PgDn Browse  F5 Copy  F7 End  ^S Send")

    def action_browse(self, direction):
        history = self.history
        y = history.scroll_y + direction * history.scrollable_content_region.height
        history.scroll_to(y=y, animate=False, immediate=True)

    async def action_advance(self):
        if self.shown == len(self.source):
            return
        start = self.shown
        self.shown = min(self.shown + 3, len(self.source))
        self.step += 1
        await self.query_one(Markdown).append("\n" + "\n".join(self.source[start:self.shown]))
        self.show_status()

    def action_latest(self):
        self.history.scroll_end(animate=False)

    def action_first(self):
        self.history.scroll_to(y=0, animate=False, immediate=True)

    def action_copy_selection(self):
        self.screen.action_copy_text()
        self.query_one(TextArea).focus()

    def action_submit(self):
        draft = self.query_one(TextArea)
        if draft.text:
            self.query_one("#submitted", Static).update("SUBMITTED\n" + draft.text)
            draft.clear()
            self.call_after_refresh(self.action_latest)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--fixture", type=Path, default=Path("spikes/transcript/fixture.md"))
    parser.add_argument("--step", action="store_true")
    parser.add_argument("--initial", type=int, default=26)
    args = parser.parse_args()
    Transcript(args.fixture.read_text(), args.step, max(0, args.initial)).run()
