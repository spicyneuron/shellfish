"""Check the real turn boundary using only the repository's local provider."""
import json
import sys
import tempfile
from pathlib import Path

from probe import Terminal


def records(root):
    paths = list((root / "sessions").rglob("*.jsonl"))
    return [json.loads(line) for line in paths[0].read_bytes().split(b"\n")[:-1]] if paths else []


def main(python):
    repo = Path(__file__).resolve().parents[2]
    with tempfile.TemporaryDirectory(prefix="shellfish-transcript-") as directory:
        root = Path(directory)
        (root / "models").mkdir()
        (root / "profiles").mkdir()
        (root / "models/default.jsonc").write_text(json.dumps({
            "provider": str(repo / "tests/fixtures/provider"),
            "request": {"model": "fake-model"},
        }))
        (root / "profiles/default.jsonc").write_text('{"tools":["@tools/shell"]}')
        term = Terminal([python, str(Path(__file__).with_name("lifecycle.py")),
                         str(repo / "bin/shellfish")], {
            "SHELLFISH_DIR": directory,
            "SF_TEST_PROVIDER_DELAY": "0.07",
        })
        try:
            term.show("READY")
            term.send(b"TOOL please")
            term.show("TOOL please")
            term.key("submit")
            term.show("Permission: shell")
            term.send(b"next")
            term.show("Permission: shell", "next")
            term.send(b"\x1bOR")
            term.show("EXIT 0", "next")
            assert any(r.get("sandbox_access") == "denied" for r in records(root))
            term.send("".join(f" chunk{i:03d}" for i in range(25)).encode())
            term.show("chunk024")
            term.key("submit")
            term.show("chunk000", "RUNNING")
            term.send(b"keep me")
            term.show("keep me")
            term.send(b"\x1bOS")
            term.show("CANCELLED", "keep me")
            durable = records(root)
            assert sum(r["type"] == "user" for r in durable) == 2
            assert any(r["type"] == "assistant" and r.get("stop") == "cancelled" for r in durable)
            assert any(r["type"] == "error" and "Cancel" in r["user_text"] for r in durable)
            term.key("quit")
            term.wait_exit()
        finally:
            term.close()
    print("PASS: real permission denial, cancellation, retained draft, durable records and normal exit")


if __name__ == "__main__":
    main(sys.argv[1])
