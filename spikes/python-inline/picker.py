"""Read the active project's session candidates without opening a turn."""
import json
import os
import re
from pathlib import Path


def header(path):
    with path.open("rb") as file:
        return json.loads(file.readline())


def discover(cwd):
    if root := os.environ.get("SHELLFISH_DIR"):
        root = Path(root)
    else:
        root = next(
            (d / ".shellfish" for d in (cwd, *cwd.parents) if (d / ".shellfish").is_dir()),
            Path.home() / ".shellfish",
        )
    scope = re.sub(r"[^A-Za-z0-9]+", "_", str(cwd))
    items, parents = [], set()
    for path in (root / "sessions" / scope).glob("*.jsonl"):
        try:
            if path.is_symlink() or not path.is_file():
                continue
            head = header(path)
            parent = head.get("parent") or {}
            parents.add(parent.get("path"))
            if (head.get("type") == "session" and head.get("format_version") == 1
                    and Path(head.get("cwd", "")).expanduser().resolve() == cwd
                    and head["model"]["request"]["model"]):
                items.append((path.absolute(), head, path.stat().st_mtime_ns))
        except (OSError, ValueError, KeyError, TypeError, AttributeError):
            continue
    items.sort(key=lambda item: (-item[2], item[0]))
    return [(path, head) for path, head, _ in items if str(path) not in parents]


def summary(path):
    try:
        with path.open("rb") as file:
            end = file.seek(0, 2)
            file.seek(max(0, end - 8192))
            last = file.read().rstrip(b"\n").rsplit(b"\n", 1)[-1]
        record = json.loads(last)
        for block in reversed(record.get("content", [])):
            if block["type"] == "text":
                return block["text"]
        return record.get("user_text") or {
            "session": "(empty session)",
        }.get(record["type"], record["type"])
    except (OSError, ValueError, KeyError, TypeError):
        return "(preview unavailable)"


class Picker:
    def __init__(self, cwd):
        self.items = discover(cwd)
        self.selected = 0

    def page(self, height):
        size = min(10, max(1, height - 3))
        start = self.selected // size * size
        return start, min(len(self.items), start + size)

    def view(self, height):
        if not self.items:
            return ["Resume session (no matches)", "Esc cancels"]
        start, end = self.page(height)
        rows = [f"Resume session ({start + 1} - {end} of {len(self.items)})"]
        for i in range(start, end):
            path, head = self.items[i]
            pair = Path(head["model"]["provider"]).name + "/" + head["model"]["request"]["model"]
            marker = "›" if i == self.selected else " "
            rows.append(f"{marker} {(i - start + 1) % 10} {head.get('created', '')[:16]} "
                        f"{pair} {summary(path)}".replace("\n", " "))
        return rows + ["↑/↓ select  ←/→ page  Enter resumes  Esc cancels"]

    def key(self, key, height):
        if not self.items:
            return None
        start, end = self.page(height)
        size = min(10, max(1, height - 3))
        if key == "up":
            self.selected = max(start, self.selected - 1)
        elif key == "down":
            self.selected = min(end - 1, self.selected + 1)
        elif key == "left":
            self.selected = max(0, start - size)
        elif key == "right" and end < len(self.items):
            self.selected = end
        elif key == "enter":
            return self.items[self.selected][0]
        elif key in "0123456789":
            index = start + (int(key) - 1) % 10
            if index < end:
                return self.items[index][0]
        return None
