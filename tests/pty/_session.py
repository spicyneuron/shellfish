"""Shared pty harness for chat scenarios."""
import fcntl
import json
import os
import pty
import re
import select
import signal
import struct
import sys
import tempfile
import termios
import time
import traceback
from pathlib import Path

try:
    import pyte
except ImportError:
    pyte = None

ROWS, COLUMNS = 18, 50

ROOT = Path(__file__).resolve().parent.parent.parent
APP = str(ROOT / "bin" / "shellfish")
TEST_PROVIDER = str(ROOT / "tests" / "fixtures" / "provider")
CSI = re.compile(rb"\x1b\[[0-?]*[ -/]*[@-~]")
OSC = re.compile(rb"\x1b\].*?(?:\x07|\x1b\\)", re.S)

# Use a stable theme instead of host presentation settings.
THEME = {
    "muted": "#8b949e", "divider": "#8b949e",
    "footer": "#8b949e", "prompt": "#8b949e", "prompt_waiting": "#a5d6ff",
    "system": "#d2a8ff",
    "user": "#58a6ff", "agent": "#ffb77a", "activity": "#ffb77a",
    "link": "#58a6ff", "code": "#58a6ff",
    "tool": "#8b949e", "reasoning": "#8b949e",
    "error": "#ff7b72",
    "diff_added": "#7ee787", "diff_added_background": "#12261e",
    "diff_removed": "#ffa198", "diff_removed_background": "#2d1519",
    "permission": "#58a6ff",
}


def assert_terminal_restored(fd, before):
    after = termios.tcgetattr(fd)
    for name in ("ICANON", "ECHO", "ISIG"):
        flag = getattr(termios, name)
        assert after[3] & flag == before[3] & flag, f"{name} was not restored"
    assert after[6][termios.VINTR] == before[6][termios.VINTR], "VINTR was not restored"


def run(label, tests):
    """Run every independent scenario before reporting failures."""
    failures = 0
    for test in tests:
        try:
            test()
        except Exception:
            failures += 1
            print(f"FAIL {test.__name__}")
            traceback.print_exc(file=sys.stdout)
    if failures:
        print(f"FAIL {label}: {failures} of {len(tests)} scenarios")
        sys.exit(1)
    print(f"PASS {label}")


