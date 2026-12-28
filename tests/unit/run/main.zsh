#!/usr/bin/env zsh

source "${0:A:h:h:h}/_helpers.zsh"
sf_test_tmp run-command
sf_test_config
mkdir -p "$tmp/home" "$SF_TEST_CONFIG/system"
print -r -- 'initial system' >"$SF_TEST_CONFIG/system/source.md"
export HOME="${tmp:A}/home"

sf_test_model default "{
  \"provider\": \"$ROOT/tests/fixtures/provider\",
  \"request\": {\"model\": \"test-model\"}
}"
sf_test_profile default '{"system": ["source.md"]}'
typeset entry="$ROOT/bin/shellfish"
typeset output

# Plain mode prints only the answer.
output=$(zsh -f "$entry" run 'plain answer') || \
  fail 'plain run failed'
assert_equal 'plain answer' "$output" 'plain run prints only the answer'

# Multi-request turns print only the final assistant message.
output=$(zsh -f "$entry" run 'use a tool') || \
  fail 'plain tool run failed'
assert_equal 'Tool complete.' "$output" 'plain run included an intermediate assistant message'

# JSON mode returns a flattened final result, not a protocol record or turn stream.
typeset json_session="$tmp/json.jsonl"
output=$(zsh -f "$entry" run --json \
  --session-out "$json_session" 'use a tool') || fail 'JSON run failed'
print -r -- "$output" | jq -e --arg session "${json_session:a}" '
  keys == ["message","session","stop","usage"] and
  .message == "Tool complete." and .stop == "end" and
  (.usage | type == "object") and .session == $session
' >/dev/null || fail 'JSON run returned the wrong structure'
jq -es '[.[] | select(.type == "assistant")] | length == 2' "$json_session" >/dev/null ||
  fail 'JSON test did not exercise an intermediate assistant message'

# An answer larger than one process argument still reaches JSON output.
typeset chunk=${(l:75000::a:)}
output=$(print -rn -- "$chunk $chunk" | zsh -f "$entry" run --json) || fail 'large JSON run failed'
print -r -- "$output" | jq -e --rawfile chunk <(print -rn -- "$chunk") '.message == $chunk + " " + $chunk' >/dev/null ||
  fail 'JSON run changed a large answer'

# A detached turn acknowledges only after it owns the session lock. Competing
# runs must not append a second prompt, and the lock releases on completion.
zmodload zsh/system || fail 'cannot load session locking'
typeset lock_fd='' lock_error="$tmp/lock-error"
zsystem flock -t 0 -f lock_fd "$json_session.lock" || fail 'finished turn kept its lock'
zsystem flock -u "$lock_fd"
SF_TEST_PROVIDER_RELEASE="$tmp/release" "$entry" run --background --session "$json_session" held >/dev/null ||
  fail 'background run failed'
if "$entry" run --session "$json_session" competing >/dev/null 2>"$lock_error"; then
  fail 'concurrent turn was accepted'
fi
grep -q 'session turn already active' "$lock_error" ||
  fail 'concurrent turn reported the wrong failure'
jq -e -s 'all(.[]; .type != "user" or .content[0].text != "competing")' \
  "$json_session" >/dev/null ||
  fail 'concurrent turn appended a prompt'
: >"$tmp/release"
integer lock_wait=0
until zsystem flock -t 0 -f lock_fd "$json_session.lock" 2>/dev/null; do
  (( lock_wait++ < 100 )) || fail 'background turn kept its lock'
  sleep 0.1
done
zsystem flock -u "$lock_fd"
jq -e -s '.[-1].type == "assistant" and .[-1].stop == "end"' "$json_session" >/dev/null ||
  fail 'background lock released before turn completion'

# Standard input supplies the prompt.
output=$(print -rn -- 'piped answer' |
  zsh -f "$entry" run) || \
  fail 'piped run failed'
assert_equal 'piped answer' "$output" 'run accepts standard input'

