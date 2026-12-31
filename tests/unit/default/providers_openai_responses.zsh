#!/usr/bin/env zsh

source "${0:A:h:h:h}/_helpers.zsh"

sf_test_tmp providers-openai-responses
typeset run="$ROOT/share/providers/openai_responses/run"
typeset codex_run="$ROOT/share/providers/codex/run"
typeset codex_context_window="$ROOT/share/providers/codex/context_window"
typeset req="$tmp/request.json"
typeset res="$tmp/output.jsonl"

cp "$ROOT/tests/fixtures/curl" "$tmp/curl"
chmod +x "$tmp/curl"
export PATH="$tmp:$PATH"
export PROVIDER_TEST_RESPONSE="$tmp/response"
export PROVIDER_TEST_BODY="$tmp/body"

cat >"$req" <<'EOF'
{
  "format_version": 1,
  "system": "test",
  "messages": [{"type":"user","content":[{"type":"text","text":"hello"}]}],
  "tools": [],
  "request":{"model":"gpt-test","max_tokens":10,"max_output_tokens":99,
    "max_completion_tokens":88,"reasoning":{"effort":"medium"},"reasoning_effort":"low",
    "text":{"verbosity":"low","format":{"type":"text"}},
    "response_schema":{"type":"object","required":["answer"],"properties":{"answer":{"type":"string"}}}},
  "endpoint":"https://api.openai.test"
}
EOF

assert_usage() {
  sf_test_provider_response "$res" || fail 'responses emitted an invalid stream'
  jq -e '
    .usage == {input_tokens:100, output_tokens:7, cached_tokens:85, reasoning_tokens:3} and
    .content == [{type:"text",text:"ok"}]
  ' <<<"$REPLY" >/dev/null || fail 'responses lost text or usage'
}

# Translate common options and normalize streamed usage.
cat >"$PROVIDER_TEST_RESPONSE" <<'EOF'
data: {"type":"response.output_text.delta","delta":"ok"}
data: {"type":"response.completed","response":{"status":"completed","output":[],"usage":{"input_tokens":100,"input_tokens_details":{"cached_tokens":85},"output_tokens":7,"output_tokens_details":{"reasoning_tokens":3}}}}
EOF
(builtin cd -- "$tmp" && OPENAI_API_KEY=test zsh -f "$run" <"$req" >"$res")
assert_usage
jq -e '
  (.response_schema | not) and .max_output_tokens == 99 and
  .reasoning.effort == "low" and .text.verbosity == "low" and
  .text.format == {type:"json_schema",name:"shellfish_response",strict:true,
    schema:{type:"object",required:["answer"],properties:{answer:{type:"string"}}}}
' "$PROVIDER_TEST_BODY" >/dev/null || fail 'responses did not normalize common request parameters'

# Retry one HTTP/2 reset when no response body arrived.
export PROVIDER_TEST_ATTEMPTS="$tmp/curl-attempts"
PROVIDER_TEST_FAIL_ONCE=1 OPENAI_API_KEY=test zsh -f "$run" <"$req" >"$res"
assert_equal 2 "$(<"$PROVIDER_TEST_ATTEMPTS")"
assert_usage

# Do not retry a reset after response data has started streaming.
cat >"$PROVIDER_TEST_RESPONSE" <<'EOF'
data: {"type":"response.output_text.delta","delta":"partial"}
EOF
: >"$PROVIDER_TEST_ATTEMPTS"
if PROVIDER_TEST_STATUS=000 PROVIDER_TEST_CURL_STATUS=92 OPENAI_API_KEY=test \
    zsh -f "$run" <"$req" >"$res" 2>"$tmp/error"; then
  fail 'partial HTTP/2 reset was accepted'
fi
assert_equal 1 "$(<"$PROVIDER_TEST_ATTEMPTS")"
jq -e -s '. == [{type:"_assistant_message_delta",text:"partial"}]' \
  "$res" >/dev/null || fail 'partial HTTP/2 reset lost streamed output'
unset PROVIDER_TEST_ATTEMPTS

# Report the ChatGPT transport's top-level error detail.
print -r -- '{"detail":"unsupported parameter"}' >"$PROVIDER_TEST_RESPONSE"
if PROVIDER_TEST_STATUS=400 OPENAI_API_KEY=test zsh -f "$run" <"$req" \
    >"$res" 2>"$tmp/error"; then
  fail 'Responses HTTP error was accepted'
fi
grep -Fq -- 'HTTP 400: unsupported parameter' "$tmp/error" ||
  fail 'Responses HTTP error detail was lost'

