#!/usr/bin/env python3
"""Hook display, startup pacing, and session switching in the chat UI."""
import json
import os
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from _session import Session, run  # noqa: E402

SWITCH_HOOK = r"""#!/usr/bin/env zsh
emulate -R zsh
setopt no_aliases no_multios pipe_fail
typeset submitted=''
integer read_status
(( $# == 0 )) || exit 1
IFS= read -r submitted
read_status=$?
[[ "$read_status:$submitted" == '1:/switch' ]] || exit 0
jq -cn --arg path "${SHELLFISH_SESSION:h}/switched.jsonl" \
  '{action:"switch",path:$path}' >&3
jq -c --arg path "$SHELLFISH_SESSION" '.parent={path:$path,line:1}' \
  "$SHELLFISH_SESSION" >"${SHELLFISH_SESSION:h}/switched.jsonl"
"""

SLOW_HOOK = r"""#!/usr/bin/env zsh
(( $# == 0 )) || exit 1
typeset directory=${SHELLFISH_SESSION:h}
: >"$directory/hook-started"
while [[ ! -e $directory/hook-release ]]; do
  sleep 0.05
done
: >"$directory/hook-completed"
"""

DISPLAY_HOOK = r"""#!/usr/bin/env zsh
(( $# == 0 )) || exit 1
integer line
for (( line = 1; line <= 24; line++ )); do
  print -u2 -- "display line $line"
done
print -r -u3 -- '{"action":"deny"}'
"""

START_HOOK = r"""#!/usr/bin/env zsh
typeset directory=${SHELLFISH_SESSION:h} name=${0:A:h:t}
: >"$directory/$name-started"
while [[ ! -e $directory/$name-release ]]; do
  sleep 0.05
done
print -r -- "$name context"
print -r -u2 -- "$name context"
"""


def start_hook(directory, name):
    component = Path(directory) / name
    component.mkdir()
    (component / "manifest.json").write_text(json.dumps(
        {"on": "session_start", "user_text": f"Inspecting {name}\n${{output.stderr}}"}))
    script = component / "run"
    script.write_text(START_HOOK)
    script.chmod(0o755)
    return str(component)


def test_startup_streams_hooks_and_runs_the_queued_prompt():
    with tempfile.TemporaryDirectory() as directory:
        session = Session(
            explicit_session=True,
            session_start=[start_hook(directory, "first_start"),
                           start_hook(directory, "second_start")],
            args=["initial prompt"],
        )
        state = session.explicit_session.parent
        try:
            session.wait_after(0, "Inspecting first_start")
            assert "1. initial prompt" in session.visible(), session.visible()
            activity = ("⡀", "⡄", "⠆", "⠃", "⠁")
            mark = len(session.output)
            end = time.monotonic() + 2
            while len({frame for frame in activity if frame in session.visible(mark)}) < 2:
                assert time.monotonic() < end, session.visible(mark)
                session.pump()

            # Each startup hook settles its own block before the next drafts.
            mark = len(session.output)
            (state / "first_start-release").touch()
            session.wait_after(mark, "Inspecting second_start")
            (state / "second_start-release").touch()
            _, records = session.wait_session_records(5, path=session.explicit_session)
            assert [record["type"] for record in records[:3]] == [
                "session", "hook_result", "hook_result"
            ]
            assert records[3]["type"] == "user"
            assert records[3]["content"][0]["text"] == "initial prompt"
        finally:
            (state / "first_start-release").touch()
            (state / "second_start-release").touch()
            session.close()


def test_startup_cancellation_retains_the_transcript():
    with tempfile.TemporaryDirectory() as directory:
        session = Session(explicit_session=True,
                          session_start=[start_hook(directory, "slow_start")])
        try:
            session.wait_after(0, "Inspecting slow_start")
            session.send(b"\x03")
            session.wait_after(0, "Cancelled.")
            # The creation path remains provisional, so cancellation stops the
            # client without offering it while the written prefix stays on disk.
            assert "Submit /quit to leave." in session.visible(), session.visible()
            assert session.explicit_session.exists()
            _, records = session.wait_session_records(
                1, path=session.explicit_session
            )
            assert [record["type"] for record in records] == ["session"]
            mark = len(session.output)
            session.send(b"\x03")
            end = time.monotonic() + 0.2
            while time.monotonic() < end:
                session.pump()
            assert "Resume with:" not in session.visible(mark), session.visible(mark)
        finally:
            (session.explicit_session.parent / "slow_start-release").touch()
            session.close()


