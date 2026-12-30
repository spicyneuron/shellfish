#!/usr/bin/env zsh

source "${0:A:h:h:h}/_helpers.zsh"
sf_test_source libexec/resume/discovery.zsh
sf_test_tmp subagent-compact
sf_test_frozen_profile

sf_session_directory
mkdir -p -- "$REPLY"
typeset agent="$ROOT/share/tools/subagent" session="$REPLY/parent.jsonl" provider="$tmp/provider"
sf_test_hook "$provider" <<'ZSH'
#!/usr/bin/env zsh
request=$(cat)
task=$(jq -r '.messages[-1].content[0].text' <<<"$request")
case $task in
  'first child task') answer='first answer' ;;
  'next child task')
    jq -e '[.messages[] | select(.type == "user") | .content[0].text][1:] ==
      ["first child task", "next child task"]' <<<"$request" >/dev/null || exit 1
    : >"${0:h}/ready"
    integer deadline=$(( SECONDS + 12 ))
    until [[ -f ${0:h}/release ]]; do
      (( SECONDS < deadline )) || exit 1
      sleep 0.02
    done
    answer='next answer' ;;
  *) answer='compacted history' ;;
esac
jq -cn --arg answer "$answer" '{type:"assistant",stop:"end",
  content:[{type:"text",text:$answer}],usage:{input_tokens:80,output_tokens:2}}'
ZSH
SF_TEST_MODEL=$(jq -c --arg provider "$provider" '.provider=$provider | .context_window=100' <<<"$SF_TEST_MODEL")
SF_TEST_PROFILE=$(jq -c --arg agent "$agent" '.tools=[$agent] | .commands=["@commands/compact"] |
  .hooks=["@hooks/autocompact"] | .config.subagent.max_active=1' <<<"$SF_TEST_PROFILE")
sf_test_session "$session"
# The oversized recent turn survives the first compaction and is cut by the second.
jq -cn '
  {type:"user",content:[{type:"text",text:"Original task."}]},
  {type:"assistant",stop:"end",content:[]},
  {type:"user",content:[{type:"text",text:("x" * 90000)}]},
  {type:"assistant",stop:"end",content:[],usage:{input_tokens:80,output_tokens:2}},
  {type:"user",content:[{type:"text",text:"Delegate this turn."}]}
' >>"$session"

call_agent() {
  SHELLFISH_SESSION="$session" SHELLFISH_EXECUTABLE="$ROOT/bin/shellfish" \
    SHELLFISH_CONFIG="$(sf_test_component_config tools/subagent "$session")" \
    "$agent/run" <<<"$1"
}

typeset started id inspect pending settled
started=$(call_agent '{"operation":"start","fork":true,"task":"first child task"}' 3>"$tmp/events")
jq -e '.exit_code == 0 and .answer == "first answer"' <<<"$started" >/dev/null ||
  fail 'foreground fork did not return the compacted transcript answer'
jq -c '.state_update[] | . + {type:"state_update"}' "$tmp/events" >>"$session"
id=$(jq -er '.agent_id' <<<"$started")
typeset stem="$session:h/.subagent-$id" file
typeset -a continuations=( "$stem".*.jsonl(N.) )
assert_equal 1 "${#continuations}"
inspect=$(jq -cn --arg id "$id" '{operation:"inspect",agent_id:$id}')
settled=$(call_agent "$inspect" 3>/dev/null)
jq -e '.working == false and .settled == true and .answer == "first answer"' <<<"$settled" >/dev/null ||
  fail 'inspect did not find the compacted transcript answer'

if [[ $OSTYPE == darwin* || $OSTYPE == linux* && $+commands[setsid] -ne 0 ]]; then
  pending=$(call_agent "$(jq -cn --arg id "$id" '{operation:"continue",agent_id:$id,
    background:true,task:"next child task"}')" 3>/dev/null)
  jq -e --arg id "$id" '.agent_id == $id and .working == true' <<<"$pending" >/dev/null
  integer waited=0
  until [[ -f $provider/ready ]]; do
    (( waited++ < 100 )) || fail 'background continuation did not start on the compacted history'
    sleep 0.05
  done
  pending=$(call_agent "$inspect" 3>/dev/null)
  jq -e '.working == true and .settled == false and .answer == null' <<<"$pending" >/dev/null ||
    fail 'inspect missed the lock after a second compaction'
  if call_agent "$(jq -cn --arg id "$id" '{operation:"continue",agent_id:$id,task:"overlap"}')" \
      3>/dev/null >"$tmp/refused"; then
    fail 'continuation overlapped the running turn after compaction'
  fi
  grep -q 'prior turn is still running' "$tmp/refused"
  if call_agent '{"operation":"start","task":"at cap"}' 3>/dev/null >"$tmp/refused"; then
    fail 'a running compacted subagent did not count toward the cap'
  fi
  grep -q 'active subagent limit reached' "$tmp/refused"
  : >"$provider/release"
  waited=0
  while true; do
    settled=$(call_agent "$inspect" 3>/dev/null)
    jq -e '.working == false' <<<"$settled" >/dev/null && break
    (( waited++ < 100 )) || fail 'background continuation did not finish'
    sleep 0.05
  done
  jq -e '.settled == true and .answer == "next answer"' <<<"$settled" >/dev/null ||
    fail 'inspect did not find the background answer after a second compaction'
  continuations=( "$stem".*.jsonl(N.) )
  assert_equal 2 "${#continuations}"
fi
for file in "${continuations[@]}"; do
  [[ ${file#$stem.} =~ '^[0-9]{8}T[0-9]{6}Z-[0-9]+-[0-9]+[.]jsonl$' ]] ||
    fail "invalid subagent continuation name: $file"
done

# Both resume modes must ignore newer subagent continuations.
touch -t 200001010000 "$session"
for limit in 1 0; do
  sf_resume_find $limit
  assert_equal "$session" "${(j: :)SF_RESUME_MATCHES}"
done
print -r -- ok
