#!/usr/bin/env zsh

source "${0:A:h:h:h}/_helpers.zsh"
sf_test_tmp compact
sf_test_frozen_profile

typeset entry="$ROOT/bin/shellfish" session="$tmp/source.jsonl" provider="$tmp/provider"
typeset stream="$tmp/stream" repo="$tmp/repo" child
sf_test_hook "$provider" <<'ZSH'
#!/usr/bin/env zsh
cat >"${0:h}/request"
print -r -- '{"type":"assistant","stop":"end","content":[{"type":"text","text":"Preserve E42."}]}'
ZSH
SF_TEST_MODEL=$(jq -c --arg provider "$provider" '.provider=$provider | .context_window=100' <<<"$SF_TEST_MODEL")
SF_TEST_PROFILE=$(jq -c '.commands=["@commands/compact","@commands/compact_tools","@commands/fork","@commands/rewind"] |
  .hooks=["@hooks/autocompact","@hooks/git/identity"]' <<<"$SF_TEST_PROFILE")
git init -q -b main "$repo"
(cd "$repo" && sf_test_session "$session")
jq -cn '
  {type:"state_update",name:"git/identity",value:"branch:main"},
  {type:"user",content:[{type:"text",text:"Original task."}]},
  {type:"assistant",stop:"end",content:[]},
  {type:"user",content:[{type:"text",text:"Investigate."}]},
  {type:"state_update",name:"sandbox/shell",value:{read:["/old"],write:[],domains:[]}},
  {type:"state_update",name:"sandbox/shell",value:{read:["/kept"],write:[],domains:[]}},
  {type:"assistant",stop:"tool_calls",content:[{type:"tool_call",id:"old",name:"shell",input:{}}]},
  {type:"tool_result",id:"old",exit_code:1,model_content:[{type:"text",text:("E42" + ("x" * 90000))}]},
  {type:"assistant",stop:"end",content:[]},
  {type:"user",content:[{type:"text",text:"Recent task."}]},
  {type:"assistant",stop:"end",content:[{type:"text",text:"Recent reply."}],
   usage:{input_tokens:80,output_tokens:2}}
' >>"$session"
cp "$session" "$tmp/before"

"$entry" command "$session" fork >"$stream"
child=$(jq -er 'select(.type == "_session_switch") | .path' "$stream")
jq -es '([.[] | select(.type == "state_update" and .name == "sandbox/shell")] | last.value.read) == ["/kept"]' \
  "$child" >/dev/null || fail 'fork lost the latest sandbox grant'

"$entry" command "$session" compact 'Keep exact errors.' >"$stream"
child=$(jq -er 'select(.type == "_session_switch") | .path' "$stream")
assert_mode 600 "$child"
assert_canonical_session "$child"
jq -es --arg parent "$session" '
  .[0].parent == {path:$parent,line:12} and
  (first(.[] | select(.type == "user")).content[0].text | contains("Original task.") and contains("Preserve E42.")) and
  .[-2].content[0].text == "Recent task." and .[-1].content[0].text == "Recent reply." and
  ([.[] | select(.type == "state_update" and .name == "sandbox/shell")] | last.value.read) == ["/kept"] and
  all(.[]; (has("usage") | not))
' "$child" >/dev/null || fail 'summary lost retained history or recorded incorrect lineage'
jq -e '.messages[-1].content[0].text | contains("Keep exact errors.")' "$provider/request" >/dev/null

"$entry" command "$session" compact_tools >"$stream"
child=$(jq -er 'select(.type == "_session_switch") | .path' "$stream")
assert_canonical_session "$child"
jq -es --slurpfile original "$session" '
  .[1:] | map(if .type == "tool_result" then
    select(.user_text == "[Result cleared]" and .exit_code == 1) |
    del(.user_text) | .model_content = ($original[] | select(.id == "old") | .model_content)
    else . end) == ($original[1:] | map(del(.usage)))
' "$child" >/dev/null || fail 'tool compaction changed more than old output and usage'

# Automatic compaction switches before Git context and the prompt are written.
git -C "$repo" symbolic-ref HEAD refs/heads/feature
sf_test_run 'Submit after compaction.' "$session" >"$stream"
child=$(jq -er 'select(.type == "_session_switch" and (has("draft") | not)) | .path' "$stream")
jq -es 'map(.type | select(. == "_session_switch" or (startswith("_") | not))) ==
  ["_session_switch","state_update","hook_result","user","assistant"]' \
  "$stream" >/dev/null || fail "unexpected events after compaction: $(<"$stream")"
assert_canonical_session "$child"
jq -es '
  .[-4] == {type:"state_update",name:"git/identity",value:"branch:feature"} and
  .[-2].content[0].text == "Submit after compaction." and .[-1].stop == "end"
' "$child" >/dev/null || fail 'compacted session did not record the checkout and prompt'
jq -e 'last(.messages[] | select(.type == "user")).content |
  any(.[]; .text | contains("Git branch changed from main to feature."))
' "$provider/request" >/dev/null || fail 'first request after compaction missed the Git checkout change'
cmp -s "$session" "$tmp/before" || fail 'compaction changed its source'

"$entry" command "$child" rewind >"$stream"
typeset rewound
rewound=$(jq -er 'select(.type == "_session_switch" and .draft == "Submit after compaction.") | .path' "$stream")
jq -es --arg parent "$child" --slurpfile compacted "$child" '
  .[0].parent == {path:$parent,line:($compacted | length - 4)} and
  .[1:] == $compacted[1:-4] and
  last(.[] | select(.type == "state_update" and .name == "git/identity")).value == "branch:main"
' "$rewound" >/dev/null || fail 'rewind did not drop the checkout update and keep the compacted prefix'

# Insufficient history produces a notice, not a child.
sf_test_session "$tmp/empty.jsonl"
"$entry" command "$tmp/empty.jsonl" compact | jq -e '.type == "_notice"' >/dev/null
print -r -- ok
