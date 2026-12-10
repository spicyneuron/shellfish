"""Run a real Shellfish turn in the Textual scout, without implementing parity."""
import argparse
import asyncio
import json
import signal
from contextlib import suppress
from typing import ClassVar

from python import Transcript
from textual.binding import Binding
from textual.widgets import Markdown, Static, TextArea


class Shellfish(Transcript):
    BINDINGS: ClassVar[list[Binding]] = [
        Binding("f3", "deny", priority=True),
        Binding("f4", "cancel", priority=True),
        Binding("f10", "quit", priority=True),
    ]

    def __init__(self, core):
        super().__init__("", True)
        self.core = core
        self.session = None
        self.process = None
        self.turn = None
        self.permission = None
        self.closing = self.cancel_requested = self.core_ready = False
        self.status = "READY"

    def show_status(self):
        self.query_one("#status", Static).update(self.status)

    def action_submit(self):
        draft = self.query_one(TextArea)
        if draft.text and self.turn is None:
            self.cancel_requested = self.core_ready = False
            self.turn = asyncio.create_task(self.run_turn(draft.text))
            draft.clear()

    async def run_turn(self, prompt):
        args = [self.core, "run", "--jsonl"]
        if self.session:
            args.extend(("--session", self.session))
        markdown = self.query_one(Markdown)
        try:
            self.process = await asyncio.create_subprocess_exec(
                *args, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.DEVNULL, limit=1024 * 1024,
            )
            await self.send({"type": "user", "content": [{"type": "text", "text": prompt}]})
            self.status = "RUNNING  F4 Cancel"
            self.show_status()
            async for line in self.process.stdout:
                record = json.loads(line)
                kind = record["type"]
                if kind in ("_session_load", "_session_switch"):
                    self.session = record["path"]
                elif kind == "user":
                    self.core_ready = True
                    if self.cancel_requested:
                        self.action_cancel()
                elif kind == "_assistant_start":
                    await markdown.append("\n\n")
                elif kind == "_assistant_message_delta":
                    await markdown.append(record["text"])
                elif kind == "_tool_permission_request":
                    self.permission = record["id"]
                    self.status = f'Permission: {record["tool"]["name"]}  F3 Deny  F4 Cancel'
                    self.show_status()
                elif kind == "_tool_permission_end":
                    self.permission = None
                    self.status = "RUNNING  F4 Cancel"
                    self.show_status()
                elif kind == "error":
                    await markdown.append("\n\n" + record["user_text"])
            code = await self.process.wait()
            self.status = "CANCELLED" if code == 130 else f"EXIT {code}"
        except (OSError, ValueError, KeyError) as error:
            self.status = f"FAILED: {error}"
        finally:
            if self.process is not None and self.process.returncode is None:
                with suppress(ProcessLookupError):
                    self.process.send_signal(signal.SIGUSR1)
                await self.process.communicate()
            self.process = self.turn = self.permission = None
            self.show_status()
            if self.closing:
                self.exit()

    async def send(self, record):
        if self.process is not None:
            self.process.stdin.write(json.dumps(record).encode() + b"\n")
            await self.process.stdin.drain()

    async def action_deny(self):
        if self.permission is not None:
            await self.send({
                "type": "_tool_permission_response", "id": self.permission, "decision": "deny",
            })

    def action_cancel(self):
        self.cancel_requested = True
        if self.core_ready and self.process is not None and self.process.returncode is None:
            with suppress(ProcessLookupError):
                self.process.send_signal(signal.SIGUSR1)

    def action_quit(self):
        if self.turn is None:
            self.exit()
        else:
            self.closing = True
            self.action_cancel()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("core")
    Shellfish(parser.parse_args().core).run()
