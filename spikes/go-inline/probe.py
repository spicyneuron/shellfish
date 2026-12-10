#!/usr/bin/env python3
"""Shared contract probes against real Shellfish and its fixture provider."""
import os
import re
import shutil
import sys
from contextlib import contextmanager
from pathlib import Path

root = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(root / "tests" / "pty"))
from _session import APP, Session, run
from _terminal import Terminal


@contextmanager
def client(*args, env=None, startup="Streaming", **kwargs):
    executable, *prefix = command
    session = Session(
        executable=executable, args=[*prefix, APP, *args],
        env={"SF_TEST_PROVIDER_DELAY": "0.02", **(env or {})},
        startup_token=startup, **kwargs,
    )
    term = Terminal(session, respond=True)
    try:
        yield session, term
        assert b"\x1b[?1049h" not in session.output, term.dump()
    finally:
        session.close()


def markdown():
    for shape in ("paragraph", "list", "table", "closed", "open"):
        ids = [f"{shape}{i:03d}" for i in range(55)]
        if shape == "paragraph":
            prompt = " ".join(f"**{word}**" for word in ids)
        elif shape == "list":
            prompt = "\n".join(f"- **{word}**" for word in ids)
        elif shape == "table":
            prompt = "| Name | Value |\n| --- | --- |\n" + "\n".join(
                f"| {word} | ok |" for word in ids
            )
        else:
            prompt = "\x60\x60\x60python\n" + "\n".join(f"return '{word}'" for word in ids)
            if shape == "closed":
                prompt += "\n\x60\x60\x60\n**outside**"
        with client(prompt) as (session, term):
            term.wait_for(f"{shape} reaches native scrollback", lambda: ids[0] in term.scrollback())
            path, records = session.wait_session_records(2)
            assert [r["type"] for r in records] == ["session", "user"], records
            prefix = list(term.screen.scrolled)
            session.send(b"draft-x\rsecond-x\x7fy")
            term.wait_for("completed turn", lambda: "Turn finished" in term.frame())
            assert term.screen.scrolled[:len(prefix)] == prefix, term.dump()
            assert re.findall(rf"{shape}\d{{3}}", term.everything()) == ids, term.dump()
            assert "draft-x" not in term.scrollback() and "second-y" not in term.scrollback(), term.dump()
            assert "draft-x" in term.frame() and "second-y" in term.frame(), term.dump()
            _, records = session.wait_session_records(3, path=path)
            assert records[-1]["type"] == "assistant"
            # Check terminal SGR rather than trusting the client's text projection.
            output = bytes(session.output)
            if shape in {"closed", "open"}:
                assert re.search(rb"\x1b\[[\d;]*mreturn\x1b\[", output), output[-1500:]
                assert re.search(rb"\x1b\[[\d;]*m'" + ids[0].encode() + rb"'\x1b\[", output)
            else:
                marker = rb"\|" if shape == "table" else rb"\*\*" + ids[0].encode() + rb"\*\*"
                prefix = rb"(?:- )?" if shape == "list" else b""
                assert re.search(rb"\x1b\[[\d;]*m" + prefix + marker + rb"\x1b\[", output), output[-1500:]
        print(f"PASS streamed {shape}")


if __name__ == "__main__":
    if len(sys.argv) < 2 or not (path := shutil.which(sys.argv[1])):
        sys.exit(f"usage: {sys.argv[0]} PROTOTYPE [ARGS...]")
    command = [os.path.abspath(path), *sys.argv[2:]]
    run("inline spike", [markdown])
