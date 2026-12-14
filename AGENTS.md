# Shellfish

A tiny, auditable coding agent built from shell processes, text protocols, and an append-only log. Strive for minimalism: fewer concepts, direct control flow, and behavior that can be understood in one sitting.

This project is pre-release. Remove obsolete behavior rather than adding deprecation notices, compatibility paths, or tests for removed functionality.

## Design boundaries

- A session JSONL file is the authoritative state. Files are append-only for their whole life. A child has a parent link only when it continues the same conversation. Provider deltas, hook display, permissions, and presentation state are transient.
- One `shellfish run` process owns a complete turn, including hooks, provider requests, tools, persistence, recovery, and cleanup. A per-session lock prevents overlapping turns. Clients invoke that boundary and replay the transcript. They do not embed the turn loop or maintain another copy of session state.
- The session header freezes the resolved profile and model. Session sandbox grants are appended as state, never written into the header. Credentials and current presentation settings remain external. Do not add lifecycle or presentation records to the transcript.
- The core owns event ordering, canonical validation, persistence, recovery, and cleanup. Harnesses supply tools and workflow policy through configuration and lifecycle scripts. Keep bundled coding behavior out of the generic turn machinery.
- Providers translate API protocols into the normalized response stream. Keep API-specific parsing, correlation, and protocol validation in the provider. Tool calls remain inert until the core has validated and persisted the complete assistant response.

## Code boundaries

- `bin/shellfish` dispatches public commands. Each top-level directory under `libexec/` is an independent program with private implementation. Reusable cross-component code belongs in `lib/`. Components compose through durable sessions and public `shellfish` commands, not another component's private files or symbols.
- `tests/unit/boundary.zsh` enforces component dependencies. Update the boundary deliberately when ownership changes. Do not bypass it with alternate path or symbol access.
- `share/` contains bundled harness resources, and `share/template/` is the starter configuration `shellfish init` copies. These are product behavior, not fixtures. Bundled tools, hooks, and commands reach `share/lib/` and sibling components through `$SHELLFISH_SHARE_DIR`, not their own path, so a copied component keeps working.
- jq module paths are repository-rooted. Load them with `sf_jq` from `lib/jq.zsh`, which runs jq from the installation root. jq resolves a module name against the working directory before any `-L` path, so it would otherwise load the caller's copy. Nothing outside `sf_jq` resolves jq modules, and only programs that include a module use it. Bundled scripts share jq definitions as program text, as sandbox review includes `share/lib/review-context.jq`, and validate their own input with plain jq.
- Pass jq only settings and identifiers as arguments, such as ids, names, paths, numbers, flags, and configuration. Linux caps each argument at 128 KB, so send content on stdin. Content includes model text, tool input and output, file bodies, transcripts, and the session headers and resolved profiles that hold the system prompt. When a call already reads stdin, pass further content as a file with `--rawfile` or `--slurpfile`, and write a shell value to one with `=(print -rn -- "$value")`.
- Keep jq modules flat and have each program include every module it uses. A definition reached through an intermediate module compiles only when it is a leaf; otherwise jq can abort with `Assertion failed: (0 && "Unknown function type")` rather than report a diagnostic.
- When shared definitions must call other modules' non-leaf definitions, keep them in a program prelude instead of a module, as `libexec/run/turn.jq` does. Callers append a short body to its text, so the definitions compile at program level, and jq compiles only what that body reaches.
- Tools may be sandboxed. Hook scripts and providers are trusted programs running with user permissions. Providers and hooks receive every `.env` value; tools receive only the names they declare.

## Working here

- When in doubt, choose the simplest possible implementation. We support the happy path and common cases. We do not need to defend against every theoretical edge case.
- Consult the relevant docs when changing a subsystem: `docs/ARCHITECTURE.md`, `docs/CONFIG.md`, `docs/PROFILE.md`, `docs/MODELS.md`, `docs/COMPONENTS.md`, or `docs/CURSED.md`.
- Docs are exclusively for high-level, user-facing concepts. They should not go into implementation details or restate the code as prose.
- For code changes, run the nearest focused test first, then bare `./tests/run`. Use `./tests/run pty` only for behavior requiring a terminal; its scrollback test skips without `pyte`, so prefer `uv run --with pyte ./tests/run pty`. Do not run tests for documentation- or comment-only changes.
- The TUI and its PTY tests are intricate and brittle. When a PTY test flakes, find and explain the cause before fixing it, and prefer simplifying the code over adding delays, retries, or special cases.
- Run `./tests/run` outside your sandbox. Fence can't nest inside another sandbox, so some tests fail there.
- In zsh, avoid names that collide with special parameters such as `status` and `commands`. When a command substitution's exit status matters, declare the variable first and assign it separately.
- Size limits are in bytes. Measure where the data already is: `wc -c` for files, `utf8bytelength` in jq, and `sf_process_bytes` for shell values in the core, or `wc -c` on the printed value in bundled scripts. Plain `${#value}` counts characters, so never use it for a size.
- Treat the worktree as shared. Only `git checkout`, `restore`, `reset`, or `stash` with user permission. Never discard or hide another agent's changes.
- Never include gitignored files in audits or code reviews.
