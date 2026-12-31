#!/usr/bin/env zsh

# The projector turns live core events and loaded durable records into one
# presentation action vocabulary. Actions are NUL-joined fields; the first is
# the action type.

source "${0:A:h:h:h}/_helpers.zsh"
sf_test_source libexec/tui/render/view.zsh libexec/tui/project.zsh

typeset header=$(head -n 1 "$SF_TEST_SESSIONS/complete.jsonl")

# Join one action per line for comparison; a trailing empty field shows as "|".
actions() { print -rl -- ${(@)${(@)SF_TUI_ACTIONS//$'\0'/ | }% } }

project() {
  local mode=$1
  SF_TUI_PROJECT_LINE=null
  shift
  sf_tui_project "$mode" "$@" || fail "the projector rejected: $*"
  REPLY=$(actions)
}

# Live previews render once, and the durable record that follows closes them.
project live \
  '{"type":"_assistant_start"}' \
  '{"type":"_assistant_message_delta","text":"I will look."}' \
  '{"type":"_assistant_reasoning_delta","text":"weighing"}' \
  '{"type":"assistant","stop":"end","content":[{"type":"text","text":"I will look."},{"type":"reasoning","text":"weighing"}],"usage":{"input_tokens":2,"output_tokens":1}}'
assert_equal 'message_start | agent
message_delta | 0 | text | I will look. |
message_delta | 1 | reasoning | weighing |
message_end
usage | 2 ↑ 1 ↓ |' "$REPLY"

# A response draws what its deltas have not, even across batches.
project live '{"type":"_assistant_start"}' '{"type":"_assistant_message_delta","text":"I will"}'
project live \
  '{"type":"assistant","stop":"end","content":[{"type":"text","text":"I will look."},{"type":"reasoning","text":"weighing"}]}'
assert_equal 'message_delta | 0 | text |  look. |
message_delta | 1 | reasoning | weighing |
message_end' "$REPLY"
# Hidden reasoning in the final record does not displace streamed text.
typeset hidden='{"type":"assistant","stop":"end","content":[{"type":"reasoning","text":"","opaque":"fixture"},{"type":"text","text":"Here it is."}]}'
project live '{"type":"_assistant_start"}' '{"type":"_assistant_message_delta","text":"Here it is."}'
project live "$hidden"
assert_equal 'message_end' "$REPLY"
project live '{"type":"_assistant_start"}' '{"type":"_assistant_message_delta","text":"Here"}'
project live "$hidden"
assert_equal 'message_delta | 0 | text |  it is. |
message_end' "$REPLY"
# A long response carries across batches without exceeding the argument limit.
typeset long=${(l:140000::x:)}
project live '{"type":"_assistant_start"}' \
  "{\"type\":\"_assistant_message_delta\",\"text\":\"$long\"}"
project live "{\"type\":\"assistant\",\"stop\":\"end\",\"content\":[{\"type\":\"text\",\"text\":\"$long tail\"}]}"
assert_equal 'message_delta | 0 | text |  tail |
message_end' "$REPLY"
# A final block that does not match the live prefix must not emit a sliced tail.
project live '{"type":"_assistant_start"}' '{"type":"_assistant_message_delta","text":"Yes."}'
project live '{"type":"assistant","stop":"end","content":[{"type":"reasoning","text":"Compare both paths."},{"type":"text","text":"Yes."}]}'
[[ $REPLY != *'are both paths.'* ]] || fail 'the projector drew a suffix from the wrong block'
# Deltas join the way a cancelled response saves them, so it draws nothing more.
project live '{"type":"_assistant_start"}' \
  '{"type":"_assistant_message_delta","text":"a"}' \
  '{"type":"_assistant_reasoning_delta","text":""}' \
  '{"type":"_assistant_message_delta","text":"b"}' \
  '{"type":"assistant","stop":"cancelled","content":[{"type":"text","text":"a"},{"type":"reasoning","text":""},{"type":"text","text":"b"}]}'
assert_equal 'message_start | agent
message_delta | 0 | text | a |
message_delta | 1 | reasoning |  |
message_delta | 2 | text | b |
message_end' "$REPLY"
project live '{"type":"_assistant_start"}' \
  '{"type":"assistant","stop":"end","content":[{"type":"text","text":"whole"}]}'
assert_equal 'message_start | agent
message_delta | 0 | text | whole |
message_end' "$REPLY"

# A loaded durable response produces the same ordered message actions.
project load \
  '{"type":"assistant","stop":"end","content":[{"type":"text","text":"I will look."},{"type":"reasoning","text":"weighing"}],"usage":{"input_tokens":2,"output_tokens":1,"reasoning_tokens":40}}'
assert_equal 'message_start | agent
message_delta | 0 | text | I will look. |
message_delta | 1 | reasoning | weighing | 40
message_end
usage | 2 ↑ 1 ↓ | 40' "$REPLY"

# A cutoff shows one inline notice after the reply, live and on replay.
typeset partial='{"type":"assistant","stop":"length","content":[{"type":"text","text":"So far"}],"usage":{"input_tokens":2,"output_tokens":1}}'
project live '{"type":"_assistant_start"}' '{"type":"_assistant_message_delta","text":"So far"}'
project live "$partial"
assert_equal 'message_end
execution_end | length | notice | Response incomplete. | full |  |  |
usage | 2 ↑ 1 ↓ |' "$REPLY"
project load "$partial"
assert_equal 'message_start | agent
message_delta | 0 | text | So far |
message_end
execution_end | length | notice | Response incomplete. | full |  |  |
usage | 2 ↑ 1 ↓ |' "$REPLY"

# An empty reply still explains why nothing was shown.
for mode in live load; do
  project "$mode" '{"type":"assistant","stop":"length","content":[]}'
  assert_equal 'message_start | agent
message_end
execution_end | length | notice | Response incomplete. | full |  |  |' "$REPLY"
done

# User records render in both modes; the header's system text and prompt
# history only on replay.
typeset briefed=$(jq -c '.profile.system = [{text:"be brief"}]' <<<"$header")
project load "$briefed" '{"type":"user","content":[{"type":"text","text":"Hello"}]}'
assert_equal 'cwd | /fixture
commands
details |  |  |  | default | 0 | 0 | 0
identity | test/fake-model
message_start | system
message_delta | 0 | text | be brief |
message_end
message_start | user
message_delta | 0 | text | Hello |
message_end
prompt | Hello | load' "$REPLY"
project live "$briefed" '{"type":"user","content":[{"type":"text","text":"Hello"}]}'
assert_equal 'cwd | /fixture
commands
details |  |  |  | default | 0 | 0 | 0
identity | test/fake-model
message_start | user
message_delta | 0 | text | Hello |
message_end
prompt | Hello | live' "$REPLY"

# Tool calls update one execution and settle it with their own preview hints.
project live \
  '{"type":"_execution_start","id":"call_1","name":"shell","user_text":"shell · make test","user_preview_lines":2}' \
  '{"type":"tool_result","id":"call_1","exit_code":0,"user_text":"shell · make test\nok","model_content":[{"type":"text","text":"ok"}],"user_preview_lines":"full"}'
assert_equal 'execution_update | call_1 | tool | shell · make test | 2 |
execution_end | call_1 | tool | shell · make test
ok | full | agent |  |' "$REPLY"

# No template can hide a sandbox request or its outcome.
project live \
  '{"type":"_execution_start","id":"call_2","name":"shell","sandbox_access":"requested"}' \
  '{"type":"_execution_start","id":"call_2","name":"shell","sandbox_access":"approved"}' \
  '{"type":"tool_result","id":"call_2","exit_code":0,"sandbox_access":"approved"}'
assert_equal 'execution_update | call_2 | tool | shell | default | requested
execution_update | call_2 | tool | shell | default | approved
execution_end | call_2 | tool | shell | default | agent | approved |' "$REPLY"
project load \
  '{"type":"tool_result","id":"call_2","user_text":"shell","exit_code":126,"sandbox_access":"denied"}'
assert_equal 'execution_end | call_2 | tool | shell | default | agent | denied | 1' "$REPLY"
project load \
  '{"type":"tool_result","id":"call_2","user_text":"shell","exit_code":0,"sandbox_access":"session"}'
assert_equal 'execution_end | call_2 | tool | shell | default | agent | approved for session |' "$REPLY"

# A replay has no transient execution start. Remember the call across batches.
project load '{"type":"assistant","content":[{"type":"tool_call","id":"replay","name":"shell"}]}'
project load '{"type":"tool_result","id":"replay","exit_code":126,"sandbox_access":"denied"}'
assert_equal 'execution_end | replay | tool | shell | default | agent | denied | 1' "$REPLY"

# A request shows its operation separately from the requested access.
project live \
  '{"type":"_tool_permission_request","id":"permission_1","tool":{"name":"shell","input":{"command":"ls"}},"reason":"look","timeout":120,"access":{"read":["/a"],"write":[],"domains":["example.com"]}}'
assert_equal 'permission | permission_1 | shell | Operation:
{"command":"ls"}
Access:
read /a
domains example.com | look | 120 | listed' "$REPLY"

# Normal tool execution carries no sandbox badge.
project live \
  '{"type":"_execution_start","id":"call_3","name":"skill","user_text":"Skill code-principles"}' \
  '{"type":"tool_result","id":"call_3","exit_code":0,"user_text":"Skill code-principles"}'
assert_equal 'execution_update | call_3 | tool | Skill code-principles | default |
execution_end | call_3 | tool | Skill code-principles | default | agent |  |' "$REPLY"

# Hook context is reference material; a hook notice speaks only to the reader.
# Drafts and results carry their own preview hints.
project live \
  '{"type":"_execution_start","lifecycle":"pre_tool_use","id":"1","user_text":"guard · checking","user_preview_lines":1}' \
  '{"type":"hook_result","lifecycle":"pre_tool_use","id":"1","user_text":"guard · ok","user_preview_lines":"full"}' \
  '{"type":"hook_result","lifecycle":"session_start","id":"2","user_text":"project · read","model_content":[{"type":"text","text":"context"}]}' \
  '{"type":"hook_result","lifecycle":"session_start","id":"3","model_content":[{"type":"text","text":"Git branch: main"}]}'
assert_equal 'execution_update | 1 | notice | guard · checking | 1 |
execution_end | 1 | notice | guard · ok | full |  |  |
execution_end | 2 | context | project · read | default | system |  |
execution_end | 3 | context |  | default | system |  |' "$REPLY"

# Hook headings follow their lifecycle, live or on replay.
project load \
  '{"type":"hook_result","lifecycle":"session_start","id":"1","model_content":[{"type":"text","text":"start"}]}' \
  '{"type":"hook_result","lifecycle":"user_prompt_submit","id":"2","model_content":[{"type":"text","text":"prompt"}]}' \
  '{"type":"hook_result","lifecycle":"pre_tool_use","id":"3","model_content":[{"type":"text","text":"before"}]}' \
  '{"type":"hook_result","lifecycle":"stop","id":"4","model_content":[{"type":"text","text":"later"}]}'
assert_equal 'execution_end | 1 | context |  | default | system |  |
execution_end | 2 | context |  | default |  |  |
execution_end | 3 | context |  | default |  |  |
execution_end | 4 | context |  | default |  |  |' "$REPLY"
project load \
  '{"type":"hook_result","lifecycle":"session_start","id":"5","user_text":"startup notice"}'
assert_equal 'execution_end | 5 | notice | startup notice | default | system |  |' "$REPLY"
project load \
  '{"type":"hook_result","lifecycle":"session_start","id":"6","user_text":"reference image","model_content":[{"type":"image","url":"data:image/png;base64,iVBORw0KGgo="}]}'
assert_equal 'execution_end | 6 | context | reference image | default | system |  |' "$REPLY"

# A command denies the prompt it handles; that is not a failure.
project load \
  '{"type":"hook_result","lifecycle":"user_prompt_submit","id":"6","user_text":"**Shell** pwd","action":"deny"}'
assert_equal 'execution_end | 6 | notice | **Shell** pwd | default |  |  |' "$REPLY"

# Permissions show the tool name, raw input, and configured timeout.
project live \
  '{"type":"_tool_permission_request","id":"permission_1","tool":{"name":"shell","input":{"command":"git status"}},"access":{"unrestricted":true},"reason":"writes outside the sandbox","timeout":30}'
assert_equal \
  'permission | permission_1 | shell | Operation:
{"command":"git status"}
Access:
Full permissions (this call only) | writes outside the sandbox | 30 | bypass' \
  "$REPLY"

# Long access lists and unrestricted commands are shown whole.
typeset long=${(l:400::x:)}
project live '{"type":"_tool_permission_request","id":"p1","tool":{"name":"shell","input":{"command":"'$long' end"}},"access":{"unrestricted":true},"timeout":30}'
[[ $REPLY == *"$long end"* ]] || fail 'the prompt cut an unrestricted command'
project live '{"type":"_tool_permission_request","id":"p1","tool":{"name":"write_file","input":{"content":"'$long' end"}},"access":{"read":["/'$long'"],"write":["/last"]},"timeout":30}'
[[ $REPLY == *"read /$long"$'\n'"write /last"* && $REPLY != *"$long end"* ]] ||
  fail 'the prompt cut the access list'

# Review status and closure are transient actions for the matching prompt.
project live \
  '{"type":"_tool_permission_review","id":"p1","decision":"approve","reason":"authorized"}' \
  '{"type":"_tool_permission_update","id":"p1","decision":"approve","timeout":10}' \
  '{"type":"_tool_permission_end","id":"p1"}'
assert_equal 'permission_review | p1 | approve | authorized
permission_update | p1 | approve | 10
permission_end | p1' "$REPLY"

# Errors split their heading from the detail below it.
project live '{"type":"error","user_text":"Cancelled.\nstopped by the user"}'
assert_equal 'error | Cancelled. | stopped by the user' "$REPLY"

# The header and later updates carry model identity; usage reads its window.
project load "$header"
assert_equal 'cwd | /fixture
commands
details |  |  |  | default | 0 | 0 | 0
identity | test/fake-model' "$REPLY"
project load "$(jq -c '.model.context_window=200' <<<"$header")"
project live '{"type":"_assistant_start"}' \
  '{"type":"assistant","stop":"end","content":[],"usage":{"input_tokens":75,"cached_tokens":15,"output_tokens":5}}'
assert_equal 'message_start | agent
message_end
usage | 75 ↑ 20% ⦿ 5 ↓ 38% of 200 ◔ |' "$REPLY"

# The header also describes its components and sandbox by name.
typeset equipped=$(jq -c '.profile += {tools:["@tools/read_file","/x/tools/shell"],
  hooks:["@hooks/project/environment"],sandbox:["@sandboxes/example","@sandboxes/other"],config:{
    read_file:{sandbox:{access:{read:["~/a"],write:[],domains:[]}}},
    shell:{sandbox:{access:{read:["~/b"],write:["~/c"],domains:["github.com"]}}}}}' \
  <<<"$header")
project live "$equipped"
assert_equal 'cwd | /fixture
commands
details | read_file, shell |  | project/environment | example or other | 2 | 1 | 1
identity | test/fake-model' "$REPLY"

# The loaded path event names the session the client now owns.
project load '{"type":"_session_load","path":"/sessions/live.jsonl"}'
assert_equal 'session | /sessions/live.jsonl' "$REPLY"

# A switch names one session file and can supply a draft.
project live '{"type":"_session_switch","path":"/sessions/child.jsonl","draft":"Try again"}'
assert_equal 'switch | /sessions/child.jsonl | Try again' "$REPLY"

# A loaded tool call carries ordering only, so the renderer can close the
# block before it.
project load \
  '{"type":"assistant","stop":"tool_calls","content":[{"type":"text","text":"running"},{"type":"tool_call","id":"call_1","name":"shell","input":{"command":"pwd"}}]}'
assert_equal 'message_start | agent
message_delta | 0 | text | running |
message_delta | 1 | inert |  |
message_end' "$REPLY"

# Command context displays as a durable result rather than a transient notice.
project load '{"type":"command_context","model_content":[{"type":"text","text":"context"}],"user_text":"staged"}'
assert_equal 'execution_end | command | notice | staged | full |  |  |' "$REPLY"

# Model-only records present nothing.
project live '{"type":"state_update","name":"probe","value":true}'
assert_equal '' "$REPLY"

# An unsupported or malformed line rejects the whole batch.
integer project_status=0
sf_tui_project live '{"type":"_assistant_message_delta","text":"partial"}' \
  '{"type":"_unknown"}' || project_status=$?
assert_equal 1 "$project_status"
assert_equal 0 "${#SF_TUI_ACTIONS}"
project_status=0
sf_tui_project live 'not json' || project_status=$?
assert_equal 1 "$project_status"
assert_equal 0 "${#SF_TUI_ACTIONS}"

# Hidden records still count toward visible headings.
SF_TUI_PROJECT_LINE=0
sf_tui_project load "$header" \
  '{"type":"state_update","name":"probe","value":true}' \
  '{"type":"user","content":[{"type":"text","text":"numbered"}]}' || fail 'could not project record numbers'
[[ $(actions) == *'message_start | user | 3'* ]] || fail 'heading did not use the file line'
print -r -- ok
