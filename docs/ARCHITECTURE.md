# Architecture

Shellfish starts from the heretical premise that AI agents are actually simple: an append-only log, an HTTP client, some filesystem operations, and a tiny state machine on top. A perfect fit for plain shell processes and text protocols.

```text
                        ┌────────────────┐
client ─ user prompt ─▶ │  read session  │
   ▲                    │        │       │
   │                    │        ▼       │───▶ provider
   └────── events ──────│   agent loop   │───▶ hook scripts
                        │        │       │───▶ tool scripts
                        │        ▼       │
                        │ append session │
                        └────────────────┘
```

## The transcript is the state

A session JSONL file is the agent's only durable state. Its first line is a header and every later line is one record:

```text
{"type":"session","format_version":1,"cwd":"~/project","created":"...","profile":{...},"model":{...}}
{"type":"user","content":[{"type":"text","text":"Fix the bug"}]}
{"type":"assistant","stop":"end","content":[{"type":"text","text":"Done."}]}
```

The header freezes the resolved profile and model, each in its config file's shape, so together they resolve to the same header. The profile holds the system prompt text, the tool, command, and hook lists, the sandbox selection, and config overrides. Sandbox session grants live in durable state. Each `sandbox/<tool>` state entry holds that tool’s complete additions as `read` and `write` lists of absolute paths and a `domains` list of lowercase host patterns. The latest value wins and `null` clears the additions. The model holds the merged provider, endpoint, and request settings. System prompt sources are frozen as text, while tools, commands, hooks, providers, and manifests (including baseline sandbox access) remain live. Credentials, environment settings such as turn limits, and presentation settings remain external.

Header paths use `@` for the bundled root, `~/` for HOME, or `/` for fixed absolute locations, so a session survives upgrades and moves with its home. The header is never rewritten. `parent` means that this file continues the same conversation. Rewind and compaction set it to the source path and cutoff or snapshot line. Fork, `/new`, and subagent children start separate conversations without a `parent`. The resume picker hides superseded files.

| Durable record | Role |
| --- | --- |
| `command_context` | Command output staged for the next prompt |
| `hook_result` | Lifecycle hook output |
| `user` | User message: prompt text, then any attached images |
| `assistant` | Complete assistant response with text, reasoning, and tool calls |
| `tool_result` | A settled result referencing the call by `id` |
| `state_update` | Model-invisible named state update. The latest exact name wins and `null` clears it |
| `error` | Durable user-facing failure or cancellation, omitted from provider requests |

Tool and hook results store model-visible output in `model_content`, a list of text and image parts. They omit the field when there is no model output.

Provider deltas, hook activity, permission requests, and presentation state are transient. Clients may display them but never write them to the transcript.

[Record numbers](CONFIG.md#record-numbers) are file line numbers. The system assigns no separate IDs.

One session reader defines record validity and ordering, then derives pending work and provider messages from that transcript. Recovery and request construction do not maintain competing session models.

## A turn is the unit of execution

One `shellfish run` process owns the complete transition from user message to final response. A session lock prevents overlapping turns and releases when the process exits. There is no resident agent process.

On macOS and Linux, `shellfish run --background` starts an isolated one-turn process and returns the absolute session path once it starts. The acknowledgement does not mean the prompt was persisted or the turn completed. Inspect the transcript for durable progress. Background output is not streamed.

```text
open and recover session
  -> run submission hooks, optionally switching to a child
  -> append user
  -> request and append assistant
  -> execute and append tool results while requested
  -> apply steering at model stop or after the last result of a tool batch
  -> run stop hooks
  -> clean up
```

The process reduces the transcript to its next step before each one instead of tracking its own position. It appends each canonical record before emitting it to a client. Tool calls stay inert until the provider's complete response has been validated and persisted.

Cancellation keeps any streamed text or reasoning, settles calls whose outcomes are known, marks active or later calls interrupted or cancelled, and appends an error. A write failure stops further mutation.

## The harness is just shell scripts

The core guarantees ordering, validation, persistence, recovery, and cleanup. Everything around it is configurable shell scripts:

- **Providers** make inference API requests.
- **Tools** let the model act.
- **Commands** handle user actions outside the turn. They can display text, stage model context, or derive a session.
- **Hooks** add context and workflow policy at lifecycle boundaries.

Commands, hooks, providers, and sandboxes are trusted and run with your permissions. Shellfish checks each call against its tool's rules and asks for anything more. The sandbox says which calls it can enforce, and runs them. See [Component trust](COMPONENTS.md#environment-and-trust) for credential access and trust rules.

| Owner | Responsibility |
| --- | --- |
| Core | Canonical records, event order, session mutation, recovery, permissions, and cleanup |
| Provider | Request translation, transport, stream parsing, and API-specific validation |
| Command | One user-requested action in place of a prompt |
| Hook | Context or policy before and after core operations |
| Tool | One model-requested action and optional durable state request |

Hooks and tools communicate through JSON, stdout, stderr, and a small control channel. Providers emit normalized JSON events. Components do not receive a mutable session object. See [`COMPONENTS.md`](COMPONENTS.md) for writing tools, commands, hooks, and providers.

## Clients invoke turns

Clients submit prompts and render what they receive. They own interaction and presentation, but rely on `shellfish run` for the agent loop and state. A client replays the durable transcript for history and reads live events from the turn it invoked; both use one presentation vocabulary. Clients never append to a session, recover one, or reinterpret its profile or model.

Types without a leading underscore are durable records already appended by the turn owner. Types beginning with `_` are transient. `_session_load` announces a newly created session. `_session_switch` names the file to follow and may supply a `draft`. A turn may continue after a switch. If a live outcome becomes uncertain, the client discards its transient view and replays the file instead of guessing.

On `run --jsonl`, stdin starts with a `user` record. While a turn is active, send another `user` record to steer or `{"type":"_tool_permission_response","id":"…","decision":"…"}` to answer an access request. A steer is accepted only when it appears as a durable `user` record on stdout. Queueing and cancelling to send a new prompt are client responsibilities.

`SIGUSR1` or `SIGINT` cancels a turn with exit 130. `SIGHUP` and `SIGTERM` interrupt with exits 129 and 143. Exit 0 means the operation completed, including a submission denied by a hook. Exit 1 reports an execution failure and exit 2 reports invalid invocation or initial input.
