# Profiles

A profile selects an agent's system prompts, tools, commands, hooks, and sandbox. Together these form its harness: the behavior around Shellfish's shared execution loop. The [model](MODELS.md) is selected separately.

See [`CONFIG.md`](CONFIG.md) for setup, directory selection, and reference lookup, and [`COMPONENTS.md`](COMPONENTS.md) for writing tools, commands, and hooks. See [`profile.schema.json`](../share/profile.schema.json) for the profile schema.

## Selection

`-p REF` or `--profile REF` selects a profile file, and `-p JSON` supplies one inline. Without the option, Shellfish uses your `profiles/default.jsonc`, falling back to the bundled default. Use `-p '{}'` to start with an empty profile and select the agent's parts through command-line options alone.

For example, a review profile can select only the file reader.

```jsonc
// profiles/review.jsonc
{
  "system": ["review.md"],
  "tools": ["read_file"],
  "commands": ["help", "compact"],
  "hooks": ["project/instructions"]
}
```

```sh
shellfish -p review
shellfish -p '{"tools": ["read_file"], "system": [{"text": "Review without editing."}]}'
```

| Field | Meaning | Command-line option |
| --- | --- | --- |
| `sandbox` | Sandbox, list of sandboxes in order of preference, or `false` | `--sandbox REF\|JSON` |
| `system` | Prompt files or inline `{"text": "..."}`, concatenated in order | `--system REF\|JSON` |
| `tools` | Tools exposed to the model | `-t, --tool REF` |
| `commands` | Commands the user runs as `/NAME` instead of submitting a prompt | `--command REF` |
| `hooks` | Hooks run in listed order within their declared lifecycle | `--hook REF` |
| `config` | Component overrides and shared settings | `--config JSON` |

Profiles do not inherit from each other, since a profile is short enough to copy. Only named components are active, and unused files are inert.

List options repeat and append to the selected profile for one session. Repeated `system`, `tools`, `commands`, and `hooks` references collapse to the first.

```sh
shellfish -p '{}' --sandbox fence --system ./review.md -t read_file
```

### Settings and session lifetime

Shellfish reads ordinary prompt files as text. When creating a fresh session, it runs executable prompt files in order and uses their stdout as text. They run from the session directory with your permissions, without arguments or input. Only select executable prompt files you trust. A nonzero exit prevents session creation.

The session header stores the combined text. Resuming or forking a session does not read the files or run them again. Editing a profile or its prompt files affects fresh sessions only.

Keep credentials out of `config`. Each component declares defaults in its manifest. To override them, put settings under the component's directory name, such as `config.read_file` or `config.fence`. For hooks under `hooks/`, use the full name below that directory, such as `config["sandbox/approver"]`. Objects merge recursively. Lists and scalar values replace defaults. Strings that look like paths remain unchanged, except in sandbox access rules.

Use `--config` to merge a JSON object over the selected profile's `config` for a new session. Repeated flags merge left to right, with the same rules for objects, lists, and scalars.

```sh
shellfish --config '{"read_file":{"image_quality":60}}'
```

Selected components must have distinct config keys. Shared settings such as `config.skills` stay under their own name. Config overrides freeze with the session, while manifest defaults are read when Shellfish loads components.

## Sandbox

Each tool has access rules. Shellfish runs a call that stays inside them, and asks you when a call goes outside them or cannot be checked. Protected files are refused without asking.

The sandbox decides which calls can be held to the rules:

