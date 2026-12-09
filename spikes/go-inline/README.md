# Inline TUI spike: Go and Python

Go and Python both passed the same native scrollback probe on an 18-row,
50-column PTY. A real `shellfish run --jsonl` turn streamed 200 reply rows.
The first reached scrollback before Shellfish wrote the assistant record.
All 200 appeared exactly once and in order. A two-line draft stayed editable
while more reply rows arrived, without appearing in scrollback.

Both clients keep only the unfinished row, status, and draft in the live view.
They print completed rows above the draft in stream order and let the terminal
store them. Neither uses an alternate screen or changes the turn owner. Both
run one turn and leave the draft unsubmitted.

| | Go | Python |
| --- | --- | --- |
| Terminal integration | Bubble Tea's [`tea.Println`](https://pkg.go.dev/charm.land/bubbletea/v2@v2.2.0#Println) inserts rows above the Bubbles textarea. | prompt_toolkit's [`run_in_terminal`](https://python-prompt-toolkit.readthedocs.io/en/3.0.52/pages/reference.html#prompt_toolkit.application.run_in_terminal) erases the live view, prints the rows, then redraws the textarea. The prototype supplies a VT100 input that stays in raw mode during the insert, so typing doesn't echo into scrollback. |
| Prototype size | 153 lines in [`main.go`](main.go). | 136 lines in [`main.py`](../python-inline/main.py). |
| Dependencies and distribution | Go 1.26+ to build. Bubble Tea, Bubbles, and Charm's ANSI package are direct dependencies. Ship a compiled client binary per target OS and architecture. Users don't need Go. | Python 3.11+ with prompt_toolkit and its wcwidth dependency. [`uv run`](https://docs.astral.sh/uv/guides/scripts/) installs dependencies from the inline script metadata. For release, ship a script with uv or package an installable tool for a Python runtime. |

Both distribution options still need an installed Shellfish core. The Python
prototype targets POSIX terminals, like the existing client. The shared PTY
emulator answers cursor-position requests, which prompt_toolkit uses when it
redraws. Without replies, the probe exercised prompt_toolkit's timeout instead
of its normal repaint path.

## Reproduce

From the repository root, run the shared probe against each client:

```sh
(cd spikes/go-inline && go build -o /tmp/shellfish-go-inline .)
uv run --with pyte python spikes/go-inline/scrollback.py /tmp/shellfish-go-inline
uv run --with pyte python spikes/go-inline/scrollback.py \
  uv run --quiet --script "$PWD/spikes/python-inline/main.py"
```

The probe runs the client from a temporary project and with a temporary home.
If `uv` is a mise shim, run the Python probe with `mise exec --` before the
outer `uv` to put the installed executable on the probe's PATH.

For a manual run, use a configured Shellfish profile that does not require
tool permissions. Type into the draft while the reply is streaming. Ctrl+C
exits and requests cancellation if the turn is still active.

```sh
/tmp/shellfish-go-inline "$PWD/bin/shellfish" 'Print the numbers 1 through 100, one per line.'
uv run --script spikes/python-inline/main.py \
  "$PWD/bin/shellfish" 'Print the numbers 1 through 100, one per line.'
```

## Streamed Markdown

Neither client renders Markdown yet. Native scrollback cannot be restyled
after a row is printed, so waiting for a full paragraph, list, table, or code
fence fails the mid-turn contract when that block is taller than the terminal.
In either language, keep a bounded mutable tail, render stable rows early,
and use a prefix-stable fallback when later markup would change earlier rows.
For example, fix or cap table column widths before emitting the first body row.

- **Go:** Try [Glamour](https://github.com/charmbracelet/glamour) for completed
  blocks and Chroma for code. An adapter would still need to emit rows from
  open blocks without changing already committed wrapping or losing fence
  context.
- **Python:** Try [markdown-it-py tokens](https://markdown-it-py.readthedocs.io/en/latest/using.html#the-token-stream)
  and [Pygments](https://pygments.org/docs/api/) for code. The client would
  map tokens to styled prompt_toolkit fragments and own terminal wrapping.
  Parsing a growing prefix is not enough to make its output stable. Code
  highlighting across open fences needs its own check in both languages.

## Full client size

Rough first-party lines, excluding tests, dependencies, and the unchanged
Shellfish core. The existing TUI and resume component are about 4,500 source
lines. The largest uncertainty is how much rendering and terminal recovery
the client has to own.

| Work | Go | Python |
| --- | ---: | ---: |
| Turn interaction and transcript replay | 500-700 | 400-600 |
| Draft, commands, and session picker | 550-850 | 400-700 |
| Streamed Markdown, tool previews, themes, and terminal behavior | 1,150-1,750 | 1,000-1,500 |
| **Total** | **2,200-3,300** | **1,800-2,800** |

Go has the simpler inline insertion primitive and release artifact. Python
may take less client code because asyncio and prompt_toolkit handle subprocess
coordination and editing directly. The 17-line gap in this spike doesn't
establish the gap for the full client.

## Recommendation

Keep the shipped client and core as they are. Extend only the Python spike
next. Use the same PTY contract on a paragraph, list, table, and open fence
that each exceed the terminal height. Also check resize and interruption on
real terminals, since neither prototype can retract provisional rows if the
durable result disagrees. Revisit Go if Python's inline repaint falls short
or shipping a client without a Python runtime becomes a requirement.
