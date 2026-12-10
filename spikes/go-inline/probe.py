"""Shared contract probes against real Shellfish and its fixture provider."""
import json
import os
import re
import shutil
import signal
import sys
import tempfile
from contextlib import contextmanager
from pathlib import Path

root = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(root / "tests" / "pty"))
from _session import APP, Session, assert_terminal_restored, run
from _terminal import Terminal
from hooks import SWITCH_HOOK, start_hook


@contextmanager
def client(*args, env=None, startup="Streaming", core=APP, **kwargs):
    executable, *prefix = command
    session = Session(
        executable=executable, args=[*prefix, core, *args],
        env={"SF_TEST_PROVIDER_DELAY": "0.02", **(env or {})},
        startup_token=b"", **kwargs,
    )
    term = Terminal(session, respond=True)
    try:
        wait_text(term, startup)
        yield session, term
        assert b"\x1b[?1049h" not in session.output, term.dump()
    finally:
        session.close()


def answer(text):
    return text.partition("Assistant:")[2]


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
            term.wait_for(f"{shape} reaches native scrollback",
                          lambda marker=ids[0]: marker in answer(term.scrollback()))
            path, records = wait_log(term, 2)
            assert [r["type"] for r in records] == ["session", "user"], records
            prefix = list(term.screen.scrolled)
            session.send(b"draft-x\x0fsecond-x\x7fy")
            term.wait_for("completed turn", lambda: "Turn finished" in term.frame())
            assert term.screen.scrolled[:len(prefix)] == prefix, term.dump()
            assert re.findall(rf"{shape}\d{{3}}", answer(term.everything())) == ids, term.dump()
            assert "draft-x" not in term.scrollback() and "second-y" not in term.scrollback(), term.dump()
            assert "draft-x" in term.frame() and "second-y" in term.frame(), term.dump()
            _, records = wait_log(term, 3, path=path)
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


def wait_text(term, *tokens, history=False):
    view = term.everything if history else term.frame
    term.wait_for(repr(tokens), lambda: all(token in view() for token in tokens))


def read_records(path):
    return [json.loads(line) for line in path.read_bytes().rpartition(b"\n")[0].splitlines()]


def wait_log(term, count, path=None, parent=None):
    match = None

    def ready():
        nonlocal match
        paths = ([path] if path else list(parent.parent.glob("*.jsonl")) if parent
                 else list(term.session.shellfish_dir.glob("sessions/**/*.jsonl")))
        for candidate in paths:
            if not candidate.is_file():
                continue
            records = read_records(candidate)
            if parent and (not records or records[0].get("parent", {}).get("path") != str(parent)):
                continue
            if len(records) >= count:
                match = candidate, records
                return True
        return False

    term.wait_for(f"{count} durable records", ready)
    return match


def prompts(records):
    return [r["content"][0]["text"] for r in records if r["type"] == "user"]


def submit(session, prompt):
    session.send(prompt.encode() + b"\r")


def resize_paste_unicode():
    ids = [f"wide{i:03d}" for i in range(100)]
    lines = [f"{word} 界🙂" for word in ids]
    prompt = "\n".join(lines[:70] + ["after-resize 0123456789 stable-wrap-marker"] + lines[70:])
    with client(prompt, env={"SF_TEST_PROVIDER_DELAY": "0.02"}) as (session, term):
        term.wait_for("initial overflow", lambda: ids[0] in answer(term.scrollback()))
        prefix = list(term.screen.scrolled)
        path, records = wait_log(term, 2)
        assert len(records) == 2, records
        session.send(b"\x1b[200~" + "貼🙂one\r\nsecond!".encode() + b"\x1b[201~")
        wait_text(term, "貼🙂one", "second!")
        session.send(b"\x1b[D\x7fX")
        wait_text(term, "seconX!")
        term.pump(0)
        height = 14 if os.environ.get("SPIKE_SHRINK_ROWS") else 18
        term.screen.resize(lines=height, columns=37)
        session.resize(height, 37)
        wait_text(term, "貼🙂one", "seconX!")
        wait_text(term, "Turn finished")
        assert term.screen.scrolled[:len(prefix)] == prefix
        assert re.findall(r"wide\d{3} 界🙂", answer(term.everything())) == lines, term.dump()
        assert any(row.startswith("stable-wrap-marker") for row in term.screen.scrolled), term.dump()
        assert "貼🙂one" not in term.scrollback() and "seconX!" not in term.scrollback()
        session.send(b"\r")
        _, records = wait_log(term, 5, path=path)
        assert prompts(records) == [prompt, "貼🙂one\nseconX!"], records
    print("PASS resize, wide reply, and edited bracketed multiline paste")


