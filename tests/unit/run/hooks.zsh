#!/usr/bin/env zsh
source "${0:A:h:h:h}/_helpers.zsh"
sf_test_tmp run-hook-contract
sf_test_frozen_profile
typeset hook="$tmp/prompt" session stream="$tmp/stream"
sf_test_hook "$hook" '{"user_text":"${output.stdout}"}' <<'ZSH'
#!/usr/bin/env zsh
[[ $# == 0 && $SHELLFISH_TURN_ID == <1-> && -d $SHELLFISH_TURN_STATE ]] || exit 2
input=$(cat)
case $input in
  image|image-only|image-fail)
    print -r -u3 -- '{"content":[{"type":"image","url":"data:image/png;base64,iVBORw0KGgo="}]}'
    [[ $input != image-fail ]] || exit 3
    [[ $input != image ]] || print -rn -- caption ;;
  bad-image) print -r -u3 -- '{"content":[{"type":"image","url":"https://example.com/a.png"}]}' ;;
  big-image)
    for i in {1..2}; do
      jq -cn '{content:[{type:"text",text:("é" * 300)}]}' >&3
    done ;;
  large-content)
    print -r -u3 -- '{"action":"deny"}'
    jq -cn '{content:[{type:"text",text:("x" * 200000)}]}' >&3 ;;
  switch)
    print -r -u3 -- '{"action":"deny"}'
    jq -cn --arg path "$SWITCH_CHILD" '{action:"switch",path:$path}' >&3 ;;
  fail) print -r -u3 -- '{"state_update":[{"name":"prompt/failed","value":true}],"action":"deny"}'; print -rn -u2 -- 'hook broke'; exit 3 ;;
  large-stderr) jq -nrj '"diagnostiqué\n" * 10000 + "end of diagnostic"' >&2; exit 7 ;;
  deny) print -r -u3 -- '{"action":"deny"}' ;;
  reason) print -r -u3 -- '{"action":"deny","reason":"prompt refused"}' ;;
  long-reason) jq -cn '{action:"deny",reason:("x" * 1001)}' >&3 ;;
  invalid) print -r -u3 -- '{"action":"approve"}' ;;
  state) print -r -u3 -- '{"state_update":[{"name":"prompt/state","value":2}]}' ;;
  interrupt) print -r -u3 -- '{"state_update":[{"name":"prompt/started","value":true}]}'
    : >"$INTERRUPT_MARKER"; sleep 30 ;;
esac
ZSH
sf_test_bind_hooks user_prompt_submit "$hook"
new_session() { session="$tmp/$1.jsonl"; sf_test_session "$session"; }
for input in image image-only; do
  new_session "$input"; sf_test_run "$input" "$session" >"$stream" || fail 'hook image failed'
  assert_canonical_session "$session"
  jq -es '.[1].model_content[-1] ==
    {type:"image",url:"data:image/png;base64,iVBORw0KGgo="}' "$session" >/dev/null ||
    fail 'hook image was not durable'
  jq -L "$ROOT" -es 'include "lib/session";
    .[1:] | session_messages | .[0].content |
    any(.[]; .type == "image" and .url == "data:image/png;base64,iVBORw0KGgo=")
  ' "$session" >/dev/null || fail 'hook image did not reach provider messages'
done
new_session large-content
sf_test_run large-content "$session" >"$stream" || fail 'large hook content failed'
jq -es '.[1].model_content[0].text == ("x" * 200000)' "$session" >/dev/null ||
  fail 'large hook content was not preserved'
for input in image-fail bad-image big-image; do
  new_session "$input"
  SHELLFISH_MAX_CONTENT_KB=1 sf_test_run "$input" "$session" >"$stream" 2>"$tmp/image.err" &&
    fail 'invalid or failed hook content succeeded'
  jq -es 'map(.type) == ["session","error"]' "$session" >/dev/null ||
    fail 'failed hook persisted content'