# A message argument does not wait for an inherited pipe to close.
integer pipe_started=$SECONDS
output=$(zsh -f "$entry" run 'plain answer' \
  < <(sleep 5)) || fail 'run with an open pipe failed'
assert_equal 'plain answer' "$output" 'run ignores an unread pipe'
(( SECONDS - pipe_started < 3 )) || fail 'run waited for an inherited pipe to close'

# Positional prompt words are joined.
output=$(zsh -f "$entry" run \
  several prompt words) || fail 'multi-argument run failed'
assert_equal 'several prompt words' "$output" 'run joins positional prompt words'

# Create options preserve their values.
typeset forwarded_session="$tmp/forwarded.jsonl"
sf_test_model forwarded '{"request": {"model": "forwarded-model"}}'
output=$(zsh -f "$entry" run --session-out "$forwarded_session" \
  --model default --model forwarded --system '{"text":"forwarded system"}' \
  'plain answer') || fail 'forwarded run failed'
assert_equal 'plain answer' "$output" 'run keeps the prompt after a forwarded value'
head -n 1 "$forwarded_session" | jq -e '
  .model.request.model == "forwarded-model" and
  .profile.system == [{text:"initial system\n\nforwarded system"}]
' \
  >/dev/null || fail 'a forwarded option value did not reach the new session'

# Session reuse copies only the frozen profile, not the current system files.
typeset copied_session="$tmp/copied.jsonl"
print -r -- 'changed system' >"$SF_TEST_CONFIG/system/source.md"
cp "$forwarded_session" "$tmp/source-before"
output=$(zsh -f "$entry" run \
  --session-from "$forwarded_session" --session-out "$copied_session" \
  'copied answer') || fail 'run from a session failed'
assert_equal 'copied answer' "$output"
cmp -s "$forwarded_session" "$tmp/source-before" || fail 'run modified its source'
jq -es --slurpfile source "$forwarded_session" '
  .[0].profile == $source[0].profile and
  [.[] | select(.type == "user") | .content[0].text] == ["copied answer"]
' "$copied_session" >/dev/null || fail 'run did not reuse the stored profile'

# Startup hooks cannot change the current process's component snapshot.
typeset catalog_tool="$SF_TEST_CONFIG/tools/catalog" catalog_hook="$SF_TEST_CONFIG/hooks/edit_catalog"
typeset catalog_source="$tmp/catalog-source.jsonl" catalog_session catalog_request catalog_mode expected
typeset -a catalog_args
mkdir -p "$catalog_tool"
cat >"$catalog_tool/run" <<'ZSH'
#!/usr/bin/env zsh
cat >/dev/null
ZSH
chmod +x "$catalog_tool/run"
sf_test_hook "$catalog_hook" '{"on":"session_start"}' <<'ZSH'
#!/usr/bin/env zsh
manifest="$SHELLFISH_DIR/tools/catalog/manifest.json"
jq '.description += " changed"' "$manifest" >"$manifest.next" &&
  mv "$manifest.next" "$manifest"
ZSH
sf_test_profile catalog '{"tools":["catalog"],"hooks":["edit_catalog"]}'
for catalog_mode in fresh derived background; do
  print -r -- '{"description":"original","input_schema":{"type":"object"},"sandbox":false}' \
    >"$catalog_tool/manifest.json"
  catalog_session="$tmp/catalog-$catalog_mode.jsonl"
  catalog_request="$tmp/catalog-$catalog_mode.request"
  catalog_args=( -p catalog )
  expected=original
  case $catalog_mode in
    derived) catalog_args=( --session-from "$catalog_source" ) ;;
    background) catalog_args+=( --background ); expected='original changed' ;;
  esac
  SF_TEST_PROVIDER_REQUEST=$catalog_request \
    zsh -f "$entry" run "${catalog_args[@]}" --session-out "$catalog_session" catalog \
    >/dev/null || fail "$catalog_mode catalog run failed"
  integer catalog_wait=0
  until zsystem flock -t 0 -f lock_fd "$catalog_session.lock" 2>/dev/null; do
    (( catalog_wait++ < 100 )) || fail "$catalog_mode catalog turn did not finish"
    sleep 0.1
  done
  zsystem flock -u "$lock_fd"
  assert_canonical_session "$catalog_session" end
  jq -e --rawfile expected <(print -rn -- "$expected") '.tools[0].description == $expected' \
    "$catalog_request" >/dev/null || fail "$catalog_mode run used the wrong component snapshot"
  [[ $catalog_mode != fresh ]] || cp "$catalog_session" "$catalog_source"
  SF_TEST_PROVIDER_REQUEST=$catalog_request \
    zsh -f "$entry" run --session "$catalog_session" catalog >/dev/null ||
    fail 'existing session did not reload its catalog'
  jq -e '.tools[0].description == "original changed"' \
    "$catalog_request" >/dev/null || fail 'existing session used a stale component snapshot'
