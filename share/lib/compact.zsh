# Shared boundaries for bundled compaction commands.

sf_compact_fail() {
  print -ru2 -- "$1"
  exit 0
}

# {start, cut}: the first user message and the first recent turn.
sf_compact_split() {
  jq -ces "$(<"$SHELLFISH_SHARE_DIR/lib/submission.jq")"'
    . as $records |
    def text_bytes:
      (if .type == "user" or .type == "assistant" then
         [.content[] | if .type == "tool_call" then (.input | tojson)
           else .text // empty end]
       elif .type | IN("tool_result", "hook_result", "command_context") then
         [.model_content[]? | .text // empty]
       else [] end) | map(utf8bytelength) | add // 0;
    [to_entries[] | select(.value.type == "user") | .key] as $users |
    ($users | map(. as $index | $records | prompt_start($index;
      .type == "state_update" or .type == "command_context" or .type == "error" or
      (.type == "hook_result" and .lifecycle == "stop")))) as $turns |
    select(($turns | length) > 0 and any(.[]; .type == "assistant")) |
    [range($turns | length) as $index |
      # Startup context and the first user message are outside the tail budget.
      $records[([$turns[$index], $users[0] + 1] | max):$turns[$index + 1]] |
      map(text_bytes) | add // 0] as $sizes |
    # Keep the newest turns that fit the budget, and always the latest turn.
    (first(range(($sizes | length) - 1; 0; -1) as $index |
      select(($sizes[$index - 1:] | add) > 81920) | $index) // 0) as $keep |
    {start:$users[0],cut:$turns[$keep]}
  ' "$SHELLFISH_COMMAND_STATE/source"
}