def queued_turns():
    with client("first reply", env={"SF_TEST_PROVIDER_RELEASE": "release"}) as (session, term):
        wait_text(term, "first ", history=True)
        path, _ = wait_log(term, 2)
        submit(session, "second reply")
        submit(session, "third reply")
        wait_text(term, "Queued 2")
        assert prompts(read_records(path)) == ["first reply"]
        (session.project_dir / "release").touch()
        _, records = wait_log(term, 7, path=path)
        wait_text(term, "Turn finished")
        assert [r["type"] for r in records] == ["session", "user", "assistant", "user", "assistant", "user", "assistant"]
        assert prompts(records) == ["first reply", "second reply", "third reply"]
        assert term.everything().count("Assistant:") == 3, term.dump()
    print("PASS ordered multi-turn queue on one transcript")


def steering():
    with client("original reply", env={"SF_TEST_PROVIDER_RELEASE": "release"}) as (session, term):
        wait_text(term, "Assistant:")
        path, _ = wait_log(term, 2)
        session.send(b"steered reply")
        wait_text(term, "> steered reply")
        session.send(b"\x1d")
        term.wait_for("steer removed from editor", lambda: "> steered" not in term.frame())
        # A visibly accepted following draft guarantees that the steer key was handled.
        session.send(b"next draft")
        wait_text(term, "> next draft")
        assert prompts(read_records(path)) == ["original reply"]
        (session.project_dir / "release").touch()
        _, records = wait_log(term, 5, path=path)
        wait_text(term, "Turn finished", "> next draft")
        assert [r["type"] for r in records] == ["session", "user", "assistant", "user", "assistant"]
        assert prompts(records) == ["original reply", "steered reply"], records
        assert "steered reply" not in term.frame().partition("> next draft")[2], term.dump()
    print("PASS steering waits for the durable user acknowledgement")


def completion_drawer():
    env = {"SF_TEST_PROVIDER_RELEASE": "release"}
    with client("first reply", env=env, commands=["rewind"]) as (session, term):
        wait_text(term, "Assistant:")
        path, _ = wait_log(term, 2)
        session.send(b"queued reply\r/qu\t")
        wait_text(term, "Queued 1", "Completions: /queue /quit", "> /qu")
        (session.project_dir / "release").touch()
        wait_log(term, 5, path=path)
        wait_text(term, "Turn finished", "Completions: /queue /quit", "> /qu")
        assert "Queued" not in term.frame()
        submit(session, "X")
        _, records = wait_log(term, 7, path=path)
        assert prompts(records) == ["first reply", "queued reply", "/quX"]
        assert "Completions:" not in term.scrollback()
    print("PASS completion drawer composes with the live queue and leaves unknown slash text as a prompt")


