#!/usr/bin/env zsh

source "${0:A:h:h:h}/_helpers.zsh"

sf_test_tmp providers-anthropic
typeset run="$ROOT/share/providers/anthropic/run"
typeset context_window="$ROOT/share/providers/anthropic/context_window"
typeset req="$tmp/request.json"
typeset res="$tmp/output.jsonl"

cp "$ROOT/tests/fixtures/curl" "$tmp/curl"
chmod +x "$tmp/curl"
export PATH="$tmp:$PATH"
export PROVIDER_TEST_RESPONSE="$tmp/response"
export PROVIDER_TEST_ARGS="$tmp/curl-args"
export PROVIDER_TEST_BODY="$tmp/body"

cat >"$req" <<'EOF'
{
  "format_version": 1,
  "system": "test",
  "messages": [{"type":"user","content":[{"type":"text","text":"hello"}]}],
  "tools": [],
  "request":{"model":"claude-test","max_tokens":10,
    "max_completion_tokens":88,"max_output_tokens":99,
    "reasoning":{"effort":"high"},"reasoning_effort":"medium",
    "thinking":{"type":"disabled"},
    "output_config":{"foo":"keep","effort":"low","format":{"type":"text"}},
    "response_schema":{"type":"object","required":["answer"],"properties":{"answer":{"type":"string"}}}},
  "endpoint":"https://api.anthropic.com/v1/messages"
}
EOF

assert_usage() {
  sf_test_provider_response "$res" || fail 'anthropic emitted an invalid stream'
  jq -e '
    .usage == {input_tokens:100, output_tokens:7, cached_tokens:85, reasoning_tokens:3} and
    .content == [{type:"text",text:"ok"}]
  ' <<<"$REPLY" >/dev/null || fail 'anthropic lost text or usage'
}

# Translate common options and combine streamed usage events.
cat >"$PROVIDER_TEST_RESPONSE" <<'EOF'
data: {"type":"message_start","message":{"usage":{"input_tokens":10,"cache_creation_input_tokens":5,"cache_read_input_tokens":85,"output_tokens":0}}}
data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}
data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"ok"}}
data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":7,"output_tokens_details":{"thinking_tokens":3}}}
data: {"type":"message_stop"}
EOF
(builtin cd -- "$tmp" && ANTHROPIC_API_KEY=test zsh -f "$run" <"$req" >"$res")
assert_usage
jq -e '
  (.response_schema | not) and .max_tokens == 99 and
  .thinking == {type:"adaptive"} and
  .output_config == {foo:"keep",effort:"medium",format:{type:"json_schema",
    schema:{type:"object",required:["answer"],properties:{answer:{type:"string"}}}}}
' "$PROVIDER_TEST_BODY" >/dev/null || fail 'anthropic did not normalize common request parameters'

# Preserve streamed reasoning and calls.
cat >"$PROVIDER_TEST_RESPONSE" <<'EOF'
data: {"type":"message_start","message":{"usage":{"input_tokens":10,"output_tokens":0}}}
data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}
data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"why"}}
data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"signed"}}
data: {"type":"content_block_stop","index":0}
data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"call_1","name":"shell","input":{}}}
data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"command\":\"pwd\"}"}}
data: {"type":"content_block_stop","index":1}
data: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":5}}
data: {"type":"message_stop"}

EOF
ANTHROPIC_API_KEY=test zsh -f "$run" <"$req" >"$res"
sf_test_provider_response "$res" || fail 'anthropic emitted an invalid call stream'
jq -e '
  .stop == "tool_calls" and
  .content == [
    {type:"reasoning",text:"why",opaque:{type:"thinking",thinking:"why",signature:"signed"}},
    {type:"tool_call",id:"call_1",name:"shell",input:{command:"pwd"}}]
' <<<"$REPLY" >/dev/null || fail 'anthropic lost streamed reasoning or calls'
jq -e -s 'map(select(.type == "_assistant_reasoning_delta") | .text) == ["why"]' \
  "$res" >/dev/null || fail 'anthropic did not preview its reasoning'

# A token limit drops unfinished calls, but an ordinary tool stop still rejects them.
for reason in max_tokens model_context_window_exceeded tool_use; do
  cat >"$PROVIDER_TEST_RESPONSE" <<EOF