# Stream refusal deltas without repeating the done or completed text.
cat >"$PROVIDER_TEST_RESPONSE" <<'EOF'
data: {"type":"response.refusal.delta","item_id":"msg_1","output_index":0,"content_index":0,"sequence_number":1,"delta":"I cannot "}
data: {"type":"response.refusal.delta","item_id":"msg_1","output_index":0,"content_index":0,"sequence_number":2,"delta":"help with that."}
data: {"type":"response.refusal.done","item_id":"msg_1","output_index":0,"content_index":0,"sequence_number":3,"refusal":"I cannot help with that."}
data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","id":"msg_1","role":"assistant","content":[{"type":"refusal","refusal":"I cannot help with that."}]}]}}
EOF
OPENAI_API_KEY=test zsh -f "$run" <"$req" >"$res"
sf_test_provider_response "$res" || fail 'responses emitted an invalid refusal stream'
jq -e '.stop == "end" and .content == [{type:"text",text:"I cannot help with that."}]' \
  <<<"$REPLY" >/dev/null || fail 'responses lost or repeated the streamed refusal'
jq -e -s 'map(select(.type == "_assistant_message_delta") | .text) == ["I cannot ","help with that."]' \
  "$res" >/dev/null || fail 'responses did not stream refusal deltas exactly once'

# Preserve a refusal carried only by the completed response.
tail -n 1 "$PROVIDER_TEST_RESPONSE" >"$tmp/completed-refusal"
PROVIDER_TEST_RESPONSE="$tmp/completed-refusal" OPENAI_API_KEY=test zsh -f "$run" <"$req" >"$res"
sf_test_provider_response "$res" || fail 'responses emitted an invalid completed refusal'
jq -e '.stop == "end" and .content == [{type:"text",text:"I cannot help with that."}]' \
  <<<"$REPLY" >/dev/null || fail 'responses lost the completed refusal'

# Reject empty completions instead of completing an empty assistant.
print -r -- 'data: {"type":"response.completed","response":{"status":"completed","output":[]}}' >"$PROVIDER_TEST_RESPONSE"
if OPENAI_API_KEY=test zsh -f "$run" <"$req" >"$res" 2>"$tmp/error"; then
  fail 'empty completion was accepted'
fi
grep -Fq -- 'empty completed response' "$tmp/error" ||
  fail 'empty completion did not report a normalization error'
[[ ! -s $res ]] || fail 'empty completion emitted assistant events'

# Discard incomplete call arguments.
cat >"$PROVIDER_TEST_RESPONSE" <<'EOF'
data: {"type":"response.incomplete","response":{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[{"type":"function_call","call_id":"call_cut","name":"shell","arguments":"{\"command\":"}],"usage":{"input_tokens":10,"output_tokens":5}}}
EOF
OPENAI_API_KEY=test zsh -f "$run" <"$req" >"$res"
sf_test_provider_response "$res" || fail 'responses emitted an invalid incomplete stream'
jq -e '. == {type:"assistant",stop:"length",content:[],usage:{input_tokens:10,output_tokens:5}}' \
  <<<"$REPLY" >/dev/null || fail 'responses kept incomplete call arguments'

# An incomplete reply stopped by filters is a failure, not a token limit.
for reply in empty partial; do
  {
    if [[ $reply == partial ]]; then
      print -rl -- 'data: {"type":"response.output_text.delta","delta":"partial reply"}' \
        'data: {"type":"response.output_item.done","item":{"type":"function_call","call_id":"call_1","name":"shell","arguments":"{}"}}'
    fi
    print -rl -- 'data: {"type":"response.incomplete","response":{"status":"incomplete","incomplete_details":{"reason":"content_filter"},"output":[]}}' ''
  } >"$PROVIDER_TEST_RESPONSE"
  if OPENAI_API_KEY=test zsh -f "$run" <"$req" >"$res" 2>"$tmp/error"; then
    fail "responses accepted a filtered $reply reply"
  fi
  assert_equal 'openai_responses: The provider blocked the reply with its content filter.' "$(<"$tmp/error")"
  if [[ $reply == partial ]]; then
    jq -es '. == [{type:"_assistant_message_delta",text:"partial reply"}]' \
      "$res" >/dev/null || fail 'responses lost partial text or completed a filtered reply'
  else
    [[ ! -s $res ]] || fail 'responses emitted assistant events for an empty filtered reply'
  fi
done

