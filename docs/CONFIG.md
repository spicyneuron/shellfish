# Configuration

Shellfish keeps configuration in one selected directory, typically `~/.shellfish/`. Profiles define agent behavior, models define inference requests, and runtime settings stay external to sessions.

| Home | Job | Frozen in a session |
| --- | --- | --- |
| [`models/NAME.jsonc`](MODELS.md) | Configures the provider, endpoint, and request parameters | Yes |
| [`profiles/NAME.jsonc`](PROFILE.md) | Selects system prompts, tools, commands, hooks, and sandbox settings | Yes |
| `.env` and the environment | Credentials and core runtime settings | No |
| `tui.jsonc` | Themes and preview limits | No |

## Setup

```sh
shellfish init
# Replace MODEL in models/default.jsonc and add credentials to .env.
shellfish
```

All bundled profiles work without `init`. Supply a model with `-m` and any required credentials through the environment.

`init` copies the bundled default profile, plus [`share/template/`](../share/template/), into the selected Shellfish directory, keeping existing files. These become yours to edit: the default profile, model stub, environment and TUI settings, and the starter `skill-creator` skill. The other profiles, prompts, and executable components remain bundled.

See [Profiles](PROFILE.md) for bundled profiles and customization, [Models](MODELS.md) for providers and credentials, and [Components](COMPONENTS.md) for writing your own extensions.

## Directories

One Shellfish directory holds profiles, models, system prompts, skills, components, `tui.jsonc`, `.env`, `sessions/` grouped by project directory, and `scratch/` for private temporary files.

Shellfish selects it in this order:

1. `SHELLFISH_DIR`, when set.
2. The nearest `.shellfish` directory above the working directory.
3. `~/.shellfish`.

For example, commands run from `/work/app` or its subdirectories use `/work/app/.shellfish` when it exists, unless `SHELLFISH_DIR` or a nearer `.shellfish` takes precedence. This directory replaces `~/.shellfish` for both configuration and session storage. Missing files do not fall back to `~/.shellfish`.

Only use configuration directories you trust. A project's `.shellfish` can select hooks, commands, providers, and sandbox components that run outside the tool sandbox with your permissions.

`--continue` and `--resume` search the selected directory's sessions. Subagents, hooks, and tools receive the same `SHELLFISH_DIR`.

## References

Every reference in a profile or model file, and every option that takes one, follows one rule. A reference starting with `/`, `~/`, `./`, `../`, or `@` is a path, where `@` is the bundled root just as `~` is home. A relative path resolves against the file that contains it, or against the working directory on the command line. Anything else is a name, which resolves in its kind's directory, yours first, then bundled. Profile and model names gain `.jsonc`, and a name may be nested, such as `openai/sol`.

Your file or component shadows the bundled one of the same name. A path still reaches the bundled one, such as `@profiles/default.jsonc` or `@tools/shell`.

See [Session configuration](ARCHITECTURE.md#the-transcript-is-the-state) for what freezes with a session and what stays live.

## Environment

Credentials and core runtime settings live in exported variables or `.env` in the Shellfish directory. Exported values win. Both stay external and are read for each invocation, so changes apply to existing sessions too.

| Variable | Default | Meaning |
| --- | --- | --- |
| `SHELLFISH_MAX_REQUESTS_PER_TURN` | `100` | Provider requests per turn |
| `SHELLFISH_MAX_TOOL_CALLS_PER_REQUEST` | `25` | Tool calls per response |
| `SHELLFISH_MAX_CAPTURE_KB` | `32` | Kilobytes kept from each component stream, overridable by a manifest |
| `SHELLFISH_MAX_CONTENT_KB` | `5120` | Kilobytes of one user message, of tool or hook control lines, and of one invocation's model content such as images |
| `SHELLFISH_FILTER_UNICODE_TAGS` | `1` | Replace invisible Unicode tag characters in printed tool, hook, and command output with `�`, since they can hide instructions from you. `0` keeps them, as the England, Scotland, and Wales flag emoji need |

Keep credentials in `.env` or the environment, not in profile `config`. See [Component trust](COMPONENTS.md#environment-and-trust) for which programs receive these values.

## Chat

Run `/help` for the active profile's commands and editor keys. Client-owned `/refresh`, `/resume`, `/quit`, `/queue`, and `/verbose` commands do not run a turn. `/refresh` rerenders the current session, and `/quit` exits chat. `/verbose` (or `/v`) opens the session's expanded output in `$PAGER`, else `less -R`, and returns to the same chat on exit. Use `/verbose N` to view just record N.

| Key | Action |
| --- | --- |
| Enter | Submit a prompt, or queue it behind an active turn |
| Ctrl-C | Cancel the active turn, leaving queued prompts pending |
| Ctrl-X | Send the draft, or else the first queued prompt, interrupting an active turn |
| Ctrl-] | Steer the active turn with the draft |
| Ctrl-G | Edit the draft in `$VISUAL`, else `$EDITOR`, else `vi`, without sending it. A failed editor keeps the original draft |
| Ctrl-Return, Cmd-Return | Send now, when supported by the terminal |
| Ctrl-V | Paste a clipboard image as an `[Image: PATH]` marker |

Sending now waits for cancellation to settle before starting the new turn. Steering keeps the same turn and submits after the model stops or after the last tool result of the current response. If the turn exits before accepting the steer, its text returns to the editor. The remaining queue is preserved and resumes automatically afterward. Use `/queue drop N` or `/queue clear` to remove pending prompts. Run `/queue` on its own for queue help.

Clipboard images use `wl-paste` or `xclip` on Linux and shrink to at most 2000 pixels on the long edge when ImageMagick or `sips` is present. Sending a prompt attaches each marker's PNG, JPEG, GIF, or WebP file.

### Record numbers

Record N is line N of the current JSONL file. The header is line 1, and records that chat does not show still count. Numbers in a derived file refer to that file, not to its source.

Use `/copy N` to copy record N. `/fork N` opens a new session containing everything through N. `/rewind N` opens a new session ending before the selected prompt was submitted and restores the prompt's text as an editable draft. Without a number, `/copy` copies the latest text, `/fork` keeps the current history, and `/rewind` restores the last prompt. None changes the source file.
If submitting the prompt triggered auto-compaction, `/rewind` keeps the compacted history and removes the prompt’s hook records, regardless of hook order. It also removes hook records from rejected submissions immediately before that prompt. Rewinding a prompt saved before submission records were marked leaves its hook records in place.

## Rendering

`tui.jsonc` merges over [`share/tui.jsonc`](../share/tui.jsonc) and is read on every run, so a reopened session renders with current settings.

| Field | Meaning |
| --- | --- |
| `theme_mode` | `auto`, `light`, or `dark` |
| `theme_light`, `theme_dark` | Selected names under `themes` |
| `themes` | Partial named `#RRGGBB` palettes |
| `preview_lines_reasoning` | Collapsed reasoning lines or `"full"` |
| `preview_lines` | Collapsed component-output lines or `"full"` |

`--verbose` temporarily makes both preview limits `"full"`. A hook or tool manifest's `user_preview_lines` overrides the global limit. See [`tui.schema.json`](../share/tui.schema.json) for the exact fields and [Presentation](COMPONENTS.md#presentation) for component templates.
