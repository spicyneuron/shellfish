<compaction_request>
Write a continuation summary for the agent taking over this conversation. It will see the original user request, this summary, and the retained recent turns identified below, but nothing else said before those turns. Those turns stay verbatim. Use them to judge what still matters, but do not recap them. Summarize only. Do not continue the task, answer its questions, or call tools.

The data below gives the retained prompt count and an excerpt of the first one. Count only user-authored prompts, not hook-only or image-only messages or this request. If the excerpt repeats, use the occurrence that starts the retained turns.

Audit every user request and assistant commitment, including earlier summaries. Keep older open work until it is done, cancelled, or superseded. Distinguish approved decisions from proposals, attempts from results, and verified facts from assumptions. Never invent facts.

Use these sections, with terse bullets:

## Goal and constraints
Intent, acceptance criteria, scope, permissions, and corrections. Quote the user where exact wording matters.

## Current state
Done, in-progress, and blocked work that still matters, including what tests cover. Working directory, branch, artifacts, and uncommitted changes when known.

## Decisions and open questions
Key choices and why, rejected approaches not to retry, unanswered questions, and pending approvals.

## Relevant files and references
Exact paths, why to reread each, and whether each was modified, only read, or is a planned edit. Keep critical symbols, values, commands, exact errors, and external references. For recoverable content, give the narrowest way to find it again, like a line range or search term, rather than copying it.

## Remaining work
Work the retained turns have not resolved, in order, with blockers and ownership when known. Do not add scope or assume permission.

Be concise, but keep continuation-critical facts. Merge older summaries rather than nesting them. Skip the system prompt, session_start context, and this request. Return only the summary.
</compaction_request>