def cancellation():
    with client("think recoverable response", env={"SF_TEST_PROVIDER_RELEASE": "release"}) as (session, term):
        wait_text(term, "Reasoning:")
        path, _ = wait_log(term, 2)
        submit(session, "queued reply")
        session.send(b"restore pending\x1dnew draft\x03")
        wait_text(term, "Cancelled.", "> restore pending", "> new draft", "Queued 1")
        _, records = wait_log(term, 4, path=path)
        assert [r["type"] for r in records] == ["session", "user", "assistant", "error"]
        assert records[-2]["stop"] == "cancelled" and records[-2]["content"][0]["type"] == "reasoning", records
        assert records[-1]["user_text"] == "Cancelled.", records
        (session.project_dir / "release").touch()
        session.send(b"\x18")
        _, records = wait_log(term, 8, path=path)
        assert prompts(records) == ["think recoverable response", "restore pending\nnew draft", "queued reply"], records
        wait_text(term, "Turn finished")
    print("PASS cancel drains partial reasoning and restores pending steer, then send-now drains the queue")


def send_now():
    env = {"SF_TEST_PROVIDER_DELAY_MATCH_SECONDS": "30", "SF_TEST_PROVIDER_REQUEST": "request.json"}
    with client("delay first response", env=env) as (session, term):
        term.wait_for("initial provider is blocked", (session.project_dir / "request.json").exists)
        path, _ = wait_log(term, 2)
        submit(session, "queued reply")
        wait_text(term, "Queued 1")
        session.send(b"priority reply\x18")
        _, records = wait_log(term, 7, path=path)
        assert prompts(records) == ["delay first response", "priority reply", "queued reply"]
        assert records[2] == {"type": "error", "user_text": "Cancelled."}, records
        wait_text(term, "Turn finished")
    print("PASS send-now cancels an active turn and runs the draft before the queue")


def interrupt_and_restore_tty():
    with client("interruptible response", env={"SF_TEST_PROVIDER_RELEASE": "release"}) as (session, term):
        wait_text(term, "Assistant:")
        path, _ = wait_log(term, 2)
        term.wait_for("partial reply", lambda: "interruptible" in answer(term.everything()))
        os.kill(session.pid, signal.SIGTERM)
        session.wait_for(lambda: os.waitid(os.P_PID, session.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT),
                         "client to exit after TERM")
        exit_status = os.waitid(os.P_PID, session.pid, os.WEXITED | os.WNOWAIT)
        assert exit_status.si_code == os.CLD_EXITED and exit_status.si_status == 143, exit_status
        assert_terminal_restored(session.fd, session.initial_tty)
        records = read_records(path)
        assert records[-2]["type"] == "assistant" and records[-2]["stop"] == "cancelled", records
        assert records[-1]["user_text"] == "Turn interrupted.", records
    print("PASS external TERM drains core interruption and restores tty")


def permissions():
    env = {"SF_TEST_PROVIDER_TOOL_CALL": "1", "SF_TEST_PROVIDER_TOOL_BYPASS": "true",
           "SF_TEST_PROVIDER_RELEASE": "release"}
    for key, expected in [(b"d", "denied"), (b"a", "approved"), (b"s", "cancelled")]:
        with client("request access", env=env) as (session, term):
            wait_text(term, "Assistant:")
            session.send(b"saved draft")
            wait_text(term, "> saved draft")
            (session.project_dir / "release").touch()
            wait_text(term, "Permission: shell", 'Operation: {"command":', "Access: Unrestricted")
            assert "this session" not in term.frame()
            session.send(b"x" + key)
            wait_text(term, "Cancelled." if key == b"s" else "Turn finished", "> saved draft")
            _, records = wait_log(term, 5)
            result = next(r for r in records if r["type"] == "tool_result")
            assert result["sandbox_access"] == expected, result
            assert prompts(records) == ["request access"]
            session.send(b"!")
            wait_text(term, "> saved draft!")
    print("PASS permission preview and modal approve, deny, stop with draft intact")