done

# Session source options are exclusive.
integer conflict_status=0
zsh -f "$entry" run --session "$forwarded_session" \
  --session-from "$forwarded_session" ignored >/dev/null 2>&1 || conflict_status=$?
(( conflict_status == 2 )) || fail 'run accepted session with session-from'

conflict_status=0
output=$(zsh -f "$entry" run --session "$forwarded_session" \
  -s "$forwarded_session" ignored 2>&1) || conflict_status=$?
[[ $output == *'--session may only be specified once'* && $conflict_status == 2 ]] ||
  fail 'run did not recognize -s as a repeated session'

# JSONL streams only new turn events.
typeset jsonl stream_session="$tmp/stream.jsonl"
zsh -f "$entry" run --session-create --session-out "$stream_session" >/dev/null ||
  fail 'stream session create failed'
typeset -i prefix=$(jq -es 'length' "$stream_session")
jsonl=$(print -r -- \
  '{"type":"user","content":[{"type":"text","text":"stream answer"}]}' |
  zsh -f "$entry" run --jsonl \
    --session "$stream_session") || fail 'JSONL run failed'
print -r -- "$jsonl" | jq -eRn -L "$ROOT" '
  include "lib/session";
  [inputs | fromjson] as $events |
  ($events | any(.type == "session") | not) and
  ($events | any(.type == "_assistant_message_delta")) and
  ($events | any(.type == "user")) and
  ($events | any(.type == "assistant" and (.usage | token_usage)))
' >/dev/null || fail 'JSONL run produced the wrong stream'

print -r -- "$jsonl" | jq -c 'select(.type | startswith("_") | not)' \
  >"$tmp/stream-durable"
jq -c . "$stream_session" | tail -n +$(( prefix + 1 )) >"$tmp/session-durable"
cmp -s "$tmp/stream-durable" "$tmp/session-durable" ||
  fail 'JSONL durable events differ from the appended session records'

# Images attached to a prompt persist and reach the provider after its text.
typeset image_record='{"type":"user","content":[{"type":"text","text":"look"},{"type":"image","url":"data:image/png;base64,iVBORw0KGgo="}]}'
print -r -- "$image_record" |
  SF_TEST_PROVIDER_REQUEST="$tmp/image-request" \
  zsh -f "$entry" run --jsonl --session "$stream_session" >/dev/null ||
  fail 'JSONL run rejected an image prompt'
jq -es --slurpfile record <(print -rn -- "$image_record") \
  '[.[] | select(.type == "user")] | last | . == $record[0]' "$stream_session" >/dev/null ||
  fail 'the image prompt was not persisted exactly'
jq -e '.messages[-1].content ==
  [{type:"text",text:"look"},{type:"image",url:"data:image/png;base64,iVBORw0KGgo="}]' \
  "$tmp/image-request" >/dev/null || fail 'the image prompt did not reach the provider'

# A user message over the content limit fails before it is stored.
integer chosen_section_status=0
print -rn -- "$image_record" | jq -c '. + {section:999}' |
  zsh -f "$entry" run --jsonl --session "$stream_session" \
    >/dev/null 2>"$tmp/chosen-section.err" || chosen_section_status=$?