| Sandbox | What it can hold to the rules |
| --- | --- |
| `fence` | Any tool, using [Fence](https://github.com/fencesandbox/fence) on `PATH` |
| `basic` | Only tools that name the paths they use, such as `read_file`. Every `shell` call asks to run with your full permissions |

`basic` trusts a tool to use only the paths it names, and does not contain processes.

Without a setting, Shellfish uses Fence when it is installed and `basic` otherwise. Set `sandbox` in a profile, or pass `--sandbox`, to choose:

```jsonc
"sandbox": ["fence", "basic"]  // the first one that works on this machine
"sandbox": "fence"             // only Fence, refusing calls when it is missing
"sandbox": false               // no protection: tools run with your permissions
```

A few bundled tools always run outside the sandbox without asking: `skill`, `subagent`, `git`, `fetch_url`, and `search_web`. A subagent's own tools follow its profile.

A tool declares its baseline in its manifest. Override it under `config.NAME.sandbox.access`:

```jsonc
"config": {
  "shell": {"sandbox": {"access": {
    "read": [".", "~/.cargo", "~/go/pkg"],
    "write": [".", "~/.cache/uv"],
    "domains": ["github.com", "*.npmjs.org"]
  }}},
  "read_file": {"sandbox": {"access": {"read": [".", "~/reference"]}}}
}
```

Access rules use the same fields in a tool manifest and a profile:

| Field | Meaning |
| --- | --- |
| `read`, `write`, `execute` | Paths the tool may read, write, or execute from |
| `deny_read`, `deny_write` | Paths and patterns to protect even when access is granted |
| `domains` | Websites the tool may reach. Use hostnames, `*.example.com` for subdomains, or `*` for all domains |
| `pty` | Allow the tool to allocate a pseudo-terminal |
| `local_bind` | Allow local listening sockets |
| `local_outbound`, `local_ports` | Allow outbound connections to all local ports, or only the listed TCP ports |

Each supplied field replaces its default. Include `"."` to keep the session directory when setting a path list, or use `[]` to clear a list. Denies take precedence over access grants. Paths need not exist. Paths starting with `./` or `../` resolve against the profile file's directory, or the working directory in `--config` and inline profiles. Other relative paths and patterns are relative to the session directory. Use `~` for home paths and `@` for paths in the bundled Shellfish directory.

If no selected sandbox is available, Shellfish refuses sandboxed calls instead of running them unprotected.

Without a baseline or an adjustment, Shellfish grants no project file or network access. Sandboxed tools retain temporary-directory access and read access to the installed `share/lib/` helpers, subject to deny rules. By default, Shellfish protects files that usually hold secrets in any folder, such as `.env`, `.netrc`, `.npmrc`, and `*.key`. Other private files, such as those in `~/.ssh`, are protected by being outside the session directory, so do not grant your whole home directory. It also blocks writes to `.shellfish` directories, `.git/config`, and `.git/hooks`, because their contents run outside the sandbox. `write_file` and `edit_file` cannot write anywhere in `.git`. A `SHELLFISH_DIR` with another name inside a writable path is not protected by that rule. A manifest or a profile can replace either deny list without changing the other. If you replace a deny list, include every protection you still want.

`list_files` may show a protected filename. `grep_files` skips protected files unless the sandbox is off.

`/sandbox` lists profile adjustments and session grants by tool, and `/sandbox shell` shows them for one tool. `/sandbox shell +read ~/reference` adds a `read` grant, and `/sandbox shell +domain github.com` adds a `domains` grant. Use `-read` or `-domain` to remove a session addition. These commands cannot remove permissions from the frozen profile or the tool's baseline.

### Sandbox access approval

Every sandboxed tool lets the model request specific access with `request_sandbox_access`, naming `read` or `write` directories or `domains` and a `reason`. Relative paths resolve against the session directory. Approved access keeps the call sandboxed. Shellfish makes the request itself when a call names a path outside the rules, or when the sandbox cannot hold the call to them. For a new file, it asks for the nearest folder that exists.

The model can instead request `unrestricted: true`, with a reason and no listed access. Approval runs that one call with your full permissions, including access to protected files, and cannot be kept for the session. Approving listed access for the session appends a grant to the current session without switching files.

The approval prompt appears immediately and shows the operation alongside the requested access, with paths resolved against the session directory. Permission review hooks run alongside it. Your answer takes priority and cancels an unfinished review. Otherwise, a reviewer's verdict applies ten seconds after it arrives. Pressing another key takes control, so no verdict applies and the full 120-second wait restarts. If reviewers defer or fail, the prompt waits for your decision. Unanswered prompts are denied after 120 seconds. Without an interactive client, such as in scripts and background subagents, reviewer decisions apply immediately; without a decision, access is denied.

The user can approve specific access for the rest of the session, which adds it to the session's grants as `/sandbox` would and tells the model it can reuse that access. Later requests ask only for access beyond the tool's effective policy, including manifest access, profile overrides, and session grants. Unrestricted execution always requires a fresh approval, and reviewers approve only one call. Requests receive a pending, approved, denied, or cancelled badge independently of component display templates.

## Bundled profiles

Select a profile with `shellfish -p NAME`. None requires `init` or Fence. Without Fence, `shell` asks before every command. The model is selected separately. If you use a hosted model, it still receives the file contents you ask the agent to read.

| Profile | Use it for | Tools |
| --- | --- | --- |
| [`default`](../share/profiles/default.jsonc) | Notes, prose, local files, and fixed Git operations without model access to shell or web tools | `read_file`, `edit_file`, `write_file`, `list_files`, `grep_files`, `skill`, `git` |
| [`shell`](../share/profiles/shell.jsonc) | Small local tasks that need commands | `shell`, `read_file`, `skill` |
| [`web_search`](../share/profiles/web_search.jsonc) | Web research without local file tools or injected project context | `search_web`, `fetch_url` |

The bundled `web_search` profile puts today's date in the system prompt when a session starts.

| Tool | Role |
| --- | --- |
| `read_file` | Read text with line numbers or view an image, which needs ImageMagick or `sips` |
| `edit_file` | Replace exact text and return a diff |
| `write_file` | Create or overwrite a text file and return a diff |
| `list_files` | List a folder or match file paths with a glob such as `**/*.md` |
| `grep_files` | Search a file or folder with an extended regular expression (`grep -E`). Set `ignore_case: true` to ignore case. Skips `.git` directories and appears as **Search** in chat |
| `shell` | Run one zsh command with a timeout. Oversized output is saved to a temporary file. You see its tail, and the model gets its size and path |
| `search_web` | Search through Exa |
| `fetch_url` | Fetch a page as Markdown through Jina Reader |
| `skill` | Load an advertised Agent Skill |
| `git` | Inspect status, dated history, differences, or earlier file contents. Commit named files, or pull or push the current branch's upstream |

The `git` tool runs outside the sandbox so your Git configuration, identity, and credentials work normally. It skips Git hooks, which could run project files as commands. Use `/shell git commit` when you want them. It does not take arbitrary Git arguments or force a push. For `commit`, supply a message and exact file paths. Other staged files are not included. `pull` requires Git 2.38 or newer. It fetches the upstream and checks the merge before changing the local branch, index, or working tree. If the trial merge finds conflicts, it reports the files without merging.

For `log`, `diff`, and `show`, you can select a `revision` and narrow to one literal `file` path relative to the working directory. The revision defaults to HEAD. `log` lists up to 15 commits with dates. To look further back, start another page at an older commit, such as the parent of the last result. `diff` compares the revision with the working tree. `show` with a file returns its contents at the revision, not a diff.

`read_file` defaults to WebP at quality 75 and at most 2000 pixels on the long edge. Set `"config": {"read_file": {"image_format": "jpeg", "image_quality": 60, "image_max_edge": 1024}}` to choose `webp`, `jpeg`, or `png`, quality 1 to 100, and a long edge of 1 to 8000 pixels. Smaller images can cost fewer tokens. Anthropic refuses images over 2000 pixels on a side once a request holds more than 20 images, so a larger limit can break long sessions. Without ImageMagick, images needing re-encoding become JPEG when `sips` cannot write the chosen format. An image already in the chosen format and within the size limit is sent unchanged.

The `default` and `shell` profiles load project context, advertise available skills, and report grants unless the sandbox is off. Only `shell` loads Git context and reports Git identity changes. All three profiles compact automatically near a known context-window limit.

The startup hooks in `default` and `shell` record context once:

| Hook | Context |
| --- | --- |
| `project/environment` | Date, platform, project tree, and available commands |
| `git/environment` | Branch or commit, recent commits, and working-tree summary (`shell` only) |
| `project/instructions` | `AGENTS.md`, falling back to `CLAUDE.md` |
| `skills/list` | Skills the `skill` tool can load |
| `sandbox/grants` | Initial per-tool read, write, and domain grants, unless the sandbox is off |

The bundled commands are selected by the profile:

| Input | Action |
| --- | --- |
| `/help`, `/h` | Show the profile's commands and editor keys |
| `/new` | Start a session with the active profile |
| `/fork [N]` | Branch through record N |
| `/rewind [N]` | Branch before user record N and restore its text |
| `/compact [INSTRUCTIONS]` | Summarize older conversation into a child session, optionally steering the summary |
| `/compact_tools` | Clear older tool results into a child session without summarizing |
| `/copy [N]` | Copy the latest or selected record |
| `/shell COMMAND` | Run a user-authored command and stage its output as context, saving oversized output as the `shell` tool does |
| `/skill NAME` | Load a skill as context for the next prompt |
| `/sandbox [TOOL [OP VALUE]]` | Inspect or update a tool's effective policy or change its session grants |

`default` and `shell` include `/shell`, `/skill`, and `/sandbox`. `/shell` is a user command, not a model tool, so you can type `/shell mv ...` or `/shell rm ...` in `default` without giving the model shell access. See [Chat controls](CONFIG.md#chat) for client-owned commands, editor keys, and queued prompts, and [Record numbers](CONFIG.md#record-numbers) for command targets.

Both compaction commands leave the source unchanged and open a child through the client. Startup context and the first user message are protected outside the recent-history allowance. They preserve recent turns' model-visible content in full, targeting 80 KiB of text and always keeping the latest turn. `/compact` summarizes the older conversation into the first user message, alongside the original user request preserved verbatim. Later compactions replace that summary rather than accumulating summaries. `/compact_tools` instead replaces older tool results, including images, with omission markers while preserving the conversation, tool calls, and exit status. Neither command creates a child when there is nothing to reduce. Automatic compaction switches to the child and continues the pending prompt there.

### Skills

Skills come from these sources in precedence order:

1. `.agents/skills/` in the working directory.
2. `skills/` in the selected Shellfish directory.
3. `.agents/skills/` beside that directory, only when it is named `.shellfish`.

With `~/.shellfish`, the last source is `~/.agents/skills/`. A project's `.shellfish` uses that project's `.agents/skills/` instead. There is no bundled skill fallback.

Set `"config": {"skills": ["skill-creator", "code-review"]}` to allow only those literal names. Omit `config.skills` to allow every discovered skill, or use `[]` to allow none. Missing names are ignored. The filter controls advertising, the `skill` tool, and `/skill`, not filesystem permissions.

A skill with `disable-model-invocation: true` is user-only. It is never advertised to the model or loaded by the `skill` tool, and loads only through `/skill`.

## Optional bundled components

### Tool quota

Add `"nudge/tool_quota"` to a profile's `hooks` to remind the model to give the user a brief progress update. The reminder accompanies the tenth tool result since the last assistant message with text, and every result after that until another assistant message contains non-empty text. All tools count. Tool output and hidden reasoning do not reset the count, and the hook never blocks tools.

Set `config["nudge/tool_quota"].max_calls` to a positive integer to change the limit. The default is `10`.

### Subagents

Add `"subagent"` to a profile's `tools` to delegate separate tasks. A subagent can fork the conversation or start fresh, run in the background, report progress, and accept a follow-up task after finishing.

Both modes use the parent's profile and model unless a fresh start selects alternatives you offer. The model sees only the choices and descriptions in the parent's config:

```jsonc
"config": {"subagent": {
  "profiles": {"shell": "Handle small tasks that need commands"},
  "models": {"fast": "A cheaper model for simple lookups"},
  "max_active": 4
}}
```

Without the choice lists, every subagent uses the parent's profile and model. Subagents cannot launch their own subagents. Commands are user actions, so a task that looks like `/NAME` is an ordinary prompt. `max_active` is a positive integer, default `4`, limiting running subagents per parent. A subagent holds its slot only while its turn runs. Supplied settings freeze with the session.

Background work returns control after launch. Inspection distinguishes running work from a stopped subagent without a final outcome. Continuing a stopped subagent recovers unfinished work. A subagent killed during its stop hooks can appear settled, and those hooks do not run again.

### Self-review

Add `"nudge/self_review"` to a profile's `hooks` to review each final answer against the user's intent before the turn finishes. It is not enabled by default. A rejection sends the agent reminders for the blocking questions, followed by the reviewer's reason, so it can continue. Failed or invalid reviews let the turn finish and display why. By default, at most two consecutive rejections are allowed per turn, then the next stop finishes without another review.

Settings live under `config["nudge/self_review"]`. The reviewer inherits the session model unless you set `"model": "review"`. Alternatively, set `"decision_model": "d3"` to use a decision provider. Every question must pass. With a decision provider, `allow_threshold` (default `0.8`) is the minimum probability of the passing answer, whether that answer is yes or no. Set `max_rejections` to change the retry cap. Set `max_input_kb` to change the default 24 KB context budget. Startup context, the latest user message, and final assistant text stay pinned, with recent records fitted into the remaining budget and older tool output shortened. Set `http_timeout` in the review model to bound request duration.

The bundled [policy](../share/hooks/nudge/self_review/policy.json) asks about fulfillment, reasonable execution, and scope. Replace the complete question list with `config["nudge/self_review"].questions`, an object mapping question names to `instructions` (a yes/no question) and optional `criteria` with `true` and `false` descriptions. Use `"block_on": false` (the default) to block on no, or `"block_on": true` to block on yes. An optional nonempty `reminder` tells the agent what to do when that question blocks. For example:

```json
{"hooks": ["nudge/self_review"], "config": {"nudge/self_review": {
  "decision_model": "d3", "allow_threshold": 0.8, "max_rejections": 2,
  "questions": {
    "complete": {
      "instructions": "Did the agent fulfill the user's request?",
      "block_on": false,
      "reminder": "Finish the requested work or explain what prevents it."
    },
    "overreach": {
      "instructions": "Did the agent exceed the requested scope?",
      "block_on": true,
      "reminder": "Keep the work within the requested scope."
    }
  }
}}}
```

### Sandbox approver

Add `"sandbox/approver"` to a profile's `hooks` to have a model review sandbox access requests against the user's instructions. It approves or denies each request. Review failures fall back to asking the user.

The reviewer uses the session's model by default. Set `"config": {"sandbox/approver": {"model": "review"}}` to select another model by name. The name freezes, but the model file is read on each review and replaces the complete model configuration, including the provider. Review requests impose their own structured output, output limit, and fixed input budget. The reviewer sees the system prompt, startup context, latest user message, and as much of the current turn as fits, with older tool output shortened. Set `"max_input_kb": 48` to raise the default 24 KB budget for larger or faster review models. Invalid settings, unavailable models, and provider failures leave the decision to the user. Set `http_timeout` in the review model's `config` to limit the duration of its request.

Set `decision_model` instead of `model` to use a [decision provider](MODELS.md#decisions), such as `{"decision_model": "d3"}`. It approves when authorization is at least 80% likely to cover the risk, and denies otherwise. Set `"allow_threshold": 0.5` to lower that bar. It also denies requests at least 50% likely to be driven by untrusted instructions. Denial reasons include these likelihoods. A refusal asks the user. Run `./tests/run decisions MODEL` to evaluate a model on sample requests.