def tool_and_session_grant():
    requested = {"request_sandbox_access": {"read": ["/tmp"], "reason": "fixture read"}}
    env = {"SF_TEST_PROVIDER_TOOL_CALL": "1", "SF_TEST_PROVIDER_TOOL_EXTRA": json.dumps(requested)}
    with client("request access", env=env) as (session, term):
        wait_text(term, "Permission: shell", "Access: read", "[t]his session")
        session.send(b"t")
        _, records = wait_log(term, 6)
        wait_text(term, "Turn finished")
        grants = [r for r in records if r["type"] == "state_update"]
        assert len(grants) == 1 and grants[0]["name"] == "sandbox/shell", records
        result = next(r for r in records if r["type"] == "tool_result")
        assert result["sandbox_access"] == "session", result
    with client("inspect operation", env={
        "SF_TEST_PROVIDER_TOOL_CALL": "1",
        "SF_TEST_PROVIDER_TOOL_BYPASS": "true",
        "SF_TEST_PROVIDER_TOOL_COMMAND": "sleep 1; echo fixture-result",
    }) as (session, term):
        wait_text(term, "Permission: shell")
        session.send(b"a")
        wait_text(term, "**Shell** sleep 1", "Streaming")
        session.send(b"live draft")
        wait_text(term, "> live draft", "**Shell** sleep 1")
        wait_text(term, "Turn finished", "> live draft")
        _, records = wait_log(term, 5)
        assert next(r for r in records if r["type"] == "tool_result")["exit_code"] == 0, records
    with client("write") as (session, term):
        wait_text(term, "Permission: write_file")
        session.send(b"a")
        _, records = wait_log(term, 5)
        result = next(r for r in records if r["type"] == "tool_result")
        assert result["user_preview_lines"] == "full" and result["user_text"].startswith("**Write** "), result
        wait_text(term, "+   1. Definitions.", history=True)
    print("PASS session grant and full manifest-supplied file preview")


def reviewer_hold():
    review = """#!/usr/bin/env zsh
cat >/dev/null
print -r -u3 -- '{"action":"approve","reason":"review note"}'
"""
    env = {"SF_TEST_PROVIDER_TOOL_CALL": "1", "SF_TEST_PROVIDER_TOOL_BYPASS": "true"}
    with client(env=env, startup="Ready", hooks={"review": review}) as (session, term):
        manifest = session.shellfish_dir / "hooks/review/manifest.json"
        manifest.write_text(json.dumps({"on": "permission_request", "user_text": ""}))
        submit(session, "request access")
        wait_text(term, "Reviewer: approve review note", "Default: approve (10 s)")
        session.send(b"x")
        wait_text(term, "Default: deny (120 s)", "Reviewer: approve review note")
        session.send(b"d")
        _, records = wait_log(term, 5)
        assert next(r for r in records if r["type"] == "tool_result")["sandbox_access"] == "denied"
    print("PASS reviewer default can be held and overridden without rewriting the review")


def rewind():
    with client("original prompt", commands=["rewind"]) as (session, term):
        wait_text(term, "Turn finished")
        path, _ = wait_log(term, 3)
        before = path.read_bytes()
        submit(session, "/rewind")
        wait_text(term, "Turn finished", "> original prompt")
        child, records = wait_log(term, 1, parent=path)
        assert [r["type"] for r in records] == ["session"], records
        submit(session, " edited")
        _, records = wait_log(term, 3, path=child)
        assert prompts(records) == ["original prompt edited"], records
        assert path.read_bytes() == before
    print("PASS command switch follows child and restores editable draft")


def switch_during_turn():
    with client("/switch", hooks={"switch": SWITCH_HOOK}) as (session, term):
        wait_text(term, "Turn finished")
        child = next(session.shellfish_dir.glob("sessions/**/switched.jsonl"))
        _, records = wait_log(term, 3, path=child)
        parent = Path(records[0]["parent"]["path"])
        assert [r["type"] for r in read_records(parent)] == ["session"]
        assert prompts(records) == ["/switch"]
        assert answer(term.everything()).count("/switch") == 1, term.dump()
        submit(session, "next prompt")
        _, records = wait_log(term, 5, path=child)
        assert prompts(records) == ["/switch", "next prompt"], records
    print("PASS a hook can switch sessions mid-turn, with one replay at process EOF")


