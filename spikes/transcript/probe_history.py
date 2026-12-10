"""Measure one modest replay and check navigation during append and resize."""
import shutil
import sys
import tempfile
import time
from pathlib import Path

from probe import Terminal, clipboard, select_text


def rss(pid):
    try:
        status = Path(f"/proc/{pid}/status").read_text()
        return status.partition("VmHWM:")[2].splitlines()[0].strip()
    except (OSError, IndexError):
        return "unavailable"


def check(args, *, selection=False):
    fence = "\x60" * 3
    text = ["# First code", "", fence + "python", "def first():", "    return 1", fence, ""]
    for i in range(1, 501):
        text.extend([f"Section {i:03d} has a paragraph that can wrap on resize.", ""])
    initial = len(text)
    text.extend(["New arriving text", "", "Done"])
    with tempfile.TemporaryDirectory(prefix="shellfish-history-") as directory:
        fixture = Path(directory) / "history.md"
        fixture.write_text("\n".join(text) + "\n")
        start = time.monotonic()
        term = Terminal([*args, "--step", "--initial", str(initial), "--fixture", str(fixture)])
        try:
            term.show("Section 500", "LIVE 1")
            ready = time.monotonic() - start
            term.send(b"draft")
            term.show("draft")
            term.send(b"\x1bOQ")
            term.show("def first():", "draft")
            term.key("step")
            term.show("def first():", "COMPLETE", "draft")
            term.resize(23, 52)
            term.show("def first():", "COMPLETE", "draft")
            if selection:
                select_text(term, "def first():", "return 1")
            term.key("copy")
            code = b"def first():\n    return 1"
            clipboard(term, code if selection else code + b"\n")
            start = time.monotonic()
            term.send(b"X")
            term.show("draftX")
            edit = time.monotonic() - start
            term.key("end")
            term.show("New arriving text", "draftX")
            peak = rss(term.pid)
            term.key("quit")
            term.wait_exit()
        finally:
            term.close()
    print(f"PASS: 500 blocks, ready {ready:.3f}s, one edit {edit:.3f}s, peak RSS {peak}")


if __name__ == "__main__":
    args = sys.argv[1:]
    selection = bool(args and args[0] == "--selection")
    if selection:
        args.pop(0)
    if not args or not (executable := shutil.which(args[0])):
        sys.exit("usage: probe_history.py [--selection] CLIENT [ARGS...]")
    check([executable, *args[1:]], selection=selection)
