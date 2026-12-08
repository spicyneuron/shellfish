# Inline Go TUI spike

The prototype passed the native scrollback contract on an 18-row, 50-column
PTY with Bubble Tea v2.2.0 and the Bubbles textarea. A real
`shellfish run --jsonl` turn streamed 200 reply rows. The first reached
scrollback before Shellfish wrote the assistant record. The reply appeared
exactly once and in order, and a two-line draft stayed editable across
multiple updates without entering scrollback.

The client keeps only the unfinished row, status, and draft in Bubble Tea's
inline view. Each completed row goes above it through
[`tea.Println`](https://pkg.go.dev/charm.land/bubbletea/v2@v2.2.0#Println),
in stream order. The terminal stores the old rows. No alternate screen,
terminal handoff, transcript replay, or changes to the turn owner are involved.

## Reproduce

From the repository root, with Go 1.26 or newer:

```sh
(cd spikes/go-inline && go build -o /tmp/shellfish-go-inline .)
uv run --with pyte python spikes/go-inline/scrollback.py /tmp/shellfish-go-inline
```

For a manual run, use a configured Shellfish profile that does not require
tool permissions. Type into the draft while the reply is streaming. Ctrl+C
exits and requests cancellation if the turn is still active.

```sh
/tmp/shellfish-go-inline "$PWD/bin/shellfish" 'Print the numbers 1 through 100, one per line.'
```

## What a port would still need

This tests plain-text streaming, not full Markdown or Chroma highlighting.
Native scrollback cannot be restyled after a row is committed. Before replacing
the current client, test Glamour and Chroma on a paragraph, list, table, and
code fence that each exceed the terminal height. A renderer that waits for
each whole block before printing would fail the same mid-turn contract.
Also test resize and interruption on real terminals. The spike cannot retract
preview rows if the turn fails or its durable result disagrees with the stream.

Budget roughly 2,000 to 3,000 lines of first-party Go for a full client,
excluding tests and dependencies. That assumes about 500 to 800 lines for
turn interaction and transcript replay, 500 to 800 for the draft, commands
and session picker, and 1,000 to 1,400 for streamed Markdown, tool previews,
theme handling and terminal behavior. The spike itself is about 150 lines.
The current TUI and resume component together are about 4,500 source-file
lines. The estimate is most sensitive to how much streaming Markdown must
be implemented outside Glamour.