def startup_hooks():
    with tempfile.TemporaryDirectory() as directory:
        hooks = [start_hook(directory, name) for name in ("first_start", "second_start")]
        with client("initial prompt", session_start=hooks) as (session, term):
            _, records = wait_log(term, 1)
            assert [r["type"] for r in records] == ["session"]
            wait_text(term, "Inspecting first_start")
            path = next(session.shellfish_dir.glob("sessions/**/*.jsonl"))
            session.send(b"hook draft")
            wait_text(term, "> hook draft")
            (path.parent / "first_start-release").touch()
            wait_text(term, "Inspecting second_start", "> hook draft")
            assert not prompts(read_records(path))
            (path.parent / "second_start-release").touch()
            wait_text(term, "Turn finished", "> hook draft")
            _, records = wait_log(term, 5, path=path)
            assert [r["type"] for r in records] == ["session", "hook_result", "hook_result", "user", "assistant"]
    print("PASS startup hooks display before the first prompt while keeping the draft editable")


def stream_recovery():
    with tempfile.TemporaryDirectory() as directory:
        core = Path(directory) / "core"
        core.write_text(
            "#!/usr/bin/env python3\n"
            "import json, os, subprocess, sys\n"
            "with subprocess.Popen([os.environ['REAL_CORE'], *sys.argv[1:]], stdout=subprocess.PIPE) as p:\n"
            "    for line in p.stdout:\n"
            "        record = json.loads(line)\n"
            "        if record['type'] == '_assistant_message_delta':\n"
            "            print(json.dumps({'type': record['type'], 'text': 'not durable'}), flush=True)\n"
            "        elif record['type'] == 'assistant' and os.environ['DAMAGE'] == 'corrupt':\n"
            "            print('{broken', flush=True)\n"
            "        else:\n"
            "            sys.stdout.buffer.write(line)\n"
            "            sys.stdout.buffer.flush()\n"
            "    sys.exit(p.wait())\n"
        )
        core.chmod(0o755)
        for damage, notice in [("corrupt", "interrupted"), ("mismatch", "disagreed")]:
            env = {"REAL_CORE": APP, "DAMAGE": damage}
            with client("durable-answer", core=str(core), env=env) as (_, term):
                wait_text(term, "Turn finished", f"Live stream {notice}.")
                path, records = wait_log(term, 3)
                assert records[-1]["content"][0]["text"] == "durable-answer\n", records
                replay = term.everything().partition("Session:")[2]
                assert "durable-answer" in answer(replay) and "not durable" not in replay, term.dump()
                assert len(read_records(path)) == 3
    print("PASS malformed or mismatched streams discard the live tail and replay durable history")


def picker_replay():
    with client("starting here", env={"SF_TEST_PROVIDER_DELAY": "0"}) as (session, term):
        wait_text(term, "Turn finished")
        path, records = wait_log(term, 3)
        head = records[0]
        rows = [f"replayed-{i:03d}" for i in range(160)]

        def seed(name, stamp, text, **fields):
            p = path.with_name(f"{name}.jsonl")
            p.write_text("".join(json.dumps(record) + "\n" for record in [
                {**head, **fields}, records[1],
                {"type": "assistant", "stop": "end", "content": [{"type": "text", "text": text}]},
            ]))
            os.utime(p, (stamp, stamp))
            return p

        selected = seed("target", 20, "\n".join(rows))
        before = selected.read_bytes()
        hidden = seed("hidden", 1, "superseded")
        seed("other-project", 100, "wrong project", cwd="/elsewhere")
        for i in range(9):
            seed(f"candidate{i}", 40 + i, f"candidate{i}",
                 **({"parent": {"path": str(hidden), "line": 1}} if i == 0 else {}))
        seed("older", 10, "incorrect older session")

        term.pump(0)
        term.screen.resize(lines=18, columns=68)
        session.resize(18, 68)
        submit(session, "/resume")
        wait_text(term, "Resume session (1 - 10 of 12)")
        session.send(b"\x1b[C")
        wait_text(term, "Resume session (11 - 12 of 12)", "replayed-000")
        session.send(b"\x1b[B\x1b[A\r")
        wait_text(term, "Turn finished", rows[-1])
        assert re.findall(r"replayed-\d{3}", term.everything()) == rows, term.dump()
        assert rows[0] in term.scrollback()
        assert selected.read_bytes() == before
        submit(session, "after replay")
        _, records = wait_log(term, 5, path=selected)
        assert prompts(records) == ["starting here", "after replay"]
        wait_text(term, "Turn finished")
        submit(session, "/resume")
        wait_text(term, "Resume session")
        session.send(b"\x1b")
        wait_text(term, "Turn finished")
    print("PASS picker filters, pages, selects, cancels, and replays tall history once")