data: {"type":"message_start","message":{"usage":{"input_tokens":100}}}
data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":"partial reply"}}
data: {"type":"content_block_stop","index":0}
data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"call_1","name":"shell","input":{}}}
data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{"}}
data: {"type":"content_block_stop","index":1}
data: {"type":"message_delta","delta":{"stop_reason":"$reason"},"usage":{"output_tokens":48}}
data: {"type":"message_stop"}
EOF
  if [[ $reason == tool_use ]]; then
    if ANTHROPIC_API_KEY=test zsh -f "$run" <"$req" >"$res" 2>"$tmp/error"; then
      fail 'anthropic accepted unfinished arguments on a tool stop'
    fi
  else
    ANTHROPIC_API_KEY=test zsh -f "$run" <"$req" >"$res" ||
      fail "anthropic rejected $reason with an unfinished call"
    sf_test_provider_response "$res" || fail "anthropic emitted an invalid $reason stream"
    jq -e '.stop == "length" and .content == [{type:"text",text:"partial reply"}] and
      .usage == {input_tokens:100,output_tokens:48}' <<<"$REPLY" >/dev/null ||
      fail "anthropic lost the partial reply or usage on $reason"
  fi
done

# A refusal reports the explanation and leaves only the text already streamed.
cat >"$PROVIDER_TEST_RESPONSE" <<'EOF'
data: {"type":"message_start","message":{"usage":{"input_tokens":10}}}
data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}
data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"partial reply"}}
data: {"type":"content_block_stop","index":0}
data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"call_1","name":"shell","input":{}}}
data: {"type":"content_block_stop","index":1}
data: {"type":"message_delta","delta":{"stop_reason":"refusal","stop_details":{"type":"refusal","explanation":"This request was declined.\nPlease ask another question."}},"usage":{"output_tokens":5}}
data: {"type":"message_stop"}
EOF
if ANTHROPIC_API_KEY=test zsh -f "$run" <"$req" >"$res" 2>"$tmp/error"; then
  fail 'anthropic accepted a refused reply'
fi
assert_equal 'anthropic: The provider refused the reply: This request was declined. Please ask another question.' "$(<"$tmp/error")"
jq -es '. == [{type:"_assistant_message_delta",text:"partial reply"}]' \
  "$res" >/dev/null || fail 'anthropic lost partial text or completed a refused reply'

cat >"$PROVIDER_TEST_RESPONSE" <<'EOF'
data: {"type":"message_start","message":{"usage":{"input_tokens":10}}}
data: {"type":"message_delta","delta":{"stop_reason":"refusal"},"usage":{"output_tokens":1}}
data: {"type":"message_stop"}
EOF
if ANTHROPIC_API_KEY=test zsh -f "$run" <"$req" >"$res" 2>"$tmp/error"; then
  fail 'anthropic accepted a refused reply without an explanation'
fi
assert_equal 'anthropic: The provider refused the reply.' "$(<"$tmp/error")"
[[ ! -s $res ]] || fail 'anthropic emitted assistant events for an empty refusal'

# Read Anthropic model limits.
cat >"$PROVIDER_TEST_RESPONSE" <<'EOF'
{"data":[{"id":"other","max_input_tokens":1000},{"id":"claude-test","max_input_tokens":200000,"max_tokens":64000}]}
EOF
(builtin cd -- "$tmp" && ANTHROPIC_API_KEY=test zsh -f "$context_window" <"$req" >"$res")
jq -e '. == {context_window:200000}' "$res" >/dev/null
grep -qx 'https://api.anthropic.com/v1/models?limit=1000' "$PROVIDER_TEST_ARGS"

cat >"$PROVIDER_TEST_RESPONSE" <<'EOF'
{"data":[]}
EOF
if ANTHROPIC_API_KEY=test zsh -f "$context_window" <"$req" >"$res"; then
  fail 'unknown model context was reported as available'
fi

