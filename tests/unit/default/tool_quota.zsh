#!/usr/bin/env zsh

source "${0:A:h:h:h}/_helpers.zsh"
sf_test_tmp tool-quota
sf_test_frozen_profile

typeset session="$tmp/quota.jsonl" request="$tmp/request.json"
typeset hook="$ROOT/share/hooks/nudge/tool_quota/run"
typeset profile=$(jq -c '.hooks=["nudge/tool_quota"]' <<<"$SF_TEST_PROFILE")

SF_TEST_PROVIDER_TOOL_CALL=1 SF_TEST_PROVIDER_TOOL_COUNT=11 SF_TEST_PROVIDER_REQUEST="$request" \
  "$ROOT/bin/shellfish" run --jsonl --session-out "$session" -p "$profile" -m "$SF_TEST_MODEL" \
  <<<'{"type":"user","content":[{"type":"text","text":"Check the tool quota"}]}' \
  >/dev/null || fail 'tool quota turn failed'
assert_canonical_session "$session" end
jq -es '
  [.[] | select(.type == "tool_result")] as $results |
  ($results | length) == 11 and all($results[]; .exit_code == 0) and
  [.[] | select(.type == "tool_result" or .type == "hook_result") | .type] ==
    ([range(10) | "tool_result"] + ["hook_result", "tool_result", "hook_result"]) and
  all(.[] | select(.type == "hook_result");
    .lifecycle == "post_tool_use" and (has("user_text") | not))
' "$session" >/dev/null || fail 'expected model-only reminders at and beyond the tenth result'
jq -e '
  [.messages[] | select(.type == "tool_result" and
    any(.content[]; .type == "text" and (.text | contains("brief progress update")))) | .call_id]
    == ["call_10", "call_11"]
' "$request" >/dev/null || fail 'the model did not receive both reminders'

typeset transcript="$tmp/history.jsonl"
sf_test_session "$transcript"
jq -cn '
  def call($id; $name; $exit):
    {id:$id,name:$name,input:{}} as $tool |
    {type:"assistant",stop:"tool_calls",content:[
      {type:"reasoning",text:"private"}, {type:"text",text:""},
      ($tool + {type:"tool_call"})]},
    ($tool + {type:"tool_result",exit_code:$exit,
      model_content:[{type:"text",text:"tool output"}]});
  {type:"user",content:[{type:"text",text:"task"}]},
  call("first"; "read_file"; 0),
  call("second"; "shell"; 1)
' >>"$transcript"

run_hook() {
  SHELLFISH_SESSION="$transcript" SHELLFISH_CONFIG='{"nudge":{"tool_quota":{"max_calls":2}}}' \
    "$hook" shell "$1" </dev/null
}
[[ $(run_hook second) == *'brief progress update'* ]] ||
  fail 'the configured quota did not count both tools across reasoning-only responses'

cat >>"$transcript" <<'JSONL'
{"type":"assistant","stop":"tool_calls","content":[{"type":"text","text":"Here is my progress."},{"type":"tool_call","id":"third","name":"shell","input":{}}]}
{"type":"tool_result","id":"third","name":"shell","input":{},"exit_code":0}
JSONL
assert_canonical_session "$transcript"
assert_equal '' "$(run_hook third)"
