# Components

Components are executable directories that extend Shellfish. Tools let the model act, commands handle user actions, hooks supply context and workflow policy, providers connect inference APIs, and sandboxes enforce tool access.

See [Configuration](CONFIG.md) for setup, reference lookup, and runtime settings, [Profiles](PROFILE.md) for agent composition, and [Models](MODELS.md) for inference configuration and standalone requests. Use the [bundled tools](../share/tools/), [commands](../share/commands/), [hooks](../share/hooks/), [providers](../share/providers/), and [sandbox](../share/sandboxes/fence/) as starting points.

## Selection and execution

Install custom components in the selected Shellfish directory:

```text
tools/TOOL/
commands/COMMAND/
hooks/HOOK/
providers/PROVIDER/
sandboxes/SANDBOX/
```

Tools, commands, and hooks require an executable `run`. Providers supply `run` for conversations, `decide` for decisions, or both. An optional `manifest.json` or `manifest.jsonc` describes the component, with an absent manifest treated as `{}`. Each role requires its own metadata, such as a tool's description and input schema or a hook's lifecycle.

Scripts normally run from the session working directory. The sandbox component controls the working directory and paths its tool sees. Shellfish isolates component process groups and cleans up ordinary descendants on completion or cancellation. Components must finish their own subprocesses, and daemonizing is unsupported.

Missing or invalid active components fail session creation, except for sandboxes. When none of its sandboxes is available, a profile refuses sandboxed calls without preventing the session from opening. Manifests are read on each invocation, so edits apply to later runs. Profiles select tools, commands, hooks, and the sandbox. Models select providers.

## Environment and trust

