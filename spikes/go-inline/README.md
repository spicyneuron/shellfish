# Inline TUI spike: Go and Python

Both clients can put styled, over-height output in native scrollback **during**
a Shellfish turn while keeping the draft live. Neither needs a ZLE heartbeat,
an alternate screen, or a change to the core. The remaining terminal risk is
real terminal reflow and paste timing, not whether inline streaming is possible.
Keep the shipped client. Prefer Python for the next parity slice if a Python
runtime is acceptable. Prefer Go if a standalone client binary is required.

## Contracts and evidence

Risk ranks the failure's likelihood and impact on an inline replacement, not
the amount of feature code. The source of truth is the shipped
[renderer](../../libexec/tui/render), [editor](../../libexec/tui/editor.zsh),
[controller](../../libexec/tui/controller.zsh),
[resume picker](../../libexec/resume/picker.zsh), and
[PTY suite](../../tests/pty). The [core boundary](../../docs/ARCHITECTURE.md#clients-invoke-turns)
does not change. Clients read, never append to, the transcript. Each submission
starts a new process against the same session path after the last has exited.

Pass means the stated contract was exercised in the shared PTY probe. Partial
means the narrow case passed or the diagnostic ran, but an important part
remains open. Probe names refer to [`probe.py`](probe.py) unless linked.

**Repeatability is not established.** Both clients passed the individual
scenarios, but repeated full runs were not consistently green. There were
startup and completion timeouts in both clients and one Python external-editor
run with missing reply rows after the editor returned. The host was heavily
loaded during the reruns. That is context, not a diagnosis. Do not treat a
targeted pass as production terminal reliability.

| Risk | Feature and shipped contract | Go | Python | Evidence |
| --- | --- | --- | --- | --- |
| Highest | Native scrollback before turn completion, no lost or duplicate rows, live multiline draft stays out of history | Pass | Pass | [`scrollback.py`](scrollback.py): 200 ordered reply rows on 18 × 50, first overflow before the durable assistant record, edit through stream progress. |
| Highest | Styled tall Markdown: single-line paragraph, list, table, closed and still-open code fences | Pass | Pass | `markdown`: each shape exceeds the screen, overflows before persistence, retains its scrolled prefix, and has terminal SGR evidence. Checks the shipped style-with-source-markers contract, not rendered HTML or aligned table columns. |
| Highest | Resize during output without dropping rows or committing the draft | Partial | Partial | `resize_paste_unicode`: 50 → 37 columns at fixed height passes, including wrapping at the new width. Height-shrink diagnostic fails in pyte. Real terminal height changes and history reflow are not verified. |
| High | Cancel and interrupt while preserving core recovery and terminal ownership | Pass | Pass | `cancellation`, `send_now`, `interrupt_and_restore_tty`: partial reasoning, retained draft and queue, priority send, SIGTERM settlement, exit status and tty restoration. |
| High | Steer while streaming, only clear on durable acknowledgement, restore on cancel | Pass | Pass | `steering`, `cancellation`: provider held at its first delta, user record appears after the first assistant, unacknowledged steer is prepended to the next draft. One outstanding steer per client. |
| High | Tool and permission UI tells the user what will run and what access it needs, without editing the draft | Partial | Partial | `permissions`, `tool_and_session_grant`, `reviewer_hold`: approve, deny, stop, session grant, review override and full manifest diff text. Compact previews and timeout updates, not the shipped ticking countdown or full diff theme. |
| High | Durable replay, including session switches and uncertain streams | Pass | Pass | `picker_replay`: 160 history rows, once and in order, then a turn on the selected log. `rewind`, `switch_during_turn`, `stream_recovery`: draft restoration, EOF replay, malformed or mismatched stream. Replay creates a new history boundary and cannot erase already-scrolled rows. |
| High | External editor or pager temporarily owns the terminal | Pass | Partial | `external_handoff`: cooked tty, no painting while the editor owns it even when the turn settles, exact trailing newline, failed edit preserves draft, pager receives a full selected record. Python also had a rerun with missing rows after returning. |
| High | Wide characters, emoji, and bracketed multiline paste while streaming | Partial | Partial | `resize_paste_unicode`: CJK plus a single-code-point emoji, editing a multiline bracketed paste and exact durable input. Grapheme cursor navigation and real terminal paste during repaint remain open. |
| Medium | Multiple turns, queue and drawer during ongoing output | Pass | Pass | `queued_turns`, `completion_drawer`, `startup_hooks`: FIFO and no overlapping append order, completion drawer outlives the queue and stays out of scrollback, startup hooks display while the draft is editable. |
| Medium | Session picker is project-scoped, newest-first, filters ancestors, pages and hands off cleanly | Pass | Pass | `picker_replay`: wrong project and superseded parent omitted, arrow navigation and next page, resume plus Escape, next prompt stays on selected log. Previews of last records larger than 8 KiB are placeholders. |

### Where the prototypes stop

- Markdown styles source text, as the shipped TUI does. A bounded trailing
  row stays mutable. Complete source lines and overflow from an unfinished
  line are printed immediately. Table pipes are styled without looking ahead
  to later column widths. Fence state survives deltas and open fences, with a
  small token highlighter and limited multiline comment and string support.
  This proves the streaming layout, not full Markdown or lexer parity.
  Glamour, Chroma, markdown-it-py, and Pygments are not dependencies. A full
  document renderer would still need an adapter that never rewrites old rows.
- No setup banners, themes, model or usage chrome, slash alias catalog, file
  completion, prompt history, queue management commands, or full config and
  CLI parity. These are primarily presentation or editor work. The spike
  implements only enough of the drawer and command path to stress a live view
  and exercise a real `shellfish command` session switch.
- Clipboard images are not bracketed paste. The shipped client uses a
  host clipboard helper and builds a structured user record. Neither spike
  implements that platform path. Very large steers, multi-tool recovery under
  repeated interrupts, huge transcript throughput, macOS, and terminal
  multiplexers were not measured.
- Transcript switches and recovery make the durable log authoritative for
  the new view. Output already in native scrollback cannot be recalled. A
  full client should explicitly label replay after disagreement, not attempt
  to silently patch earlier terminal history.

## Language and distribution

| | Go | Python |
| --- | --- | --- |
| Inline insertion | Bubble Tea's `tea.Println` inserts above a Bubbles textarea. Ordered commands keep insertion ahead of the next event. Bubble Tea also owns terminal suspend/restore for the external editor. | prompt_toolkit's `run_in_terminal` erases, prints, and redraws. Normal inserts must keep input raw so typing doesn't echo into scrollback. The input is explicitly cooked only for the external editor or pager. |
| What was harder | More process and state plumbing: nonblocking stdin writer, signals, operation completion, ordering UI messages with printed rows. Textarea and renderer can disagree on complex grapheme widths. | Cursor-position replies must be serviced continuously. The harness has to pump the emulator even while waiting for durable records. prompt_toolkit temporarily toggles bracketed paste on redraw and its default Ctrl+] binding consumes a following key unless overridden eagerly. |
| Build and ship | Go 1.26+, Bubble Tea v2, Bubbles v2, Charm ANSI. Build one executable per OS and architecture. Users don't need Go. | Python 3.11+, prompt_toolkit 3.0.52 and its wcwidth dependency. Ship the uv script together with `picker.py`, or package both as an installed entry point for a Python runtime. |