def test_slow_prompt_hook_keeps_ui_active():
    session = Session(explicit_session=True, hooks={"slow": SLOW_HOOK})
    directory = session.explicit_session.parent
    started = directory / "hook-started"
    release = directory / "hook-release"
    completed = directory / "hook-completed"
    try:
        mark = len(session.output)
        session.send(b"slow hook\r")
        end = time.monotonic() + 3
        while not started.exists() and time.monotonic() < end:
            session.pump()
        assert started.exists(), session.visible(mark)
        assert not completed.exists()

        activity = ("⡀", "⡄", "⠆", "⠃", "⠁")
        end = time.monotonic() + 3
        while (
            len({frame for frame in activity if frame in session.visible(mark)}) < 2
            and time.monotonic() < end
        ):
            session.pump()
        frames = {frame for frame in activity if frame in session.visible(mark)}
        assert len(frames) >= 2, session.visible(mark)
        assert "slow · user_prompt_submit" not in session.visible(mark), session.visible(mark)
        assert not completed.exists()

        release.touch()
        # The silent hook records nothing; only the turn it released persists.
        _, records = session.wait_session_records(3, path=session.explicit_session)
        assert completed.exists()
        assert records[-2]["type"] == "user"
        assert records[-1]["type"] == "assistant"
    finally:
        release.touch()
        session.close()


def test_blocked_prompt_notice_is_unnumbered():
    session = Session(hooks={"display": DISPLAY_HOOK})
    try:
        mark = len(session.output)
        session.send(b"display only\r")
        session.wait_after(mark, "display line 3")
        visible = session.visible(mark)
        display = visible.find("display line 3")
        assert display >= 0, visible
        assert "─ user " not in visible, visible
        _, records = session.wait_session_records(2)
        assert all("section" not in record for record in records), records
        assert "─ agent " not in visible, visible
    finally:
        session.close()


def test_prompt_hook_switches_within_the_turn():
    session = Session(explicit_session=True, hooks={"switch": SWITCH_HOOK})
    try:
        switched = session.explicit_session.parent / "switched.jsonl"
        session.send(b"/switch\r")
        _, records = session.wait_session_records(3, path=switched)
        assert records[1]["content"][0]["text"] == "/switch", records
        session.send(b"follow up\r")
        _, records = session.wait_session_records(5, path=switched)
        assert records[3]["content"][0]["text"] == "follow up", records
        original = [
            json.loads(line)
            for line in session.explicit_session.read_text().splitlines()
        ]
        # Switching leaves the original session at its header.
        assert [record["type"] for record in original] == ["session"], original
    finally:
        session.close()


def test_new_command_reuses_frozen_config():
    # Freeze the source profile before changing ambient config.
    session = Session(explicit_session=True, commands=["new"])
    try:
        session.wait_session_records(1, path=session.explicit_session)
        model = json.loads(session.model_file.read_text())
        model["request"]["model"] = "changed-model"
        session.model_file.write_text(json.dumps(model))
        mark = len(session.output)
        session.send(b"/new\r")
        session.wait_ready(mark)
        session.send(b"first new turn\r")
        path, records = session.wait_session_records(3, sibling=session.explicit_session)
        assert "parent" not in records[0]
        assert path != session.explicit_session, (path, session.explicit_session)
        assert len(records) >= 1, records
        assert records[0]["model"]["request"]["model"] == "fake-model", records[0]
    finally:
        session.close()


def test_fork_keeps_its_target_record():
    session = Session(explicit_session=True, commands=["fork"])
    try:
        session.send(b"original prompt\r")
        session.wait_session_records(3, path=session.explicit_session)
        before = session.explicit_session.read_bytes()
        session.send(b"/fork 3\r")
        child, records = session.wait_session_records(3, sibling=session.explicit_session)
        assert "parent" not in records[0]
        assert session.explicit_session.read_bytes() == before
        assert child.stat().st_mode & 0o777 == 0o600
    finally:
        session.close()


def test_rewind_derives_session_and_restores_prompt_as_draft():
    session = Session(explicit_session=True, commands=["rewind"])
    path = session.explicit_session
    try:
        session.send(b"original prompt\r")
        session.wait_session_records(3, path=path)
        before = path.read_bytes()
        mark = len(session.output)
        session.send(b"/rewind\r")
        session.wait_after(mark, "❯ original prompt", view=session.typed)
        child, records = session.wait_session_records(1, parent=path)
        assert records[0]["parent"] == {"path": str(path), "line": 1}
        assert [r["type"] for r in records] == ["session"], records
        session.send(b" edited\r")
        _, records = session.wait_session_records(3, path=child)
        assert child.stat().st_mode & 0o777 == 0o600
        assert [r["type"] for r in records] == ["session", "user", "assistant"], records
        assert records[1]["content"][0]["text"] == "original prompt edited", records
        assert path.read_bytes() == before
    finally:
        session.close()


if __name__ == "__main__":
    run("hook script PTY scenarios", [
        test_startup_streams_hooks_and_runs_the_queued_prompt,
        test_startup_cancellation_retains_the_transcript,
        test_slow_prompt_hook_keeps_ui_active,
        test_blocked_prompt_notice_is_unnumbered,
        test_prompt_hook_switches_within_the_turn,
        test_new_command_reuses_frozen_config,
        test_fork_keeps_its_target_record,
        test_rewind_derives_session_and_restores_prompt_as_draft,
    ])
