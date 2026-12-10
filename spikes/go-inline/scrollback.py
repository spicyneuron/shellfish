"""Run a real Shellfish turn under either inline prototype in an 18-row PTY."""
import json
import re
import shutil
import sys
from pathlib import Path

root = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(root / "tests" / "pty"))
from _session import APP, Session
from _terminal import Terminal

rows = [f"reply-{i:03d}" for i in range(1, 201)]
if len(sys.argv) < 2:
    sys.exit(f"usage: {sys.argv[0]} PROTOTYPE [ARGS...]")
executable = shutil.which(sys.argv[1])
if executable is None:
    sys.exit(f"executable not found: {sys.argv[1]}")
session = Session(
    executable=str(Path(executable).absolute()),
    args=[*sys.argv[2:], APP, " ".join(rows)],
    env={"SF_TEST_PROVIDER_LINE_WORDS": "1", "SF_TEST_PROVIDER_DELAY": "0.015"},
    startup_token=b"",
)
terminal = Terminal(session, respond=True)


def answer(text):
    return text.partition("Assistant:")[2]


try:
    terminal.wait_for("reply overflow", lambda: rows[0] in answer(terminal.scrollback()))
    path, records = session.wait_session_records(2)
    assert not any(r["type"] == "assistant" for r in records), terminal.dump()

    def progress():
        return sum(row in answer(terminal.everything()) for row in rows)

    for keys, draft in [
        (b"first\x0f", "> first"),
        (b"seconx", "> seconx"),
        (b"\x7fd", "> second"),
    ]:
        before = progress()
        session.send(keys)
        terminal.wait_for(
            f"stream progress with {draft!r} in the frame",
            lambda draft=draft, before=before: draft in terminal.frame() and progress() > before,
        )
        assert "Streaming" in terminal.frame(), terminal.dump()

    terminal.wait_for("turn completion", lambda: "Turn finished" in terminal.frame())
    reply = next(r for r in map(json.loads, path.read_text().splitlines())
                 if r["type"] == "assistant")
    assert reply["content"][0]["text"].split() == rows, reply
    assert re.findall(r"reply-\d{3}", answer(terminal.everything())) == rows, terminal.dump()
    assert "> first" in terminal.frame() and "> second" in terminal.frame(), terminal.dump()
    assert "first" not in terminal.scrollback(), terminal.dump()
    assert "secon" not in terminal.scrollback(), terminal.dump()
    assert b"\x1b[?1049h" not in session.output
    print(f"PASS: {len(rows)} ordered reply rows and a retained multiline draft")
finally:
    session.close()