class Session:
    def __init__(self, explicit_session=False, hooks=None, env=None, args=None,
                 session_start=None, session_records=None, commands=None, stdin=None,
                 startup_token=None, executable=APP):
        env_overrides = env or {}
        self.state_home = tempfile.TemporaryDirectory()
        self.project_home = tempfile.TemporaryDirectory(prefix="shellfish-pty.")
        self.project_dir = Path(self.project_home.name)
        self.shellfish_dir = Path(self.state_home.name) / "shellfish"
        config_dir = self.shellfish_dir
        config_dir.mkdir(parents=True)
        profile_dir = config_dir / "profiles"
        profile_dir.mkdir(parents=True)
        model_dir = config_dir / "models"
        model_dir.mkdir(parents=True)
        self.model_file = model_dir / "default.jsonc"
        self.model_file.write_text(json.dumps({
            "provider": TEST_PROVIDER,
            "request": {"model": "fake-model"},
        }))
        self.config_file = profile_dir / "default.jsonc"
        config = {
            "tools": [f"@tools/{tool}"
                      for tool in ("read_file", "write_file", "edit_file", "shell")],
            "commands": [f"@commands/{name}" for name in commands or []],
            "hooks": list(session_start or []),
        }
        if hooks:
            config["hooks"] += [
                name if body is not None else f"@hooks/{name}"
                for name, body in hooks.items()]
            hook_dir = config_dir / "hooks"
            hook_dir.mkdir()
            for name, body in hooks.items():
                if body is None:
                    continue
                component = hook_dir / name
                component.mkdir()
                (component / "manifest.json").write_text(json.dumps({
                    "on": "user_prompt_submit",
                    "user_text": "${output.stderr}",
                }))
                script = component / "run"
                script.write_text(body)
                script.chmod(0o755)
        self.config_file.write_text(json.dumps(config))
        # Avoid an interactive terminal background probe.
        (config_dir / "tui.jsonc").write_text(json.dumps({
            "theme_mode": "dark",
            "theme_light": "theme",
            "theme_dark": "theme",
            "themes": {"theme": THEME},
        }))
        self.explicit_session = (
            Path(self.state_home.name) / "explicit.jsonl"
            if explicit_session
            else None
        )
        if session_records is not None:
            if self.explicit_session is None:
                raise ValueError("session_records requires explicit_session")
            self.explicit_session.write_text(
                "".join(json.dumps(record) + "\n" for record in session_records)
            )
        start, release = os.pipe()
        pid, fd = pty.fork()
        if pid == 0:
            os.close(release)
            os.read(start, 1)
            os.close(start)
            env = os.environ.copy()
            env.pop("NO_COLOR", None)
            env.update(
                TERM="xterm-256color",
                COLUMNS=str(COLUMNS),
                LINES=str(ROWS),
                SF_TEST_PROVIDER_DELAY="0.02",
                SHELLFISH_DIR=str(self.shellfish_dir),
                # A test must not read the developer's home, and zsh sources
                # ~/.zshenv on startup.
                HOME=self.state_home.name,
            )
            env.update(env_overrides)
            os.chdir(self.project_dir)
            argv = [executable]
            if self.explicit_session:
                # Empty paths require --session-out; existing paths resume.
                flag = (
                    "--session"
                    if self.explicit_session.exists()
                    else "--session-out"
                )
                argv.extend([flag, str(self.explicit_session)])
            argv.extend(args or [])
            if stdin is not None:
                # The terminal stays the controlling tty while stdin is a pipe.
                read_end, write_end = os.pipe()
                os.write(write_end, stdin.encode())
                os.close(write_end)
                os.dup2(read_end, 0)
                os.close(read_end)
            os.execve(executable, argv, env)
        self.pid = pid
        self.fd = fd
        os.close(start)
        # A 0x0 window disables wrapping and scrollback flushing.
        fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", ROWS, COLUMNS, 0, 0))
        attrs = termios.tcgetattr(fd)
        attrs[3] |= termios.TOSTOP
        termios.tcsetattr(fd, termios.TCSANOW, attrs)
        self.initial_tty = termios.tcgetattr(fd)
        os.close(release)
        self.output = bytearray()
        self._screen = pyte.Screen(COLUMNS, ROWS) if pyte else None
        self._stream = pyte.ByteStream(self._screen) if self._screen else None
        self._screen_offset = 0
        try:
            if startup_token is None:
                self.wait_ready()
            else:
                self.wait(startup_token)
        except Exception:
            self.close()
            raise

    def pump(self, timeout=0.05):
        ready, _, _ = select.select([self.fd], [], [], timeout)
        if not ready:
            return
        try:
            self.output.extend(os.read(self.fd, 65536))
        except OSError:
            pass

    def wait(self, token, timeout=3):
        encoded = token.encode() if isinstance(token, str) else token
        end = time.monotonic() + timeout
        while encoded not in self.output and time.monotonic() < end:
            self.pump()
        if encoded not in self.output:
            raise AssertionError(f"did not render {token!r}\n{self.visible()[-1500:]}")

    def wait_after(self, start, token, timeout=3, view=None):
        view = view or self.visible
        token = token.decode() if isinstance(token, bytes) else token
        end = time.monotonic() + timeout
        while token not in view(start) and time.monotonic() < end:
            self.pump()
        if token not in view(start):
            raise AssertionError(f"did not render new {token!r}\n{view(start)[-1500:]}")

    def screen(self):
        """Return the rendered screen text, or None without pyte."""
        if self._screen is None:
            return None
        self._stream.feed(bytes(self.output[self._screen_offset:]))
        self._screen_offset = len(self.output)
        return "\n".join(self._screen.display)

    def resize(self, rows, columns):
        if self._screen is not None:
            self.screen()
            self._screen.resize(lines=rows, columns=columns)
        fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, columns, 0, 0))

    def wait_screen(self, start, *tokens, timeout=3):
        """Wait for the tokens to be present together on the rendered screen.

        zle rewrites only the changed part of a line, so a line's full text may
        never appear in the output. Without pyte, search the output after START.
        """
        screen = self.screen()
        if screen is None:
            for token in tokens:
                self.wait_after(start, token, timeout)
            return
        end = time.monotonic() + timeout
        while not all(token in screen for token in tokens):
            if time.monotonic() >= end:
                raise AssertionError(f"did not show {tokens!r}\n{screen}")
            self.pump()
            screen = self.screen()

    def wait_ready(self, start=0, timeout=3):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            visible = self.visible(start)
            if re.search(r"❯\s+─+\s+\S+/\S+\s*$", visible):
                return
            banner = visible.rfind("Project:")
            if banner >= 0 and "❯" in visible[banner:]:
                return
            self.pump()
        raise AssertionError(f"did not render a ready prompt\n{self.visible(start)[-1500:]}")

    def wait_for(self, predicate, description, timeout=5):
        end = time.monotonic() + timeout
        while True:
            if predicate():
                return
            if time.monotonic() >= end:
                raise AssertionError(f"did not observe {description}\n{self.visible()[-1500:]}")
            self.pump()

    def send(self, value):
        os.write(self.fd, value)

    def _stripped(self, start, line_break):
        output = bytes(self.output[start:])
        return OSC.sub(b"", CSI.sub(b"", output)).replace(b"\r", line_break).decode("utf-8", "replace")

    def visible(self, start=0):
        return self._stripped(start, b"\n")

    def typed(self, start=0):
        """Return ZLE keystroke echo without repaint boundaries."""
        return self._stripped(start, b"")

    def wait_session_records(self, count, timeout=3, path=None, parent=None, sibling=None):
        # No path means the app must choose a single session file.
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            paths = (
                [path]
                if path
                else [p for p in sibling.parent.glob("*.jsonl") if p != sibling] if sibling
                else list(parent.parent.glob("*.jsonl")) if parent
                else list(self.shellfish_dir.glob("sessions/**/*.jsonl"))
            )
            if parent:
                paths = [
                    candidate for candidate in paths
                    if (json.loads(candidate.read_text().partition("\n")[0])
                        .get("parent") or {}).get("path") == str(parent)
                ]
            if len(paths) == 1 and paths[0].exists():
                # The writer may still be appending the last record.
                complete = paths[0].read_text().rpartition("\n")[0]
                records = [json.loads(line) for line in complete.splitlines()]
                if len(records) >= count:
                    return paths[0], records
            self.pump(0.02)
        raise AssertionError(f"session did not reach {count} records\n{self.visible()[-1500:]}")

    def close(self):
        try:
            os.kill(self.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        end = time.monotonic() + 1
        while time.monotonic() < end:
            done, _ = os.waitpid(self.pid, os.WNOHANG)
            if done:
                break
            self.pump(0.02)
        else:
            try:
                os.kill(self.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            try:
                os.waitpid(self.pid, 0)
            except ChildProcessError:
                pass
        os.close(self.fd)
        self.project_home.cleanup()
        self.state_home.cleanup()
