"""Drive one app-owned transcript and always reap its PTY process group."""
import base64
import contextlib
import fcntl
import os
import pty
import re
import select
import shutil
import signal
import struct
import sys
import termios
import time

import pyte

KEYS = {
    "up": b"\x1b[5~",
    "down": b"\x1b[6~",
    "copy": b"\x1b[15~",
    "step": b"\x1b[17~",
    "end": b"\x1b[18~",
    "submit": b"\x13",
    "quit": b"\x1b[21~",
}


class Screen(pyte.Screen):
    def write_process_input(self, data):
        self.send(data.encode())


class Terminal:
    def __init__(self, argv, env=None):
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            try:
                self.set_size(19, 68, fd=0)
                os.execve(argv[0], argv, {**os.environ, "TERM": "xterm-256color", **(env or {})})
            finally:
                os._exit(127)
        self.screen = Screen(68, 19)
        self.screen.send = self.send
        self.stream = pyte.ByteStream(self.screen)
        self.output = bytearray()

    def set_size(self, rows, cols, fd=None):
        fcntl.ioctl(self.fd if fd is None else fd, termios.TIOCSWINSZ,
                    struct.pack("HHHH", rows, cols, 0, 0))

    def resize(self, rows, cols):
        self.screen.resize(lines=rows, columns=cols)
        self.set_size(rows, cols)

    def send(self, data):
        os.write(self.fd, data)

    def key(self, name):
        self.send(KEYS[name])

    def pump(self, *, closing=False):
        if select.select([self.fd], [], [], 0.05)[0]:
            try:
                chunk = os.read(self.fd, 65536)
            except OSError as error:
                if closing:
                    return
                raise AssertionError(f"client exited early: {self.output[-1000:]!r}") from error
            if not chunk:
                if closing:
                    return
                raise AssertionError("client closed the PTY before the expected frame")
            self.output.extend(chunk)
            self.stream.feed(chunk)

    def wait(self, description, predicate):
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            self.pump()
            if predicate():
                return
        raise AssertionError(
            description + "\n" + "\n".join(self.screen.display) + f"\nWire tail: {self.output[-500:]!r}"
        )

    def show(self, *tokens):
        self.wait(repr(tokens), lambda: all(s in "\n".join(self.screen.display) for s in tokens))

    def wait_exit(self):
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            result = os.waitid(os.P_PID, self.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT)
            if result is not None:
                assert result.si_code == os.CLD_EXITED and result.si_status == 0, result
                return
            self.pump(closing=True)
            time.sleep(0.02)
        restored = b"\x1b[?1049l" in self.output
        raise AssertionError(f"client did not exit on F10 (left alternate screen: {restored})")

    def close(self):
        try:
            with contextlib.suppress(ProcessLookupError):
                os.killpg(self.pid, signal.SIGKILL)
            # Covers a child that has not reached setsid/exec yet.
            with contextlib.suppress(ProcessLookupError):
                os.kill(self.pid, signal.SIGKILL)
            os.waitpid(self.pid, 0)
        finally:
            os.close(self.fd)


def clipboard(term, expected):
    payload = base64.b64encode(expected)
    try:
        term.wait("clipboard request", lambda: re.search(
            rb"\x1b\]52;[cp]?;" + re.escape(payload) + rb"(?:\x07|\x1b\\)", term.output,
        ))
    except AssertionError as error:
        seen = re.findall(rb"\x1b\]52;[cp]?;([A-Za-z0-9+/=]+)(?:\x07|\x1b\\)", term.output)
        raise AssertionError(f"{error}\nClipboard: {[base64.b64decode(s) for s in seen]!r}") from None


def select_text(term, start, end):
    def locate(word, last=False):
        y, row = next((i, row) for i, row in enumerate(term.screen.display, 1) if word in row)
        return row.index(word) + (len(word) if last else 1), y

    x, y = locate(start)
    end_x, end_y = locate(end, last=True)
    term.send(f"\x1b[<0;{x};{y}M\x1b[<32;{end_x};{end_y}M\x1b[<0;{end_x};{end_y}m".encode())


def check(argv, *, selection=False):
    term = Terminal([*argv, "--step"])
    try:
        term.show("LIVE", "Example")
        term.send(b"draft-one")
        term.show("draft-one")
        term.key("up")
        term.key("up")
        term.show("Copy this example", "def greet(name):", "draft-one")
        code = b'def greet(name):\n    return f"Hello, {name}!"'
        if selection:
            select_text(term, "def greet(name):", 'return f"Hello, {name}!"')
        term.key("copy")
        clipboard(term, code if selection else code + b"\n")
        term.key("step")
        term.show("LIVE 2", "Copy this example", "draft-one")
        if selection:
            select_text(term, "greet", "greet")
            term.key("copy")
            clipboard(term, b"greet")
        term.resize(23, 52)
        term.show("Copy this example", "draft-one")
        term.send(b"\rsecond-line")
        term.show("draft-one", "second-line")
        term.key("end")
        term.show("still open", "draft-one", "second-line")
        term.key("step")
        term.show("fence completed", "LIVE 3", "draft-one", "second-line")
        term.key("submit")
        term.show("SUBMITTED", "draft-one", "second-line")
        print("PASS: history, clipboard request, append while reading, resize, and multiline submit",
              flush=True)
        term.key("quit")
        term.wait_exit()
    finally:
        term.close()
    print("PASS: client exited normally")


if __name__ == "__main__":
    def interrupted(signum, _frame):
        raise SystemExit(128 + signum)

    for sig in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, interrupted)
    args = sys.argv[1:]
    selection = bool(args and args[0] == "--selection")
    if selection:
        args.pop(0)
    executable = shutil.which(args[0]) if args else None
    if not executable:
        sys.exit(f"usage: {sys.argv[0]} [--selection] CLIENT [ARGS...]")
    check([executable, *args[1:]], selection=selection)