done
new_session deny; sf_test_run deny "$session" >"$stream" || fail 'prompt denial failed'
jq -e -s 'map(.type) == ["session","hook_result"] and
  .[1] == {type:"hook_result",lifecycle:"user_prompt_submit",id:"1",action:"deny",submission:true}' \
  "$session" >/dev/null || fail 'silent prompt denial was not durable'
sf_test_run state "$session" >"$stream" || fail 'turn after prompt denial failed'
assert_canonical_session "$session"
new_session reason; sf_test_run reason "$session" >"$stream" || fail 'prompt denial with reason failed'
jq -e -s 'map(.type) == ["session","hook_result"] and
  .[1].action == "deny" and .[1].reason == "prompt refused"' "$session" >/dev/null ||
  fail 'prompt denial reason was lost'
new_session switch
export SWITCH_CHILD="$tmp/child.jsonl"
jq -c --arg parent "$session" '.parent={path:$parent,line:1}' "$session" >"$SWITCH_CHILD"
sf_test_run switch "$session" >"$stream" || fail 'switch failed'
jq -es --arg child "$SWITCH_CHILD" '
  .[0] == {type:"_session_switch",path:$child} and .[1].type == "user" and .[-1].type == "assistant"
' "$stream" >/dev/null || fail 'switch did not continue the same turn'
[[ $(wc -l <"$session" | tr -d ' ') == 1 ]] || fail 'switch modified the source'
assert_canonical_session "$SWITCH_CHILD"
new_session fail; sf_test_run fail "$session" >"$stream" 2>"$tmp/fail.err" && fail 'nonzero hook succeeded'
[[ $(<"$tmp/fail.err") == *'failed with status 3'*'hook broke'* ]] || fail 'nonzero diagnostic lost'
jq -e -s 'map(.type) == ["session","state_update","error"]' "$session" >/dev/null ||
  fail 'failed hook lost state or applied its action'
new_session large-stderr
SHELLFISH_MAX_CAPTURE_KB=256 sf_test_run large-stderr "$session" >"$stream" 2>"$tmp/large.err" &&
  fail 'hook with large stderr succeeded'
jq -es 'length == 1 and .[0].type == "error" and
  (.[0].user_text | startswith("user_prompt_submit hook failed with status 7:") and
    endswith(("diagnostiqué\n" * 10000) + "end of diagnostic"))' "$stream" >/dev/null ||
  fail 'large hook diagnostic was not emitted intact'
tail -n +2 "$session" | cmp -s "$stream" - || fail 'large hook diagnostic was not saved'
new_session invalid; sf_test_run invalid "$session" >"$stream" 2>"$tmp/invalid.err" && fail 'invalid action succeeded'
[[ $(<"$tmp/invalid.err") == *'invalid control'* ]] || fail 'invalid action lost its diagnostic'
jq -e -s 'map(.type) == ["session","error"]' "$session" >/dev/null || fail 'invalid action settled'
new_session long-reason; sf_test_run long-reason "$session" >"$stream" 2>"$tmp/long.err" &&
  fail 'denial with a long reason succeeded'
[[ $(<"$tmp/long.err") == *'invalid control'* ]] || fail 'long denial reason lost its diagnostic'
new_session state; sf_test_run state "$session" >"$stream" || fail 'state-only hook failed'
jq -e -s '.[1] == {type:"state_update",name:"prompt/state",value:2,submission:true} and
  (map(.type) | index("hook_result") == null)' "$session" >/dev/null || fail 'state-only update was not durable'
# Interrupted work retains state, not an unfinished result.
typeset marker="$tmp/started"
new_session interrupt
jq -cn '{type:"user",content:[{type:"text",text:"interrupt"}]}' |
  INTERRUPT_MARKER=$marker "$ROOT/bin/shellfish" run --jsonl --session "$session" >"$stream" &
integer pid=$! interrupted=0
sf_test_wait test -e "$marker" || fail 'interrupt hook did not start'
kill -TERM "$pid"; wait "$pid" || interrupted=$?
(( interrupted == 143 )) || fail 'interrupted hook returned wrong status'
jq -e -s '.[1] == {type:"state_update",name:"prompt/started",value:true,submission:true} and
  (map(.type) | index("hook_result") == null)' "$session" >/dev/null ||
  fail 'interruption lost state or settled unfinished output'
