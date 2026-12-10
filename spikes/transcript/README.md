# App-owned transcript scout

**Try Textual first if the priority is the smallest client we maintain.**
Keep Shellfish's JSONL file authoritative. Let the client own only its
scrollable presentation, with a three-row draft docked underneath. With this
layout, a resize or a closing code fence can reflow output without committing
any permanent terminal rows or moving the draft.

This is a comparison of UI architecture, not a port. The two slices read the
same short Markdown fixture, reveal it in chunks, and display a submitted
multiline draft. They do not start Shellfish, recover turns, replay sessions, or
write durable records. The earlier [inline spike](../go-inline/README.md) is
the native-scrollback baseline. Its line counts include considerably more
functionality and are not a like-for-like size comparison.

| Contract | Bubble Tea / Bubbles / Glamour | Textual |
| --- | --- | --- |
| Sticky draft while browsing a growing transcript | Pass. Bubbles owns the editor and viewport. The scout owns when to follow the bottom. | Pass. Textual owns the editor, layout and bottom anchor. The scout routes PageUp and PageDown while the draft has focus. |
| Markdown, including a fence that is still open and then closes | Pass. Glamour renders the accumulated document and the viewport displays it. | Pass. The Markdown widget appends a fragment and updates the affected blocks. |
| Resize while reading older output, then edit and submit the draft | Pass for the fixture. The Go scout recreates the renderer at the new width and keeps the viewport's row offset. | Pass for the fixture. Textual reflows the Markdown widgets and recomputes the layout. |
| Copy an earlier code block while the reply is still arriving | Pass for the dedicated code-block action. The scout extracts the first closed fence and Bubble Tea emits an OSC 52 clipboard request. No arbitrary viewport selection was implemented. | Pass for drag-select and copy of the entire code block, then for an arbitrary word after another chunk arrives. Textual owns the selection and clipboard request. The scout returns focus to the draft after copying. |
| Normal exit | Pass. | Fail in the PTY probe. Textual emitted the alternate-screen restore, but the Python process did not exit by the deadline. A stack dump found it waiting in asyncio runner cleanup. The specific pending task was not identified. The probe killed and reaped the client. |

The probe checks the clipboard request bytes, not whether a particular real
terminal honors OSC 52. It checks that the earlier code block stays visible
through one append and resize, not exact semantic anchoring for every document.
Neither slice measures long-session cost or rapid provider deltas. Neither
keeps transcript output in native scrollback after exit.

## What we would have to maintain

- [Go](go/main.go) is **161 lines**. It owns the view composition, resize
  plumbing, following policy, whole-document rendering cadence, and code
  extraction. Arbitrary selection would need more work or a terminal-level
  selection convention. Glamour 1.0.1 also needed a compatible transitive
  `x/cellbuf` pin with this Bubble Tea version. Go still offers a standalone
  binary per target OS and architecture.
- [Python](python.py) is **96 lines**. The code mostly connects widgets and
  maps keys. Textual 8.2.8 provides incremental Markdown, built-in selection,
  focus/layout management, and the bottom anchor. It needs a Python runtime
  and packaged dependencies. The shutdown failure needs an explanation
  before using this combination in a replacement.
- Native terminal scrollback is still the simpler model if it is essential to
  scroll, search, or select from the shell after exit. If not, the app-owned
  model avoids the custom rules for deciding which Markdown rows are final.

**Next:** resolve the Textual shutdown path first. Then wire one real
`shellfish run --jsonl` turn into the same small screen and try mouse copy,
wheel scrolling, and resize in a real terminal and a multiplexer. If the
toolkit continues to own those behaviors and ordinary exit is reliable, favor
this layout over growing the inline spike. Keep the shipped zsh client in the
meantime. Do not take the line counts as a full-client estimate.

## Reproduce

Run from the repository root. The probe uses a single PTY child with a
deadline and process-group cleanup. It launches Python directly inside the
outer uv environment, not through a child uv launcher.

```sh
go -C spikes/transcript/go build -p 2 -o /tmp/shellfish-transcript-go .
uv run --with pyte python spikes/transcript/probe.py /tmp/shellfish-transcript-go
uv run --with pyte --with textual==8.2.8 sh -c \
  'python spikes/transcript/probe.py --selection "$(command -v python)" "$PWD/spikes/transcript/python.py"'
```

For manual runs:

```sh
/tmp/shellfish-transcript-go
uv run --script spikes/transcript/python.py
```

PageUp/PageDown browse, F7 returns to the bottom, Enter inserts a draft
newline, Ctrl+S submits, and F10 exits. In Go, F5 copies the first code block.
In Textual, drag over the code or any part of it, then press F5. Use
`--step` and F6 to reveal chunks on demand. While viewing the code, reveal a
chunk and resize the window. Check that the draft stays in place and the
earlier code is still visible, then submit the draft. Before exiting, try
pasting the copied text into the draft to check that your terminal honored
the clipboard request.