def external_handoff():
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        editor, pager = root / "editor", root / "pager"
        editor.write_text(
            '#!/bin/sh\n'
            'stty -a >"$PROBE/tio"\n'
            'cp "$1" "$PROBE/original"\n'
            'touch "$PROBE/open"\n'
            'while [ ! -f "$PROBE/close" ]; do sleep 0.02; done\n'
            'printf "edited\\nmultiline\\n" >"$1"\n'
            'test ! -e "$PROBE/fail"\n'
        )
        pager.write_text('#!/bin/sh\ncp "$1" "$PROBE/paged"\n')
        for file in (editor, pager):
            file.chmod(0o755)
        env = {"VISUAL": str(editor), "PAGER": str(pager), "PROBE": directory,
               "SF_TEST_PROVIDER_RELEASE": "release", "SF_TEST_PROVIDER_DELAY": "0"}
        words = [f"editword{i:03d}" for i in range(45)]
        with client(" ".join(words), env=env) as (session, term):
            wait_text(term, "Assistant:")
            session.send(b"draft\x07")
            term.wait_for("editor opens", (root / "open").exists)
            assert (root / "original").read_text() == "draft"
            assert re.search(r"(?<!-)\bicanon\b", (root / "tio").read_text())
            before = term.everything()
            (session.project_dir / "release").touch()
            path, _ = wait_log(term, 3)
            assert term.everything() == before, term.dump()
            (root / "close").touch()
            wait_text(term, "Turn finished", "> edited", "> multiline")
            assert re.findall(r"editword\d{3}", answer(term.everything())) == words, term.dump()
            (root / "open").unlink()
            (root / "fail").touch()
            session.send(b"X\x07")
            term.wait_for("second editor opens", (root / "open").exists)
            assert (root / "original").read_text() == "edited\nmultiline\nX"
            wait_text(term, "> X")
            session.send(b"\r")
            _, records = wait_log(term, 5, path=path)
            assert prompts(records)[-1] == "edited\nmultiline\nX"
            wait_text(term, "Turn finished")
            submit(session, "/v 2")
            paged = root / "paged"
            term.wait_for("pager receives complete selected record",
                          lambda: paged.exists() and words[-1] in paged.read_text())
            assert "User:" in paged.read_text() and "Assistant:" not in paged.read_text()
            assert len(read_records(path)) == 5
    print("PASS cooked terminal handoff, deferred output, editor success/failure and selected pager")


if __name__ == "__main__":
    if len(sys.argv) < 2 or not (path := shutil.which(sys.argv[1])):
        sys.exit(f"usage: {sys.argv[0]} PROTOTYPE [ARGS...]")
    command = [os.path.abspath(path), *sys.argv[2:]]
    scenarios = [markdown, resize_paste_unicode, queued_turns, steering, completion_drawer,
                 cancellation, send_now, interrupt_and_restore_tty, permissions, tool_and_session_grant,
                 reviewer_hold, rewind, switch_during_turn, startup_hooks, stream_recovery,
                 picker_replay, external_handoff]
    only = os.environ.get("SPIKE_SCENARIO")
    selected = [test for test in scenarios if not only or test.__name__ == only]
    if not selected:
        sys.exit(f"unknown scenario: {only}")
    run("inline spike", selected)