# Read Codex model limits.
cat >"$tmp/codex" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >"$CODEX_TEST_ARGS"
cat "$CODEX_TEST_CATALOG"
EOF
chmod +x "$tmp/codex"
export CODEX_TEST_ARGS="$tmp/codex-args"
export CODEX_TEST_CATALOG="$tmp/codex-models.json"
cat >"$tmp/codex-request.json" <<'EOF'
{
  "format_version": 1,
  "system": "test",
  "messages": [{"type":"user","content":[{"type":"text","text":"hello"}]}],
  "tools": [],
  "request":{"model":"gpt-codex-test","max_tokens":42},
  "endpoint":"https://chatgpt.com/backend-api/codex/responses"
}
EOF
cat >"$CODEX_TEST_CATALOG" <<'EOF'
{"models":[{"slug":"other","context_window":1000},{"slug":"gpt-codex-test","context_window":272000}]}
EOF
(builtin cd -- "$tmp" && zsh -f "$codex_context_window" <"$tmp/codex-request.json" >"$res")
jq -e '. == {context_window:272000}' "$res" >/dev/null
assert_equal 'debug models --bundled' "$(<"$CODEX_TEST_ARGS")"

print -r -- '{"models":[]}' >"$CODEX_TEST_CATALOG"
if zsh -f "$codex_context_window" <"$tmp/codex-request.json" >"$res"; then
  fail 'unknown Codex model context was reported as available'
fi

# Parse streamed responses.
cat >"$PROVIDER_TEST_RESPONSE" <<'EOF'
data: {"type":"response.output_text.delta","delta":"ok"}
data: {"type":"response.completed","response":{"status":"completed","output":[],"usage":{"input_tokens":100,"input_tokens_details":{"cached_tokens":85},"output_tokens":7,"output_tokens_details":{"reasoning_tokens":3}}}}

EOF
OPENAI_API_KEY=test zsh -f "$run" <"$req" >"$res"
assert_usage

# Resolve relative Codex credentials.
cat >"$tmp/auth.json" <<'EOF'
{"auth_mode":"chatgpt","tokens":{"access_token":"test-token","account_id":"test-account"}}
EOF
(builtin cd -- "$tmp" && CODEX_HOME=. zsh -f "$codex_run" <"$tmp/codex-request.json" >"$res")
assert_usage
jq -e 'has("max_output_tokens") | not' "$PROVIDER_TEST_BODY" >/dev/null ||
  fail 'Codex sent an unsupported output limit'

# Codex never permits disabling certificate verification.
jq '.config={insecure_tls:true}' "$tmp/codex-request.json" >"$tmp/insecure-codex.json"
if CODEX_HOME="$tmp" zsh -f "$codex_run" <"$tmp/insecure-codex.json" \
    >"$res" 2>"$tmp/insecure-codex.err"; then
  fail 'Codex accepted insecure TLS'
fi
grep -q 'Codex transport must use the built-in secure endpoint' "$tmp/insecure-codex.err"
if zsh -f "$codex_context_window" <"$tmp/insecure-codex.json" >"$res"; then
  fail 'Codex metadata accepted insecure TLS'
fi

# Codex credentials never go to a model-supplied endpoint.
jq '.endpoint="https://other.test/responses"' "$tmp/codex-request.json" >"$tmp/other-codex.json"
if CODEX_HOME="$tmp" zsh -f "$codex_run" <"$tmp/other-codex.json" \
    >"$res" 2>"$tmp/other-codex.err"; then
  fail 'Codex accepted another endpoint'
fi
grep -q 'Codex transport must use the built-in secure endpoint' "$tmp/other-codex.err"
if zsh -f "$codex_context_window" <"$tmp/other-codex.json" >"$res"; then
  fail 'Codex metadata accepted another endpoint'
fi

# Keep the streamed text, in the completed message's place.
cat >"$PROVIDER_TEST_RESPONSE" <<'EOF'
data: {"type":"response.output_text.delta","delta":"ok"}
data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"reasoning","id":"rs_1","summary":[]},{"type":"message","content":[{"type":"output_text","text":"ok, unstreamed"}]},{"type":"function_call","call_id":"call_1","name":"shell","arguments":"{}"}]}}

EOF
OPENAI_API_KEY=test zsh -f "$run" <"$req" >"$res"
sf_test_provider_response "$res" || fail 'responses emitted an invalid stream'
jq -e '.content | map(.type) == ["reasoning","text","tool_call"] and .[1].text == "ok"' \
  <<<"$REPLY" >/dev/null || fail 'responses did not keep the streamed text'

# Preserve partial output on provider failure.
print -rl -- 'data: {"type":"response.output_text.delta","delta":"partial"}' \
  'data: {"type":"response.failed","response":{"error":{"code":"server_error","message":"Please retry"}}}' \
  >"$PROVIDER_TEST_RESPONSE"
