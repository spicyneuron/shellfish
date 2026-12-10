# App-owned transcript scout

**Try Textual first if the priority is the smallest client we maintain.**
Keep Shellfish's JSONL file authoritative. Let the client own only its
scrollable presentation, with a three-row draft docked underneath. With this
layout, a resize or a closing code fence can reflow output without committing
any permanent terminal rows or moving the draft.

This is a comparison of UI architecture, not a port. The two slices read the
same short Markdown fixture, reveal it in chunks, and display a submitted
multiline draft. That comparison does not start Shellfish or replay durable
sessions. A separate [Textual lifecycle slice](lifecycle.py) exercises the real
turn boundary. The earlier [inline spike](../go-inline/README.md) is
the native-scrollback baseline. Its line counts include considerably more
functionality and are not a like-for-like size comparison.

| Contract | Bubble Tea / Bubbles / Glamour | Textual |
| --- | --- | --- |
| Sticky draft while browsing a growing transcript | Pass. Bubbles owns the editor and viewport. The scout owns when to follow the bottom. | Pass. Textual owns the editor, layout and bottom anchor. The scout routes PageUp and PageDown while the draft has focus. |
| Markdown, including a fence that is still open and then closes | Pass. Glamour renders the accumulated document and the viewport displays it. | Pass. The Markdown widget appends a fragment and updates the affected blocks. |
| Resize while reading older output, then edit and submit the draft | Pass for the fixture. The Go scout recreates the renderer at the new width and keeps the viewport's row offset. | Pass for the fixture. Textual reflows the Markdown widgets and recomputes the layout. |
| Copy an earlier code block while the reply is still arriving | Pass for the dedicated code-block action. The scout extracts the first closed fence and Bubble Tea emits an OSC 52 clipboard request. No arbitrary viewport selection was implemented. | Pass for drag-select and copy of the entire code block, then for an arbitrary word after another chunk arrives. Textual owns the selection and clipboard request. The scout returns focus to the draft after copying. |
| Normal exit | Pass. | Pass outside the sandbox. In the sandbox, Textual restored the screen but Python did not exit. A minimal Python program that calls `run_in_executor` also hangs on shutdown in the sandbox and exits outside it, without Textual or a terminal. |

The probe checks the clipboard request bytes, not whether a particular real
terminal honors OSC 52. It checks that the earlier code block stays visible
through one append and resize, not exact semantic anchoring for every document.
Neither slice measures long-session cost or rapid provider deltas. Neither
keeps transcript output in native scrollback after exit.

## What we would have to maintain

- [Go](go/main.go) is **166 lines**. It owns the view composition, resize
  plumbing, following policy, whole-document rendering cadence, and code
  extraction. Arbitrary selection would need more work or a terminal-level
  selection convention. Glamour 1.0.1 also needed a compatible transitive
  `x/cellbuf` pin with this Bubble Tea version. Go still offers a standalone
  binary per target OS and architecture.
- [Python](python.py) is **101 lines**, plus **119 lines** in the separate
  real-turn slice. The UI code mostly connects widgets and
  maps keys. Textual 8.2.8 provides incremental Markdown, built-in selection,
  focus/layout management, and the bottom anchor. It needs a Python runtime
  and packaged dependencies. Run Textual's PTY probes outside the sandbox
  used here, or the Python executor shutdown can invalidate the result.
- Native terminal scrollback is still the simpler model if it is essential to
  scroll, search, or select from the shell after exit. If not, the app-owned
  model avoids the custom rules for deciding which Markdown rows are final.

## Lifecycle and larger history

- **Real turn:** the Textual slice passed against Shellfish's local fixture
  provider. The test denied a permission request while a draft remained editable,
  submitted the next prompt, cancelled while assistant text was streaming,
  checked the durable recovery and cancellation records, and exited normally.
  This is deny-only UI, not a full permission dialog. The Go viewport was not
  wired to the core for this follow-up.
- **Larger history:** both clients loaded a fixture with 500 Markdown paragraphs,
  jumped to an early code block, kept that block visible during an append and
  resize, copied it, and jumped back to the latest output. Single observations,
  not a benchmark:

  | Client | First frame at the end | First edit after resize | Peak RSS |
  | --- | ---: | ---: | ---: |
  | Go | 0.09 s | 24 ms | 28 MiB |
  | Textual | 0.41 s | 214 ms | 97 MiB |

  The edit timing can include pending resize layout. The fixture does not
  measure an unbounded conversation or sustained provider output.

**Next:** keep the shipped zsh client. Try Textual first in the terminal and
multiplexer you actually use. Pay attention to copy, paste, wheel scrolling,
and the first edit after resizing a long session. The real turn no longer
points to a Textual-specific shutdown blocker, but the larger-history numbers
make responsiveness worth checking before choosing it. Neither real terminal
behavior nor installation in a clean environment was tested here.

## Reproduce

Run from the repository root, outside the shell sandbox for Python. The probe uses a single PTY child with a
deadline and process-group cleanup. It launches Python directly inside the
outer uv environment, not through a child uv launcher.

```sh
go -C spikes/transcript/go build -p 2 -o /tmp/shellfish-transcript-go .
uv run --with pyte python spikes/transcript/probe.py /tmp/shellfish-transcript-go
uv run --with pyte --with textual==8.2.8 sh -c \
  'python spikes/transcript/probe.py --selection "$(command -v python)" "$PWD/spikes/transcript/python.py"'
uv run --with pyte python spikes/transcript/probe_history.py /tmp/shellfish-transcript-go
uv run --with pyte --with textual==8.2.8 sh -c \
  'python spikes/transcript/probe_history.py --selection "$(command -v python)" "$PWD/spikes/transcript/python.py"'
uv run --with pyte --with textual==8.2.8 sh -c \
  'python spikes/transcript/probe_lifecycle.py "$(command -v python)"'
```

For manual runs:

```sh
/tmp/shellfish-transcript-go
uv run --script spikes/transcript/python.py
```

PageUp/PageDown browse, F2 jumps to the beginning, F7 returns to the bottom, Enter inserts a draft
newline, Ctrl+S submits, and F10 exits. In Go, F5 copies the first code block.
In Textual, drag over the code or any part of it, then press F5. Use
`--step` and F6 to reveal chunks on demand. While viewing the code, reveal a
chunk and resize the window. Check that the draft stays in place and the
earlier code is still visible, then submit the draft. Before exiting, try
pasting the copied text into the draft to check that your terminal honored
the clipboard request.