# Stop receives final assistant text and can continue only with model feedback.
typeset provider="$tmp/provider/run" stop="$tmp/stop" count="$tmp/count" stop_input="$tmp/stop-input"
mkdir -p "${provider:h}"
cat >"$provider" <<'ZSH'
#!/usr/bin/env zsh
cat >/dev/null
integer n=0
[[ ! -s $REQUEST_COUNT ]] || n=$(<$REQUEST_COUNT)
(( n++ ))
print -r -- $n >"$REQUEST_COUNT"
print -r -- "{\"type\":\"assistant\",\"stop\":\"end\",\"content\":[{\"type\":\"text\",\"text\":\"answer $n\"}],\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}"
ZSH
sf_test_hook "$stop" '{"user_text":"${output.stdout}${output.stderr}"}' <<'ZSH'
#!/usr/bin/env zsh
cat >"$STOP_INPUT"
if [[ $1 == 1 ]]; then
  print -r -u3 -- '{"action":"deny","reason":"not finished"}'
  if [[ -n ${STOP_IMAGE:-} ]]; then
    print -r -u3 -- '{"content":[{"type":"image","url":"data:image/png;base64,iVBORw0KGgo="}]}'
    exit 0
  fi
  # A silent hook shows its text to the user only.
  [[ -e $STOP_SILENT ]] && print -rn -u2 -- 'checking again' || print -rn -- 'checking again'
fi
ZSH
chmod +x "$provider"
export REQUEST_COUNT=$count STOP_INPUT=$stop_input STOP_SILENT="$tmp/silent"
SF_TEST_MODEL=$(jq -c --arg provider "${provider:h}" '.provider=$provider' <<<"$SF_TEST_MODEL")
SF_TEST_PROFILE=$(jq -c '.hooks=[]' <<<"$SF_TEST_PROFILE")
sf_test_bind_hooks stop "$stop"
new_session stop; sf_test_run stop "$session" >"$stream" || fail 'stop continuation failed'
assert_equal 'answer 2' "$(<$stop_input)" 'stop input was not final assistant text'
assert_equal 2 "$(<$count)" 'stop did not continue provider'
jq -e -s 'map(select(.type == "hook_result") | {model_content,action,reason}) ==
  [{model_content:[{type:"text",text:"<context script=\"stop\">\nchecking again\n</context>"}],action:"deny",reason:"not finished"}]' "$session" \
  >/dev/null || fail 'stop feedback did not settle'
rm -f "$count"
new_session stop-image
STOP_IMAGE=1 sf_test_run stop "$session" >"$stream" || fail 'image-only stop feedback failed'
assert_equal 2 "$(<$count)" 'image-only stop feedback did not continue provider'
assert_canonical_session "$session"
new_session limit
SHELLFISH_MAX_REQUESTS_PER_TURN=1 sf_test_run stop "$session" >"$stream" 2>"$tmp/limit.err" &&
  fail 'request limit succeeded'
jq -e -s '.[-2].model_content[0].text == "<context script=\"stop\">\nchecking again\n</context>" and
  .[-1] == {type:"error",user_text:"provider request limit reached: 1"}' "$session" >/dev/null ||
  fail 'request limit lost feedback'
: >"$STOP_SILENT"
rm -f "$count"
new_session no-feedback; sf_test_run stop "$session" >"$stream" 2>"$tmp/feedback.err" && fail 'missing feedback succeeded'
assert_equal 1 "$(<$count)" 'stop without feedback requested again'
jq -e -s '.[-2].user_text == "checking again" and (.[-2] | has("model_content") | not) and
  .[-1] == {type:"error",user_text:"stop hook denied without model feedback"}' "$session" \
  >/dev/null || fail 'missing stop feedback was accepted'