assert_equal 2 "$chosen_section_status"

typeset -i users=$(jq -es '[.[] | select(.type == "user")] | length' "$stream_session")
jq -cn '{type:"user",content:[{type:"text",text:"look"},
  {type:"image",url:("data:image/png;base64," + ("A" * 2048))}]}' |
  SHELLFISH_MAX_CONTENT_KB=1 \
  zsh -f "$entry" run --jsonl --session "$stream_session" >/dev/null 2>"$tmp/oversized" &&
  fail 'run accepted a user message over the content limit'
grep -Fq 'user message exceeds content limit' "$tmp/oversized" ||
  fail 'run did not explain the oversized user message'
jq -es --argjson users $users '
  ([.[] | select(.type == "user")] | length) == $users and
  .[-1] == {type:"error",user_text:"user message exceeds content limit",submission:true}
' "$stream_session" >/dev/null || fail 'oversized submission stored a prompt or missed the marked error'
# The limit counts bytes: 600 two-byte characters fit 1 KB as characters only.
jq -cn '{type:"user",content:[{type:"text",text:("é" * 600)}]}' |
  SHELLFISH_MAX_CONTENT_KB=1 \
  zsh -f "$entry" run --jsonl --session "$stream_session" >/dev/null 2>&1 &&
  fail 'run measured the content limit in characters'

# Context discovery is frozen in the header before inference.
typeset context_provider="$tmp/context-provider"
typeset context_session="$tmp/context.jsonl" context_stream="$tmp/context.stream"
mkdir "$context_provider"
cp "$ROOT/tests/fixtures/provider/manifest.json" "$context_provider/manifest.json"
cp "$ROOT/tests/fixtures/provider/run" "$context_provider/run"
cat >"$context_provider/context_window" <<'ZSH'
#!/usr/bin/env zsh
pwd -P >"${0:h}/probe-cwd"
jq -e '.request.model == "test-model" and .endpoint == "https://example.invalid/context"' >/dev/null || exit 9
[[ $CONTEXT_SETTING == context-env ]] || exit 8
print -r -- '{"context_window":4321}'
ZSH
chmod +x "$context_provider/context_window"
sf_test_model context "{\"provider\": \"$context_provider\", \"endpoint\": \"https://example.invalid/context\"}"
sf_test_profile context '{"system": ["source.md"]}'
print -r -- CONTEXT_SETTING=context-env >"$SF_TEST_CONFIG/.env"
print -r -- '{"type":"user","content":[{"type":"text","text":"context"}]}' |
  zsh -f "$entry" run --jsonl -p context -m default -m context \
    --session-out "$context_session" >"$context_stream" ||
  fail 'context discovery run failed'
jq -eRn '
  [inputs | fromjson] as $events |
  ($events | map(.type) | index("session")) as $header |
  ($events | map(.type) | index("_assistant_start")) as $start |
  $header < $start and $events[$header].model.context_window == 4321
' <"$context_stream" >/dev/null || fail 'context discovery emitted the wrong order'
head -n 1 "$context_session" | jq -e \
  '.model.context_window == 4321' >/dev/null ||
  fail 'context discovery did not freeze the updated model'
assert_equal "$(pwd -P)" "$(<"$context_provider/probe-cwd")" 'context discovery ran in the wrong cwd'
rm "$context_provider/probe-cwd"
for window in null 1234; do
  context_session="$tmp/context-$window.jsonl"
  zsh -f "$entry" run --session-create -p context -m default -m context \
    -m "{\"context_window\":$window}" --session-out "$context_session" ||
    fail "session creation with context_window=$window failed"
  [[ ! -e "$context_provider/probe-cwd" ]] || fail "context_window=$window did not skip discovery"
  jq -e --argjson window "$window" '.model | has("context_window") and .context_window == $window' \
    "$context_session" >/dev/null || fail "session did not freeze context_window=$window"