Credentials follow the [environment rules](CONFIG.md#environment), including exported-variable precedence over `.env`.

Commands, hooks, providers, and sandboxes are trusted programs running with user permissions. Commands, hooks, and providers inherit the process environment and receive every `.env` value. Tools receive only the `.env` names their manifest's `environment` list declares. Unsandboxed tools also inherit the process environment. Sandboxed tools start clean apart from declared and Shellfish-provided values, plus sandbox-provided settings such as network proxies.

A key kept only in `.env` is invisible to tools that do not declare it. Choosing a custom hook, command, or provider gives that program access to your credentials.

Tools, commands, hooks, and sandboxes receive their own merged settings as `SHELLFISH_CONFIG`. Declare defaults in the manifest's `config` object. A profile overrides those values by component name. Components validate the settings they consume.

Profile `config` entries that do not name a selected component are available as `SHELLFISH_SHARED_CONFIG`. For example, the `skill` tool, `/skill`, and `skills/list` use the same shared `skills` filter.

Tools, commands, and hooks receive `SHELLFISH_SESSION`, `SHELLFISH_EXECUTABLE`, `SHELLFISH_DIR`, and `SHELLFISH_SHARE_DIR` alongside their configuration. Hooks also receive the model and turn context. Use public `shellfish` commands to compose workflows rather than modifying transcript files directly.

## Sandboxes

A sandbox component requires an executable `run` and a manifest listing which [access rules](PROFILE.md#sandbox) it can enforce in `capabilities`. Include `processes` if it confines everything a tool does, not just the paths a call names. When a call needs anything the sandbox omits, Shellfish asks to run it with full permissions instead. An optional `requires` names the program it needs on `PATH`, so a profile can fall back to another sandbox. Shellfish handles approvals and passes resolved access to the sandbox. The sandbox handles enforcement, including how host paths map to the tool's working directory and filesystem. The sandbox gets its own `SHELLFISH_CONFIG` and passes the tool's settings from the launch request's `config` to the tool as its `SHELLFISH_CONFIG`.

Optional `start` and `end` scripts bracket a sandbox session within a turn. A sandbox starts only when an authorized call needs it. Calls in the turn can share sandbox state, which is cleaned up when the turn finishes or is cancelled. Fence needs no setup or teardown. Its built-in command blocklist is an extra protection specific to that component.

The bundled `fence` sandbox confines whole processes. The bundled `basic` sandbox adds no confinement: Shellfish has already checked the paths a call names, so `basic` just runs it.

## Channels

Tools, commands, and hooks use these channels. Providers use their own [response protocol](#providers).

| Channel | Audience | Contents |
| --- | --- | --- |
| stdout | Model | Context or tool result text |
| stderr | User | Text shown through the `user_text` template |
| fd 3 | Shellfish | Newline-delimited JSON control lines |

Nothing on stdout means no model text. Tools should report errors there so the model sees them. A manifest's `max_capture_kb` overrides the shared capture limit in kilobytes. Oversized stdout and stderr retain their tails behind an `[output truncated]` marker.

Malformed tool control output fails that call without ending the turn.

Tools and hooks can request durable named state with control lines such as `{"state_update":[{"name":"example/status","value":{"ready":true}}]}`. The latest exact name wins, and `null` clears it. Accepted tool and hook state updates survive later component failure. Sandbox grant state is reserved and cannot be written by tools or hooks. Hooks also use fd 3 for lifecycle actions. Close fd 3 before starting an untrusted child so it cannot send control lines.

## Presentation

The optional `user_text` manifest field controls display for tools, commands, and hooks. Templates can use `${input}`, `${input.FIELD}` for declared tool properties, `${output.stdout}`, and `${output.stderr}`. Strings insert literally, other values insert as JSON, and missing values insert empty. Without a nonempty rendered template, the component shows nothing.

The first line is a header, optionally starting with a bold label such as `**Read** ${input.path}`. Headers take no trailing colon. `user_preview_lines`, a line count or `"full"`, overrides the client's preview limit.

Templates render while the component runs with empty output, then again when it settles. Only settled text is stored, so replay does not depend on current manifests. Refused, skipped, or interrupted calls receive a reason through `${output.stderr}`.

## Tools

A tool manifest describes its model-facing interface and execution policy:

```json
{
  "description": "Read one project file.",
  "input_schema": {
    "type": "object",
    "additionalProperties": false,
    "required": ["path"],
    "properties": {"path": {"type": "string", "minLength": 1}}
  },
  "sandbox": {
    "access": {"read": ["."]},
    "paths": {"read": "path"}
  },
  "environment": ["TOOL_SETTING"],
  "user_text": "**Read** ${input.path}\n${output.stdout}"
}
```

`description` and an object `input_schema` are required. Every tool is sandboxed unless its manifest sets `"sandbox": false`, which runs it with user permissions and never asks. Use that only for a tool whose access the model cannot steer. The optional `access` object declares baseline [access rules](PROFILE.md#sandbox). Relative paths resolve from the session directory. Without it, the tool has no project file or network access until you approve some. `environment` lists the variable names the tool needs. Sandboxed tools receive the filtered environment described above, access to platform temporary storage, and read access to the installed `share/lib/` helpers. That directory contains distributable helper code, not credentials or runtime state. Loading a helper does not change the caller's permissions. Tools own their temporary-file cleanup. See [Sandbox](PROFILE.md#sandbox) for session grants and request approval.

Shellfish calls `run` without arguments, passing one input object on stdin with sandbox request fields removed. The tool validates input before using it. A nonzero exit is a normal tool result, not a failed turn. Tools cannot take lifecycle actions.

`sandbox.paths` names the input property holding the path for each kind of access, such as `{"read":"file_path","write":"file_path"}`. Shellfish checks those paths before every call. Declaring it promises that the tool touches no others. An omitted input uses the property's schema default. For a tool that reads a whole folder, end the name with `/**`, such as `{"read":"path/**"}`. The tool then receives a list of the files it may read there in place of the path.

Tools and hooks can return images through `content` control lines, such as `{"content":[{"type":"image","url":"data:image/png;base64,..."}]}`. Parts can be text or base64 PNG, JPEG, GIF, or WebP images. Content follows stdout and is subject to `SHELLFISH_MAX_CONTENT_KB` rather than the capture limit.

## Hooks

A hook manifest declares its lifecycle with `on`, such as `{"on":"stop"}`. An optional `match.pattern` jq regular expression filters invocations. A nonmatching hook is skipped. Without a filter, it runs for every invocation at that lifecycle.

| Lifecycle | Purpose | Arguments | stdin | Available actions |
| --- | --- | --- | --- | --- |
| `session_start` | Add context once when creating a session | None | Empty | None |
| `user_prompt_submit` | Add context or handle a prompt before submission | None | Exact prompt | `deny`, `switch` |
| `pre_tool_use` | Gate a tool call | `NAME ID` | Tool request JSON | `deny` |
| `permission_request` | Review requested sandbox access | `NAME ID` | Tool request JSON | `approve`, `deny` |
| `post_tool_use` | Add context after a durable tool result | `NAME ID` | Tool response JSON | None |
| `stop` | Check whether a turn may finish | `REQUEST_COUNT` | Final assistant text | `deny` |

`NAME` and `ID` are the tool name and call ID. A tool request contains `turn_id`, `tool_name`, `tool_use_id`, and `tool_input`, the input the tool receives. A permission request adds `sandbox_access` with the agent's `reason` and either `unrestricted: true` or the `read`, `write`, and `domains` it needs beyond existing grants, with paths resolved. A tool response adds `tool_response` with `stdout`, `stderr`, and `exit_code`. `REQUEST_COUNT` is the number of provider requests made in the turn.

Hooks run in profile order. Without an action, the next hook runs. A successful action ends the list except for a submission switch, which continues with the remaining hooks on the derived session. Earlier hooks are not rerun. Hook output settles on exit 0, and a nonzero exit fails the operation, except that permission review failures defer to the user. Context reaches the model grouped by lifecycle and script name.

Hook attachments follow the same lifecycle placement as text context and persist in the transcript. Invalid or oversized content fails the hook without storing its output.

Hook actions are JSON lines on fd 3, such as `{"action":"deny","reason":"Run the tests first"}`. A `reason` holds at most 1000 characters. The last action from a hook applies after exit 0. At submission, `deny` stops the prompt from being written. At `pre_tool_use` it refuses the call, and at `stop` it continues inference after settled model text.

Permission review hooks may attach a `reason` to either `approve` or `deny`. Their decisions apply automatically after a grace period unless the user takes control or answers first. An `approve` grants specific access or unrestricted execution for one call, never for the session. `pre_tool_use` denials remain binding.

At submission, `{"action":"switch","path":"/absolute/child.jsonl"}` continues the same prompt on a derived session. The core emits `_session_switch` before submitting the prompt there. Tool hooks cannot rewrite inputs or results.

## Commands

Chat dispatches `/NAME` to `shellfish command SESSION NAME [ARGUMENTS]`, outside the turn. `shellfish run` never interprets slash commands. Its manifest requires a user-facing `description`. The optional `name` sets the slash name without changing the folder selected by the profile. It defaults to the folder name. Optional `arguments` supplies a usage hint and enables `/NAME ARGUMENTS`, where the arguments may span lines. Set `requires_arguments` to `true` alongside `arguments` to show usage instead of running when the argument text is empty. Text after a command without `arguments` also shows usage. Optional `aliases` supplies alternate names. Names and aliases must be unique within the profile.

```json
{"description": "Copy a numbered record", "arguments": "[N]", "aliases": ["c"],
 "user_text": "${output.stderr}"}
```

Shellfish calls the command's `run` with argument text on stdin. Stdout becomes model context for the next prompt. The core appends it under the session lock and emits the durable `command_context` record. Stderr supplies display text, optionally through the manifest's `user_text` template. Display text without context is a transient `_notice`. A nonzero exit fails the command, not a turn. Shellfish reports the command's stderr as the error detail when present, without updating the transcript.

Commands can also send `state_update` control lines. The core appends the updates under the session lock only after successful command execution. A command can send one JSON session result on fd 3 instead. `{"line":N}` continues from a prefix through line N and can include a `draft`. `{"fork":N}` copies through line N into a separate conversation. `{"path":…}` names an existing session in the same directory. `{"transcript":true}` asks the core to publish the transcript prepared at `$SHELLFISH_COMMAND_STATE/derived`. The core emits `_session_switch` with the child path and optional draft. Commands that derive from history read the snapshot at `$SHELLFISH_COMMAND_STATE/source`.

Commands also receive `SHELLFISH_COMMANDS`, a JSON array of the profile's command names, descriptions, arguments, and aliases, so a help command can list what is available.

## Providers

Put a provider directory under `providers/` and select it through the model's `provider` field. It supplies an executable `run` for conversations, `decide` for decisions, or both. An optional `manifest.json` or `manifest.jsonc` supplies a default `endpoint`, which a model can override.

Shellfish invokes the provider once per request with JSON on stdin. The provider translates the request to its API and returns normalized output, keeping API-specific parsing and validation inside the provider. Conversation providers may stream text and reasoning deltas, then return one complete assistant response. Streamed text must be complete, because chat does not redraw it from the response. Decision providers return one result object. Diagnostics go to stderr, and success requires exit 0.

An optional `context_window` executable discovers capacity without generating a response. Failed discovery leaves capacity unknown rather than failing inference.

In a conversation request, tool result `content` is an ordered list of text and image parts, empty if there is no context or output.

Use the [bundled providers](../share/providers/) as starting points and the [request definitions](../lib/provider.jq) for the normalized input and output shapes.