# Ordered hooks see original input and preceding results. An action stops the list.
typeset hooks="$tmp/hooks" name
sf_test_hook "$hooks/one" '{"user_text":"${output.stdout}"}' <<'ZSH'
#!/usr/bin/env zsh
name=${0:h:t}; input=$(cat)
[[ $input == ordered ]] || exit 2
if [[ $name != one ]]; then
  [[ $name == two ]] && prev='one: ordered' || prev='two: ordered'
  jq -e -s --rawfile prev <(print -rn -- "$prev") 'any(.[]; .type == "hook_result" and .user_text == $prev)' \
    "$SHELLFISH_SESSION" >/dev/null || exit 3
fi
[[ $name != two || ! -e $FAIL_TWO ]] || exit 7
[[ $name != two || ! -e $DENY_TWO ]] || print -r -u3 -- '{"action":"deny"}'
print -rn -- "$name: $input"
ZSH
for name in two three; do
  sf_test_hook "$hooks/$name" '{"user_text":"${output.stdout}"}' <"$hooks/one/run"
done
export DENY_TWO="$tmp/deny-two" FAIL_TWO="$tmp/fail-two"
SF_TEST_MODEL=$(jq -c --arg provider "${SF_TEST_PROVIDER:h}" '.provider=$provider' <<<"$SF_TEST_MODEL")
SF_TEST_PROFILE=$(jq -c '.hooks=[]' <<<"$SF_TEST_PROFILE")
sf_test_bind_hooks user_prompt_submit "$hooks"/{one,two,three}
new_session ordered; sf_test_run ordered "$session" >"$stream" || fail 'ordered hooks failed'
jq -e -s 'map(select(.type == "hook_result") | .user_text) ==
  ["one: ordered","two: ordered","three: ordered"]' "$session" >/dev/null ||
  fail 'hook order or input was wrong'
: >"$DENY_TWO"; new_session denied; sf_test_run ordered "$session" >"$stream" || fail 'denial failed'
jq -e -s 'map(select(.type == "hook_result") | .user_text) == ["one: ordered","two: ordered"] and
  (map(.type) | index("user") == null)' "$session" >/dev/null || fail 'denial did not stop list'
rm "$DENY_TWO"; : >"$FAIL_TWO"; new_session later-error
sf_test_run ordered "$session" >"$stream" 2>"$tmp/later.err" && fail 'later hook succeeded'
jq -e -s 'map(select(.type == "hook_result") | .user_text) == ["one: ordered"] and
  .[-1].type == "error"' "$session" >/dev/null || fail 'later failure lost durable prefix'
rm "$FAIL_TWO"
for name in one two three; do
  print -r -- '{"on":"user_prompt_submit","match":{"pattern":"^ordered\\z"},"user_text":"${output.stdout}"}' \
    >"$hooks/$name/manifest.json"
done
new_session matched; sf_test_run ordered "$session" >"$stream" || fail 'matched hooks failed'
jq -e -s 'map(select(.type == "hook_result") | .user_text) ==
  ["one: ordered","two: ordered","three: ordered"]' "$session" >/dev/null ||
  fail 'matching hook order changed'
new_session unmatched; sf_test_run other "$session" >"$stream" || fail 'unmatched hooks failed'
jq -e -s 'all(.[]; .type != "hook_result") and any(.[]; .type == "user")' \
  "$session" >/dev/null || fail 'unmatched hooks ran or prompt was lost'
new_session multiline; sf_test_run $'ordered\n' "$session" >"$stream" ||
  fail 'multiline prompt matched exact pattern'
jq -e -s 'all(.[]; .type != "hook_result") and
  any(.[]; .type == "user" and .content[0].text == "ordered\n")' \
  "$session" >/dev/null || fail 'multiline prompt was not submitted intact'
print -r -- '{"on":"user_prompt_submit","match":{"pattern":"["}}' >"$hooks/one/manifest.json"
new_session invalid-match
sf_test_run other "$session" >"$stream" 2>"$tmp/match.err" &&
  fail 'invalid unmatched manifest succeeded'
[[ $(<"$tmp/match.err") == *'hook manifest must be valid'* ]] ||
  fail 'invalid match diagnostic was lost'
print -r -- ok