done
cat >"$context_provider/context_window" <<'ZSH'
#!/usr/bin/env zsh
cat >/dev/null
printf '%70000s' ''
print -r -- '{"context_window":4321}'
ZSH
context_session="$tmp/context-overflow.jsonl"
print -r -- '{"type":"user","content":[{"type":"text","text":"overflow"}]}' |
  zsh -f "$entry" run --jsonl -p context -m default -m context \
    --session-out "$context_session" >/dev/null ||
  fail 'overlong context discovery blocked inference'
head -n 1 "$context_session" | jq -e \
  '.model.context_window == null' >/dev/null ||
  fail 'overlong context discovery accepted a truncated JSON tail'
cat >"$context_provider/context_window" <<'ZSH'
#!/usr/bin/env zsh
cat >/dev/null
exit 7
ZSH
context_session="$tmp/context-unavailable.jsonl"
print -r -- '{"type":"user","content":[{"type":"text","text":"fallback"}]}' |
  zsh -f "$entry" run --jsonl -p context -m default -m context \
    --session-out "$context_session" >/dev/null ||
  fail 'unavailable context discovery blocked inference'
head -n 1 "$context_session" | jq -e \
  '.model.context_window == null' >/dev/null ||
  fail 'unavailable context discovery did not freeze null'

# Invalid session paths fail cleanly.
typeset invalid_path="$tmp/invalid-path" invalid_path_output="$tmp/invalid-path.out"
ln -s "$SF_TEST_CONFIG" "$invalid_path"
integer invalid_path_status=0
print -r -- \
  '{"type":"user","content":[{"type":"text","text":"ignored"}]}' |
  zsh -f "$entry" run --jsonl --session "$invalid_path" \
  >"$invalid_path_output" 2>"$tmp/invalid-path.stderr" || invalid_path_status=$?
(( invalid_path_status == 1 ))
[[ ! -s $invalid_path_output ]]
[[ $(<"$tmp/invalid-path.stderr") == *"invalid session path: $invalid_path"* ]] ||
  fail 'JSONL prepare failure omitted stderr diagnostic'

# Invalid input combinations are rejected.
integer exit_code=0
zsh -f "$entry" run --json --jsonl >/dev/null 2>&1 || exit_code=$?
(( exit_code == 2 )) || fail 'run accepted --json with --jsonl'
exit_code=0
print -n piped | zsh -f "$entry" run argument >/dev/null 2>&1 || \
  exit_code=$?
(( exit_code == 2 )) || fail 'run accepted prompt argument and stdin together'
exit_code=0
print -n '{}' | zsh -f "$entry" run --jsonl >/dev/null 2>&1 || \
  exit_code=$?
(( exit_code == 2 )) || fail 'run accepted noncanonical JSON input'
exit_code=0
zsh -f "$entry" run --session-create --session "$stream_session" \
  >/dev/null 2>&1 || exit_code=$?
(( exit_code == 2 )) || fail 'session creation accepted an existing session'
exit_code=0
zsh -f "$entry" run --session-create prompt \
  >/dev/null 2>&1 || exit_code=$?
(( exit_code == 2 )) || fail 'session creation accepted a prompt argument'
exit_code=0
print -r -- prompt | zsh -f "$entry" run --session-create \
  >/dev/null 2>&1 || exit_code=$?
(( exit_code == 2 )) || fail 'session creation accepted a prompt on stdin'

if SHELLFISH_MAX_REQUESTS_PER_TURN=bad \
    SF_TEST_PROVIDER_REQUEST="$tmp/invalid-limit-request" \
    zsh -f "$entry" run --session "$stream_session" prompt \
    >/dev/null 2>"$tmp/invalid-limit.err"; then
  fail 'invalid request limit succeeded'
fi
assert_equal 'shellfish: SHELLFISH_MAX_REQUESTS_PER_TURN must be a positive integer' \
  "$(<"$tmp/invalid-limit.err")"
[[ ! -e $tmp/invalid-limit-request ]] || fail 'invalid request limit invoked the provider'

print -r -- 'ok'
