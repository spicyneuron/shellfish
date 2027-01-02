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
  {type:"hook_result",id:"1",lifecycle:"user_prompt_submit",submission:true,user_text:"Recent context."},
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
  .[0].parent == {path:$parent,line:13} and
  (first(.[] | select(.type == "user")).content[0].text | contains("Original task.") and contains("Preserve E42.")) and
  (.[-3] | .user_text == "Recent context." and .submission == true) and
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

# The same checkout should rewind whether Git identity runs before or after the switch.
typeset order rewound
for order in after before; do
  session="$tmp/$order.jsonl"
  (cd "$repo" && sf_test_session "$session")
  tail -n +2 "$tmp/before" >>"$session"
  cp "$session" "$tmp/pre-submit"
  git -C "$repo" symbolic-ref HEAD refs/heads/feature
  sf_test_run 'Trigger compaction.' "$session" >"$stream"
  child=$(jq -er 'select(.type == "_session_switch" and (has("draft") | not)) | .path' "$stream")
  jq -es --arg order "$order" '
    map(.type | select(. == "_session_switch" or (startswith("_") | not))) ==
    (if $order == "before" then ["state_update","hook_result","_session_switch","user","assistant"]
     else ["_session_switch","state_update","hook_result","user","assistant"] end)
  ' "$stream" >/dev/null || fail "unexpected events with Git identity $order compaction: $(<"$stream")"
  assert_canonical_session "$child"
  jq -es '
    .[-4] == {type:"state_update",name:"git/identity",value:"branch:feature",submission:true} and
    (.[-3] | .type == "hook_result" and .submission == true) and
    (.[-2] | .content[0].text == "Trigger compaction." and (has("submission") | not)) and
    (.[-1] | .stop == "end" and (has("submission") | not))
  ' "$child" >/dev/null || fail 'compacted session lost the checkout or its submission markers'
  jq -e 'last(.messages[] | select(.type == "user")).content |
    any(.[]; .text | contains("Git branch changed from main to feature."))
  ' "$provider/request" >/dev/null || fail 'first request after compaction missed the Git checkout change'
  if [[ $order == after ]]; then
    cmp -s "$session" "$tmp/pre-submit" || fail 'compaction changed its source'
  else
    jq -es --slurpfile before "$tmp/pre-submit" '.[0:-2] == $before' "$session" >/dev/null ||
      fail 'compaction rewrote its source'
  fi

  "$entry" command "$child" rewind >"$stream"
  rewound=$(jq -er 'select(.type == "_session_switch" and .draft == "Trigger compaction.") | .path' "$stream")
  jq -es --arg parent "$child" --slurpfile compacted "$child" '
    .[0].parent == {path:$parent,line:($compacted | length - 4)} and
    .[1:] == $compacted[1:-4] and
    last(.[] | select(.type == "state_update" and .name == "git/identity")).value == "branch:main"
  ' "$rewound" >/dev/null || fail "rewind kept checkout records with Git identity $order compaction"
  git -C "$repo" symbolic-ref HEAD refs/heads/main
  sf_test_run 'Trigger compaction.' "$rewound" >/dev/null
  jq -e 'all(.messages[].content[]?; (.text // "" | contains("Git branch changed") | not))' \
    "$provider/request" >/dev/null || fail 'resubmission carried stale checkout context'
  [[ $order == before ]] || SF_TEST_PROFILE=$(jq -c '.hooks |= reverse' <<<"$SF_TEST_PROFILE")
done

# Context is the last reported usage, here 60 of 100, plus an estimate of text since.
SF_TEST_PROFILE=$(jq -c '.hooks=["@hooks/autocompact"]' <<<"$SF_TEST_PROFILE")
compacts() {
  sf_test_session "$tmp/$1.jsonl"
  tail -n +2 "$tmp/before" | jq -c "$2" >>"$tmp/$1.jsonl"
  sf_test_run "$3" "$tmp/$1.jsonl" >"$stream" || fail "$1 turn failed"
  jq -es 'any(.[]; .type == "_session_switch")' "$stream" >/dev/null
}
typeset reported='if has("usage") then .usage.input_tokens = 58 else . end'
typeset staged="$reported"', (if has("usage") then {type:"command_context",user_text:"",
  model_content:[{type:"text",text:("x" * 80)}]} else empty end)'
! compacts short "$reported" 'Hi.' || fail 'compacted below the threshold'
compacts prompt "$reported" "${(l:80::x:)}" || fail 'the submitted prompt was not counted'
compacts staged "$staged" 'Hi.' || fail 'text since the last response was not counted'
compacts unreported 'del(.usage)' 'Hi.' || fail 'unreported usage was not estimated'
# History alone is about 22.5k of 30k tokens. The system prompt adds 2k.
SF_TEST_MODEL=$(jq -c '.context_window=30000' <<<"$SF_TEST_MODEL")
! compacts history 'del(.usage)' 'Hi.' || fail 'estimated history exceeded the threshold'
SF_TEST_PROFILE=$(jq -c '.system=[{text:("x" * 8000)}]' <<<"$SF_TEST_PROFILE")
compacts system 'del(.usage)' 'Hi.' || fail 'the system prompt was not estimated'

# Insufficient history produces a notice, not a child.
sf_test_session "$tmp/empty.jsonl"
"$entry" command "$tmp/empty.jsonl" compact | jq -e '.type == "_notice"' >/dev/null
print -r -- ok