if OPENAI_API_KEY=test zsh -f "$run" <"$req" >"$res" 2>"$tmp/error"; then
  fail 'provider failure was accepted'
fi
grep -Fq -- 'response.failed: server_error: Please retry' "$tmp/error" ||
  fail 'provider failure details were lost'
jq -e -s '. == [{type:"_assistant_message_delta",text:"partial"}]' "$res" >/dev/null

# Preserve streamed reasoning and calls.
cat >"$PROVIDER_TEST_RESPONSE" <<'EOF'
data: {"type":"response.reasoning_summary_text.delta","output_index":0,"item_id":"rs_1","summary_index":0,"delta":"why"}
data: {"type":"response.output_item.done","output_index":0,"item":{"type":"reasoning","id":"rs_1","summary":[{"type":"summary_text","text":"why"}],"encrypted_content":"secret"}}
data: {"type":"response.output_item.added","output_index":1,"item":{"type":"function_call","id":"fc_1","call_id":"call_1","name":"shell","arguments":""}}
data: {"type":"response.function_call_arguments.delta","output_index":1,"delta":"{\"command\":"}
data: {"type":"response.function_call_arguments.done","output_index":1,"arguments":"{\"command\":\"pwd\"}"}
data: {"type":"response.output_item.done","output_index":1,"item":{"type":"function_call","id":"fc_1","call_id":"call_1","name":"shell","arguments":"{\"command\":\"pwd\"}"}}
data: {"type":"response.completed","response":{"status":"completed","output":[],"usage":{"input_tokens":10,"output_tokens":5}}}

EOF
OPENAI_API_KEY=test zsh -f "$run" <"$req" >"$res"
sf_test_provider_response "$res" || fail 'responses emitted an invalid call stream'
jq -e '
  .stop == "tool_calls" and
  .content == [
    {type:"reasoning",text:"why",opaque:{type:"reasoning",id:"rs_1",summary:[{type:"summary_text",text:"why"}],encrypted_content:"secret"}},
    {type:"tool_call",id:"call_1",name:"shell",input:{command:"pwd"}}]
' <<<"$REPLY" >/dev/null || fail 'responses lost streamed reasoning or calls'

# Map flat call batches.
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
  "request":{"model":"gpt-test"},
  "endpoint":"https://api.openai.test"
}
JSON
cat >"$PROVIDER_TEST_RESPONSE" <<'EOF'
data: {"type":"response.output_text.delta","delta":"ok"}
data: {"type":"response.completed","response":{"status":"completed","output":[],"usage":{"input_tokens":1,"output_tokens":1}}}
EOF
OPENAI_API_KEY=test zsh -f "$run" <"$batch_request" >"$res"
jq -e '
  (.input | map(.type)) ==
    ["message","message","function_call","function_call_output","function_call","function_call_output"] and
  (.input | map(.call_id) | map(select(. != null))) ==
    ["call_1","call_1","call_2","call_2"] and
  .input[2].arguments == "{\"command\":\"pwd\"}"
' "$PROVIDER_TEST_BODY" >/dev/null || fail 'responses did not map a flat call batch'

# Prompt and tool result images.
jq -c '.messages[0].content += [{type:"image",url:"data:image/png;base64,iVBORw0KGgo="}] |
  .messages[3].content = [{type:"text",text:"shot"},
  {type:"image",url:"data:image/png;base64,iVBORw0KGgo="}] |
  .messages[5].content = [{type:"image",url:"data:image/png;base64,iVBORw0KGgo="}]' \
  "$batch_request" >"$tmp/images.json"
OPENAI_API_KEY=test zsh -f "$run" <"$tmp/images.json" >"$res"
jq -e '
  .input[0].content == [{type:"input_text",text:"run both"},
    {type:"input_image",image_url:"data:image/png;base64,iVBORw0KGgo="}] and
  [.input[] | select(.type == "function_call_output") | .output] == [
    [{type:"input_text",text:"shot"},{type:"input_image",image_url:"data:image/png;base64,iVBORw0KGgo="}],
    [{type:"input_image",image_url:"data:image/png;base64,iVBORw0KGgo="}]]
' "$PROVIDER_TEST_BODY" >/dev/null || fail 'responses did not send prompt or tool result images'

# The provider always streams, so a stream option is refused.
jq -c '.request.stream = false' "$req" >"$tmp/no-stream.json"
if OPENAI_API_KEY=test zsh -f "$run" <"$tmp/no-stream.json" >"$res" 2>"$tmp/error"; then
  fail 'responses accepted a stream option'
fi
grep -Fq -- 'invalid request' "$tmp/error" || fail 'responses did not explain the refused stream option'