Both distribution options still require an installed Shellfish core. These are
POSIX prototypes. The shared probe uses pyte, which is a test dependency only.

The spike now has about 1,300 Go lines and 850 Python lines before tests. The
shipped TUI and picker total about 4,500 source lines. Revised estimates for a
full client are first-party lines excluding tests, dependencies, and core:

| Work | Go | Python |
| --- | ---: | ---: |
| JSONL lifecycle, projection, replay and permission policy | 750–1,000 | 650–900 |
| Editor, completion, commands, picker and handoff | 750–1,000 | 550–850 |
| Streaming formatting, full previews, themes and terminal recovery | 1,100–1,600 | 900–1,250 |
| **Total** | **2,600–3,600** | **2,100–3,000** |

These are estimates, not reduction targets. Python's smaller client and
working editor handoff make it the first choice for a real-terminal trial.
The standalone artifact and simpler inline insertion are good reasons to
choose Go if deployment or real terminal testing changes the trade-off.

## Reproduce

From the repository root, outside a sandbox that prevents Fence from running:

```sh
(cd spikes/go-inline && go build -o /tmp/shellfish-go-inline .)
uv run --with pyte python spikes/go-inline/probe.py /tmp/shellfish-go-inline
uv run --with pyte --with prompt-toolkit==3.0.52 sh -c \
  'python spikes/go-inline/probe.py "$(command -v python)" "$PWD/spikes/python-inline/main.py"'
uv run --with pyte python spikes/go-inline/scrollback.py /tmp/shellfish-go-inline
uv run --with pyte --with prompt-toolkit==3.0.52 sh -c \
  'python spikes/go-inline/scrollback.py "$(command -v python)" "$PWD/spikes/python-inline/main.py"'
./tests/run
uv run --with pyte ./tests/run pty
(cd spikes/go-inline && go vet ./... && go test ./... && gofmt -l *.go)
uvx ruff check spikes
```

The Python probe runs the client directly with the uv-provisioned interpreter
so the PTY test signals the client rather than an intermediate uv process.
Both probes use temporary projects and homes.
The shipped suite passed all 52 unit targets and seven PTY targets. The
repository's optional line-count report could not run without `tokei`.
Set `SPIKE_SCENARIO` to a probe function name to run it alone. Add
`SPIKE_SHRINK_ROWS=1 SPIKE_SCENARIO=resize_paste_unicode` before either
`probe.py` command to reproduce the separate failing height diagnostic. pyte
clips top rows on height shrink without calling the scrollback recorder.
That diagnostic does not establish whether a real emulator loses them.

### Real terminal gates

Run each command in an actual terminal with a configured Shellfish profile:

```sh
/tmp/shellfish-go-inline "$PWD/bin/shellfish" 'Print 200 numbered Markdown list items, one per line.'
uv run --script spikes/python-inline/main.py \
  "$PWD/bin/shellfish" 'Print 200 numbered Markdown list items, one per line.'
```

At about 50 × 18, paste a multiline draft using the terminal's paste action
while the list streams. Resize to 37 × 14, then to 70 × 24 during the same
turn. After it finishes, scroll up and verify that numbers 1 through 200
appear once, in order, and the draft never appears above the live editor.
Paste `界 é 👩‍💻` on a third draft line. Move left and right across each
grapheme, insert a marker beside the emoji, submit and confirm the exact
user record, with no split grapheme or accidental submission during paste.
Repeat in the terminal and multiplexer combinations intended for release.
For clipboard image parity after implementation, copy a PNG on macOS, paste
it into a streaming draft, and confirm it stays out of scrollback and becomes
one image block in the next durable user record.

Enter submits or queues, Ctrl+O inserts a newline, Ctrl+] steers, Ctrl+X
sends the draft ahead of the queue, Ctrl+G opens the editor, and Ctrl+C
cancels or exits when idle. Use `/resume` for the picker and `/verbose [N]`
for the pager. Both clients accept `--session FILE` **before** the Shellfish
executable argument for explicit replay.