# Regroup flat call batches.
typeset batch_request="$tmp/batch-request.json"
cat >"$batch_request" <<'JSON'
{
  "format_version": 1,
  "system": "test",
  "messages": [
    {"type":"user","content":[{"type":"text","text":"run both"}]},
    {"type":"assistant","stop":"tool_calls","content":[{"type":"text","text":"working"}]},
    {"type":"tool_call","id":"call_1","name":"shell","input":{"command":"pwd"}},
    {"type":"tool_result","call_id":"call_1","name":"shell","content":[{"type":"text","text":"/tmp"}],"exit_code":0},
    {"type":"tool_call","id":"call_2","name":"shell","input":{"command":"ls"}},
    {"type":"tool_result","call_id":"call_2","name":"shell","content":[{"type":"text","text":"bad"}],"exit_code":1}
  ],
  "tools": [],
  "request":{"model":"claude-test"},
  "endpoint":"https://api.anthropic.com/v1/messages"
}
JSON
cat >"$PROVIDER_TEST_RESPONSE" <<'EOF'
data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":"ok"}}
data: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}
data: {"type":"message_stop"}
EOF
ANTHROPIC_API_KEY=test zsh -f "$run" <"$batch_request" >"$res"
jq -e '
  (.messages | map(.role)) == ["user","assistant","user"] and
  .messages[1].content == [
    {type:"text",text:"working"},
    {type:"tool_use",id:"call_1",name:"shell",input:{command:"pwd"}},
    {type:"tool_use",id:"call_2",name:"shell",input:{command:"ls"}}
  ] and
  (.messages[2].content | map(.tool_use_id)) == ["call_1","call_2"] and
  (.messages[2].content | map(.is_error)) == [false,true]
' "$PROVIDER_TEST_BODY" >/dev/null || fail 'anthropic did not regroup a call batch'

jq -c '.messages += [{type:"user",content:[{type:"text",text:"Change course"}]}]' \
  "$batch_request" >"$tmp/steer.json"
ANTHROPIC_API_KEY=test zsh -f "$run" <"$tmp/steer.json" >"$res"
jq -e '
  (.messages | map(.role)) == ["user","assistant","user"] and
  (.messages[2].content | map(.type)) == ["tool_result","tool_result","text"] and
  .messages[2].content[-1].text == "Change course"
' "$PROVIDER_TEST_BODY" >/dev/null || fail 'steering did not follow the Anthropic tool results'

# Prompt and tool result images.
jq -c '.messages[0].content += [{type:"image",url:"data:image/png;base64,iVBORw0KGgo="}] |
  .messages[3].content = [{type:"text",text:"shot"},
  {type:"image",url:"data:image/png;base64,iVBORw0KGgo="}] |
  .messages[5].content = [{type:"image",url:"data:image/png;base64,iVBORw0KGgo="}]' \
  "$batch_request" >"$tmp/images.json"
ANTHROPIC_API_KEY=test zsh -f "$run" <"$tmp/images.json" >"$res"
jq -e '
  .messages[0].content == [{type:"text",text:"run both"},
    {type:"image",source:{type:"base64",media_type:"image/png",data:"iVBORw0KGgo="}}] and
  (.messages[2].content | map(.content)) == [
    [{type:"text",text:"shot"},
     {type:"image",source:{type:"base64",media_type:"image/png",data:"iVBORw0KGgo="}}],
    [{type:"image",source:{type:"base64",media_type:"image/png",data:"iVBORw0KGgo="}}]]
' "$PROVIDER_TEST_BODY" >/dev/null || fail 'anthropic did not send prompt or tool result images'

# Every part of an image-bearing prompt keeps its order.
jq -c '.messages[0].content = [{type:"text",text:"context"},
  {type:"image",url:"data:image/png;base64,iVBORw0KGgo="},{type:"text",text:"question"}]' \
  "$req" >"$tmp/parts.json"
ANTHROPIC_API_KEY=test zsh -f "$run" <"$tmp/parts.json" >"$res"
jq -e '.messages[0].content == [{type:"text",text:"context"},
    {type:"image",source:{type:"base64",media_type:"image/png",data:"iVBORw0KGgo="}},
    {type:"text",text:"question"}]
' "$PROVIDER_TEST_BODY" >/dev/null || fail 'anthropic dropped or reordered prompt parts'

# The provider always streams, so a stream option is refused.
jq -c '.request.stream = false' "$req" >"$tmp/no-stream.json"
if ANTHROPIC_API_KEY=test zsh -f "$run" <"$tmp/no-stream.json" >"$res" 2>"$tmp/error"; then
  fail 'anthropic accepted a stream option'
fi
grep -Fq -- 'invalid request' "$tmp/error" || fail 'anthropic did not explain the refused stream option'
