#!/usr/bin/env zsh

source "${0:A:h:h:h}/_helpers.zsh"
sf_test_source lib/session.zsh
sf_test_tmp run-tool-sandbox
mkdir "$tmp/host-temp"
export TMPDIR="$tmp/host-temp" TMPPREFIX="$tmp/manifest-prefix"
sf_test_frozen_profile
typeset session stream="$tmp/stream"
SF_TEST_PROFILE=$(jq -c '.sandbox="@sandboxes/fence"' <<<"$SF_TEST_PROFILE")
typeset env_command='print -rn -- "${DECLARED-unset} ${UNDECLARED-unset} ${EXPORTED-unset} ${SHELLFISH_SHARE_DIR-unset}"'
mkdir -p "$SHELLFISH_DIR"
print -rl -- DECLARED=declared-file UNDECLARED=undeclared-file >"$SHELLFISH_DIR/.env"
export EXPORTED=exported

# A sandboxed tool needs fence on PATH when it runs. ZDOTDIR keeps a user's
# .zshenv from restoring PATH.
typeset no_fence="$tmp/no-fence"
mkdir "$no_fence"
ln -s "$commands[jq]" "$commands[zsh]" "$no_fence/"
session="$tmp/sandbox-missing.jsonl"
sf_test_session "$session"
ZDOTDIR=$no_fence PATH="$no_fence:/usr/bin:/bin" SF_TEST_PROVIDER_TOOL_CALL=1 \
  sf_test_run sandbox "$session" >"$stream" 2>/dev/null ||
  fail 'missing sandbox runner failed the turn'
jq -eRn '[inputs | fromjson | select(.type == "tool_result")][0] |
  .exit_code == 126 and (.user_text | contains("sandboxing requires fence")) and
  (.model_content[0].text | contains("sandboxing requires fence"))
' <"$stream" >/dev/null || fail 'missing sandbox runner was not skipped'

# A tool's own stderr stays out of model content even for a launch-like status.
typeset stderr_tool="$tmp/stderr-tool"
cat >"$stderr_tool" <<'SH'
#!/bin/sh
printf 'tool-only diagnostic\n' >&2
exit 127
SH
chmod +x "$stderr_tool"
sf_test_shell_tool '.user_text="${output.stderr}"' "$stderr_tool"
session="$tmp/sandbox-stderr.jsonl"
sf_test_session "$session"
SF_TEST_PROVIDER_TOOL_CALL=1 sf_test_run sandbox "$session" >"$stream" ||
  fail 'sandboxed stderr fixture failed the turn'
jq -es '
  [.[] | select(.type == "tool_result")][0] |
  .exit_code == 127 and .user_text == "tool-only diagnostic\n" and (has("model_content") | not)
' "$stream" >/dev/null || fail 'tool stderr leaked into model content'

# Bundled helpers are readable outside the project, without exposing other resources.
sf_test_shell_tool '.environment=[]'
SF_TEST_PROFILE=$(jq -c '.hooks=[] | del(.config.shell.sandbox)' <<<"$SF_TEST_PROFILE")
mkdir "$tmp/project"
session="$tmp/sandbox-library.jsonl"
( builtin cd -- "$tmp/project"; sf_test_session "$session" )
SF_TEST_PROVIDER_TOOL_CALL=1 SF_TEST_PROVIDER_TOOL_COMMAND='
  source "$SHELLFISH_SHARE_DIR/lib/skills.zsh" || exit 1
  sf_skills_scalar ready || exit 1
  [[ ! -r $SHELLFISH_SHARE_DIR/help.txt ]] || exit 2
  if made=$(mktemp "$SHELLFISH_SHARE_DIR/lib/sandbox-write.XXXXXX" 2>/dev/null); then
    rm -f -- "$made"
    exit 3
  fi
  print -rn -- "$REPLY"
' sf_test_run library "$session" >"$stream" || fail 'bundled library turn failed'
jq -eRn '[inputs | fromjson | select(.type == "tool_result")][0] |
  .exit_code == 0 and .model_content[0].text == "ready\nexit 0"
' <"$stream" >/dev/null || fail 'bundled library access was missing or too broad'
SF_TEST_PROFILE=$(jq -c '.config.shell.sandbox.access={deny_read:["@lib/capped.zsh"]}' <<<"$SF_TEST_PROFILE")
session="$tmp/sandbox-library-denied.jsonl"
( builtin cd -- "$tmp/project"; sf_test_session "$session" )
SF_TEST_PROVIDER_TOOL_CALL=1 SF_TEST_PROVIDER_TOOL_EXTRA=$(jq -cn --arg dir "$SF_SHARE/lib" \
  '{request_sandbox_access:{read:[$dir],reason:"Read the bundled helper"}}') \
  SF_TEST_PROVIDER_TOOL_COMMAND='
  if cat "$SHELLFISH_SHARE_DIR/lib/capped.zsh" >/dev/null 2>&1; then exit 1; fi
  print -rn -- blocked
' sf_test_run library "$session" >"$stream" || fail 'denied library turn failed'
jq -es '
  all(.[]; .type != "_tool_permission_request") and
  any(.[]; .type == "tool_result" and .exit_code == 0 and
    (.model_content[0].text | startswith("blocked\nexit 0")))
' "$stream" >/dev/null || fail 'covered library access prompted or overrode a policy deny'

# The clean environment preserves Fence's proxy and blocks unlisted domains.
sf_test_shell_tool '.environment=["TMPPREFIX"] | .sandbox.access.domains=["baseline.example.com"]'
SF_TEST_PROFILE=$(jq -c 'del(.config.shell.sandbox)' <<<"$SF_TEST_PROFILE")
session="$tmp/sandbox-network.jsonl"
sf_test_session "$session"
SF_TEST_PROVIDER_TOOL_CALL=1 SF_TEST_PROVIDER_TOOL_COMMAND="curl --silent --show-error --max-time 3 --output /dev/null --write-out '%{http_code}' http://blocked.invalid" \
  sf_test_run sandbox "$session" >"$stream" || fail 'sandbox network turn failed'
jq -eRn '[inputs | fromjson | select(.type == "tool_result")][0] |
  .exit_code == 0 and .model_content[0].text == "403\nexit 0"
' <"$stream" >/dev/null || fail 'sandbox proxy was unavailable or allowed an unlisted domain'
assert_canonical_session "$session"

# A readonly project must be outside Fence's writable temp directories.
typeset readonly_project=$(mktemp -d "$ROOT/.readonly-project.XXXXXX")
(
  trap 'rm -rf -- "$readonly_project"' EXIT
  cd -- "$readonly_project"
  print -r -- readable >source
  SF_TEST_PROFILE=$(jq -c --arg tool "$ROOT/share/tools/shell_readonly" '.tools=[$tool]' <<<"$SF_TEST_PROFILE")
  session="$tmp/readonly.jsonl"
  sf_test_session "$session"
  SF_TEST_PROVIDER_TOOL_CALL=1 SF_TEST_PROVIDER_TOOL_NAME=shell_readonly \
    SF_TEST_PROVIDER_TOOL_COMMAND='cat source && touch marker' \
    sf_test_run 'create marker' "$session" >"$stream"
  jq -es 'any(.[]; .type == "tool_result" and .exit_code != 0 and
    (.model_content[0].text | contains("readable")))' "$stream" >/dev/null ||
    fail 'readonly shell did not read the project and report the denied write'
  [[ ! -e marker ]] || fail 'readonly shell wrote to the project'
)

# A sandbox violation enters the same captured output seen by templates and hooks.
mkdir "$tmp/bin"
typeset fence="$tmp/bin/fence"
typeset fence_arguments="$tmp/fence-arguments"
cat >"$fence" <<'ZSH'
#!/usr/bin/env zsh
log='' settings=''
base=${0:A:h:h}
print -rl -- "$@" >"$base/fence-arguments"
while (( $# )); do
  case $1 in
    --fence-log-file) log=$2; shift 2 ;;
    --settings) settings=$2; shift 2 ;;
    --) shift; break ;;
    *) shift ;;
  esac
done
cp "$settings" "$base/fence-policy.json" || exit 1
[[ -z $log ]] || print -r -- '[fence:logstream] ✗ file-write-create /etc/denied' >"$log"
exec "$@"
ZSH
chmod +x "$fence"
export PATH="$tmp/bin:$PATH"
typeset sandbox_post="$tmp/sandbox-post" sandbox_output="$tmp/sandbox-output.json"
sf_test_hook "$sandbox_post" <<'ZSH'
#!/usr/bin/env zsh
jq -c .tool_response >"$SANDBOX_OUTPUT"
ZSH
export SANDBOX_OUTPUT=$sandbox_output
sf_test_bind_hooks post_tool_use "$sandbox_post"
SF_TEST_PROFILE=$(jq -c --arg reader "$ROOT/share/tools/read_file" '
  .tools += [$reader] |
  .config.shell={label:"tool-only", sandbox:{access:{read:["/shell/read"],write:["/shell/write"],
    domains:["github.com","*.npmjs.org"]}}} |
  .config.read_file.sandbox.access={read:["/reader/read"],write:["/reader/write"],domains:["reader.example.com"]}
' <<<"$SF_TEST_PROFILE")
session="$tmp/sandbox-denied.jsonl"
sf_test_session "$session"
SF_TEST_PROVIDER_TOOL_CALL=1 SF_TEST_PROVIDER_TOOL_COMMAND='[[ $SHELLFISH_CONFIG == '\''{"label":"tool-only"}'\'' ]] || exit 4; print -rn -- output; exit 3' \
  sf_test_run sandbox "$session" >"$stream" || fail 'sandbox denial turn failed'
jq -eRn '
  [inputs | fromjson | select(.type == "tool_result")][0] |
  .exit_code == 3 and
  (.user_text | contains("print -rn -- output; exit 3\noutput\nexit 3\n<sandbox_notice>")) and
  (.model_content[0].text | contains("output\nexit 3\n<sandbox_notice>"))
' <"$stream" >/dev/null || fail 'sandbox denial did not annotate the model text'
jq -e --slurpfile output "$sandbox_output" '
  . as $result |
  $output[0].exit_code == $result.exit_code and
  $output[0].stdout == $result.model_content[0].text and
  ($output[0].stdout | contains("<sandbox_notice>"))
' < <(jq -c 'select(.type == "tool_result")' "$stream") >/dev/null ||
  fail 'post_tool_use did not receive the rendered sandbox output'
SF_TEST_PROFILE=$(jq -c '.hooks=[]' <<<"$SF_TEST_PROFILE")
jq -e --arg library "$SF_SHARE/lib" '
  .filesystem.allowRead == ["/shell/read",$library] and
  .filesystem.allowWrite == ["/shell/write"] and
  .filesystem.allowExecute == ["."] and .allowPty == true and
  .network.allowedDomains == ["github.com","*.npmjs.org"] and
  .network.allowLocalBinding == false and .network.allowLocalOutbound == false and
  .network.allowLocalOutboundPorts == [] and .command.useDefaults == true and
  .filesystem.defaultDenyRead == true and
  (.filesystem.denyRead | index("**/.env") != null and index("~/.ssh/**") != null) and
  (.filesystem.denyWrite | index("**/.shellfish/**") != null)
' "$tmp/fence-policy.json" >/dev/null || fail 'profile lists did not replace their baseline or preserve other defaults'
typeset policy_path
policy_path=$(jq -rRn '[inputs] | .[index("--settings") + 1]' <"$fence_arguments") ||
  fail 'cannot read temporary sandbox policy path'
[[ ! -e $policy_path ]] || fail 'temporary sandbox policy survived tool cleanup'

# Path grants need policy permissions even without any domain grants.
SF_TEST_PROFILE=$(jq -c '.config.shell.sandbox.access.domains=[]' <<<"$SF_TEST_PROFILE")
session="$tmp/sandbox-path-grants.jsonl"
sf_test_session "$session"
SF_TEST_PROVIDER_TOOL_CALL=1 sf_test_run paths "$session" >"$stream" ||
  fail 'path-only sandbox grants failed the turn'
jq -e --arg library "$SF_SHARE/lib" '
  .filesystem.allowRead == ["/shell/read",$library] and
  .filesystem.allowWrite == ["/shell/write"] and
  .network.allowedDomains == []' "$tmp/fence-policy.json" >/dev/null ||
  fail 'path-only grants did not reach the sandbox policy'

SF_TEST_PROFILE=$(jq -c '.tools |= map(select(endswith("/read_file") | not)) | del(.config)' <<<"$SF_TEST_PROFILE")
jq -eRn --arg temp "${TMPDIR:A}" '
  [inputs] as $args |
  [range(0; $args | length) as $i |
    select($args[$i] == "--expose-host-path-rw") | $args[$i + 1]] as $paths |
  ($paths | index("/tmp") != null and index($temp) != null)
' <"$fence_arguments" >/dev/null || fail 'sandbox did not grant the standard temp directories'
if [[ $OSTYPE == darwin* ]]; then
  typeset darwin_temp
  darwin_temp=$(/usr/bin/getconf DARWIN_USER_TEMP_DIR)
  jq -eRn --arg temp "${darwin_temp:A}" '
    [inputs] as $args |
    [range(0; $args | length) as $i |
      select($args[$i] == "--expose-host-path-rw") | $args[$i + 1]] |
    index($temp) != null
  ' <"$fence_arguments" >/dev/null || fail 'sandbox did not grant the Darwin temp directory'
fi
assert_canonical_session "$session"

session="$tmp/sandbox-tolerated.jsonl"
sf_test_session "$session"
SF_TEST_PROVIDER_TOOL_CALL=1 SF_TEST_PROVIDER_TOOL_COMMAND='print -rn -- output' \
  sf_test_run sandbox "$session" >"$stream" || fail 'tolerated denial turn failed'
jq -eRn '
  [inputs | fromjson | select(.type == "tool_result")][0] |
  .exit_code == 0 and .model_content[0].text == "output\nexit 0"
' <"$stream" >/dev/null || fail 'a succeeding tool was annotated'
jq -e --arg library "$SF_SHARE/lib" '
  .filesystem.allowRead == [".",$library] and .network.allowedDomains == ["baseline.example.com"]
' "$tmp/fence-policy.json" >/dev/null || fail 'baseline library access needed profile grants'

# Each deny list is an ordinary default. Replace one without clearing the other.
typeset native_profile=$SF_TEST_PROFILE policy_fixture="$tmp/policy-fixture"
mkdir "$policy_fixture"
SF_TEST_PROFILE=$(jq -c --arg dir "$policy_fixture" '
  .config.shell.sandbox.access={read:[$dir], deny_read:[$dir + "/*.key"],
    pty:false, local_bind:true, local_ports:[8080]}
' <<<"$native_profile")
session="$tmp/policy.jsonl"
sf_test_session "$session"
SF_TEST_PROVIDER_TOOL_CALL=1 sf_test_run policy "$session" >"$stream" ||
  fail 'custom policy turn failed'
jq -e --arg dir "$policy_fixture" --arg library "$SF_SHARE/lib" '
  .allowPty == false and .network.allowLocalBinding and
  .network.allowLocalOutbound == false and .network.allowLocalOutboundPorts == [8080] and
  .filesystem.allowRead == [$dir,$library] and .filesystem.allowWrite == ["."] and
  .filesystem.denyRead == [$dir + "/*.key"] and
  (.filesystem.denyWrite | index("**/.shellfish/**") != null)
' "$tmp/fence-policy.json" >/dev/null || fail 'a deny override did not replace just its own list'
SF_TEST_PROFILE=$native_profile

# The manifest baseline covers requests without adding a session grant.
session="$tmp/baseline-request.jsonl"
sf_test_session "$session"
SF_TEST_PROVIDER_TOOL_CALL=1 SF_TEST_PROVIDER_TOOL_EXTRA='{"request_sandbox_access":{
  "write":["."],"domains":["baseline.example.com"],"reason":"Use baseline access"}}' \
  sf_test_run baseline "$session" >"$stream" || fail 'baseline request failed the turn'
jq -es '
  all(.[]; .type != "_tool_permission_request" and .type != "state_update") and
  any(.[]; .type == "tool_result" and .exit_code == 0)
' "$stream" >/dev/null || fail 'baseline access did not run without approval'

# An approved grant request runs the call sandboxed with the extra access.
typeset granted="$tmp/granted" grant_input
mkdir "$granted"
grant_input=$(jq -cn --arg dir "$granted" '{request_sandbox_access:{
  write:[$dir],domains:["Grant.Example.com"],reason:"Write the fixture output"}}')
session="$tmp/grant-once.jsonl"
sf_test_session "$session"
SF_TEST_PROVIDER_TOOL_CALL=1 SF_TEST_PROVIDER_TOOL_EXTRA=$grant_input \
  SF_TEST_PROVIDER_TOOL_COMMAND='print -rn -- granted' \
  SF_TEST_PROVIDER_REQUEST="$tmp/grant-request.json" \
  sf_test_run grant "$session" \
    '{"type":"_tool_permission_response","id":"permission_1","decision":"approve"}' \
    >"$stream" || fail 'grant approval turn failed'
jq -e '.tools[] | select(.name == "shell").input_schema.properties.request_sandbox_access |
  .type == "object" and (.required // []) == []' "$tmp/grant-request.json" >/dev/null ||
  fail 'model schema lacks the grant field'
jq -eRn --arg dir "$granted" '
  [inputs | fromjson] as $events |
  ($events | map(select(.type == "_tool_permission_request"))[0].access ==
    {read:[],write:[$dir],domains:["grant.example.com"]}) and
  ([$events[] | select(.type == "_execution_start") | .sandbox_access] == ["requested","approved"]) and
  ($events | map(select(.type == "tool_result"))[0] |
    .exit_code == 0 and .model_content[0].text == "granted\nexit 0" and .sandbox_access == "approved") and
  ($events | any(.type == "_session_switch") | not)
' <"$stream" >/dev/null || fail 'grant approval produced the wrong records'
# Approved access belongs in the policy, not in overriding host-path mounts.
jq -e --arg dir "$granted" --arg library "$SF_SHARE/lib" '
  .network.allowedDomains == ["baseline.example.com","grant.example.com"] and
  .filesystem.allowRead == [".",$library] and .filesystem.allowWrite == [".",$dir]' "$tmp/fence-policy.json" >/dev/null ||
  fail 'grant did not reach the sandbox policy'
head -1 "$session" | jq -e '.profile.config.shell.sandbox.access == null' >/dev/null ||
  fail 'a one-call grant changed the session profile'
assert_canonical_session "$session"

# A session approval keeps the grant, so later calls have it without asking.
SF_TEST_PROFILE=$(jq -c '.config.shell.sandbox.access={deny_write:["**/protected"]}' <<<"$SF_TEST_PROFILE")
session="$tmp/grant-session.jsonl"
sf_test_session "$session"
SF_TEST_PROVIDER_TOOL_CALL=1 SF_TEST_PROVIDER_TOOL_EXTRA=$grant_input \
  SF_TEST_PROVIDER_TOOL_COMMAND='print -rn -- kept' \
  sf_test_run grant "$session" \
    '{"type":"_tool_permission_response","id":"permission_1","decision":"approve_session"}' \
    >"$stream" || fail 'session grant turn failed'
jq -eRn '
  [inputs | fromjson] as $events |
  ($events | all(.type != "_session_switch")) and
  ($events | any(.type == "state_update" and .name == "sandbox/shell")) and
  ($events | map(select(.type == "tool_result"))[0] |
    .exit_code == 0 and .sandbox_access == "session" and
    (.model_content[0].text | startswith("kept\nexit 0\n<sandbox_notice>This access is granted")))
' <"$stream" >/dev/null || fail 'session grant produced the wrong records'
jq -e '.profile.config.shell.sandbox.access == {deny_write:["**/protected"]}' \
  <(head -n 1 "$session") >/dev/null || fail 'session grant mutated the source'
jq -es --arg dir "$granted" '
  any(.[]; . == {type:"state_update",name:"sandbox/shell",
    value:{read:[],write:[$dir],domains:["grant.example.com"]}})
' "$session" >/dev/null || fail 'session grant was not persisted on the original file'
: >"$fence_arguments"
SF_TEST_PROVIDER_TOOL_CALL=1 SF_TEST_PROVIDER_TOOL_COMMAND='print -rn -- again' \
  sf_test_run again "$session" >"$stream" || fail 'turn after a session grant failed'
jq -eRn '[inputs | fromjson] | all(.type != "_tool_permission_request")' <"$stream" >/dev/null ||
  fail 'a kept grant asked again'
jq -e --arg dir "$granted" '.filesystem.allowWrite == [".",$dir] and (.filesystem.denyWrite | index("**/protected") != null)' \
  "$tmp/fence-policy.json" >/dev/null || fail 'a kept grant did not reach a later call'
assert_canonical_session "$session"

# Explicit requests for kept access run without another review, including
# reads beneath a write grant and equivalent path spellings.
grant_input=$(jq -cn --arg dir "$granted" '{request_sandbox_access:{
  read:[$dir + "/child"],write:[$dir + "/./"],domains:["Grant.Example.com"],
  reason:"Reuse the approved access"}}')
SF_TEST_PROVIDER_TOOL_CALL=1 SF_TEST_PROVIDER_TOOL_EXTRA=$grant_input \
  SF_TEST_PROVIDER_REQUEST="$tmp/kept-request.json" \
  SF_TEST_PROVIDER_TOOL_COMMAND='print -rn -- already' \
  sf_test_run again "$session" >"$stream" || fail 'repeated access request failed'
jq -eRn '[inputs | fromjson] as $events |
  ($events | all(.type != "_tool_permission_request" and .type != "_session_switch")) and
  ($events | map(select(.type == "tool_result"))[0] |
    .exit_code == 0 and .sandbox_access == "session" and
    (.model_content[0].text | contains("This access is granted for the rest of this session")))
' <"$stream" >/dev/null || fail 'kept access was requested again'
jq -e '.messages | any(.type == "tool_result" and
  (.content[0].text | contains("This access is granted for the rest of this session")))' \
  "$tmp/kept-request.json" >/dev/null || fail 'the model did not receive the session access notice'

# Review hooks receive the resolved access still needed and the operation alone.
typeset permission="$tmp/permission" permission_input="$tmp/permission-input"
sf_test_hook "$permission" '{"on":"permission_request"}' <<'ZSH'
#!/usr/bin/env zsh
cat >"$PERMISSION_INPUT"
print -r -u3 -- '{"action":"deny","reason":"review denied"}'
ZSH
export PERMISSION_INPUT=$permission_input
typeset review_session="$tmp/grant-review.jsonl" notes="$tmp/notes"
SF_TEST_PROFILE=$(jq -c --arg hook "$permission" '.hooks=[$hook]' <<<"$SF_TEST_PROFILE") \
  sf_test_session "$review_session"
jq -cn --arg dir "$granted" '{type:"state_update",name:"sandbox/shell",
  value:{read:[],write:[$dir],domains:[]}}' >>"$review_session"
SF_TEST_PROVIDER_TOOL_CALL=1 SF_TEST_PROVIDER_TOOL_EXTRA=$(jq -cn --arg dir "$granted" --rawfile notes <(print -rn -- "$notes") \
  '{request_sandbox_access:{read:[$notes + "/../notes",$dir],reason:"Read the notes"}}') \
  sf_test_run review "$review_session" >"$stream" || fail 'reviewed access turn failed'
jq -e --rawfile notes <(print -rn -- "$notes") '
  .tool_input == {command:"true"} and
  .sandbox_access == {read:[$notes],write:[],domains:[],reason:"Read the notes"}
' "$permission_input" >/dev/null || fail 'review hook received unresolved access'

# A partially covered request asks only for new access, not path-prefix lookalikes.
grant_input=$(jq -cn --arg dir "$granted" '{request_sandbox_access:{
  read:[$dir + "/child"],write:[$dir,$dir + "-other"],
  domains:["grant.example.com","new.example.com"],reason:"Need more access"}}')
SF_TEST_PROVIDER_TOOL_CALL=1 SF_TEST_PROVIDER_TOOL_EXTRA=$grant_input \
  sf_test_run more "$session" \
    '{"type":"_tool_permission_response","id":"permission_1","decision":"deny"}' \
    >"$stream" || fail 'partially covered access failed the turn'
jq -eRn --arg dir "$granted" '[inputs | fromjson] as $events |
  ($events | map(select(.type == "_tool_permission_request")) | map(.access)) ==
    [{read:[],write:[$dir + "-other"],domains:["new.example.com"]}] and
  ($events | map(select(.type == "tool_result"))[0].exit_code == 126)
' <"$stream" >/dev/null || fail 'partial request did not isolate missing access'

# Read grants cover children, and domain wildcards cover subdomains, not the apex.
typeset grant_profile=$SF_TEST_PROFILE
SF_TEST_PROFILE=$(jq -c --arg dir "$granted" '.config.shell.sandbox.access =
  {read:[$dir],write:[],domains:["*.grant.example.com"]}' <<<"$SF_TEST_PROFILE")
session="$tmp/grant-covered.jsonl"
sf_test_session "$session"
grant_input=$(jq -cn --arg dir "$granted" '{request_sandbox_access:{
  read:[$dir + "/child"],domains:["api.grant.example.com","*.child.grant.example.com"],
  reason:"Already allowed"}}')
SF_TEST_PROVIDER_TOOL_CALL=1 SF_TEST_PROVIDER_TOOL_EXTRA=$grant_input \
  sf_test_run covered "$session" >"$stream" || fail 'covered read and domains failed'
jq -eRn '[inputs | fromjson] as $events |
  ($events | all(.type != "_tool_permission_request")) and
  ($events | map(select(.type == "tool_result"))[0] |
    .exit_code == 0 and .sandbox_access == "session")
' <"$stream" >/dev/null || fail 'covered read or domain asked for approval'
grant_input=$(jq -cn --arg dir "$granted" '{request_sandbox_access:{
  read:[$dir],write:[$dir],domains:["grant.example.com","evilgrant.example.com"],
  reason:"Need writes and the apex"}}')
SF_TEST_PROVIDER_TOOL_CALL=1 SF_TEST_PROVIDER_TOOL_EXTRA=$grant_input \
  sf_test_run uncovered "$session" \
    '{"type":"_tool_permission_response","id":"permission_1","decision":"deny"}' \
    >"$stream" || fail 'read escalation failed the turn'
jq -eRn --arg dir "$granted" '[inputs | fromjson] as $events |
  ($events | map(select(.type == "_tool_permission_request")) | map(.access)) ==
    [{read:[],write:[$dir],domains:["grant.example.com","evilgrant.example.com"]}] and
  ($events | map(select(.type == "tool_result"))[0].exit_code == 126)
' <"$stream" >/dev/null || fail 'read grant or wildcard silently escalated access'
SF_TEST_PROFILE=$grant_profile

# Native relative paths and an unrestricted domain allowlist cover requests.
SF_TEST_PROFILE=$(jq -c '.config.shell.sandbox.access={read:["."],write:["."],domains:["*"]}' <<<"$SF_TEST_PROFILE")
session="$tmp/native-covered.jsonl"
sf_test_session "$session"
grant_input=$(jq -cn --arg cwd "$PWD" '{request_sandbox_access:{
  read:[$cwd + "/child"],write:[$cwd + "/child"],domains:["any.example.com"],
  reason:"Already allowed by the profile"}}')
SF_TEST_PROVIDER_TOOL_CALL=1 SF_TEST_PROVIDER_TOOL_EXTRA=$grant_input \
  sf_test_run covered "$session" >"$stream" || fail 'configured coverage failed the turn'
jq -eRn '[inputs | fromjson] as $events |
  ($events | all(.type != "_tool_permission_request")) and
  ($events | map(select(.type == "tool_result"))[0].sandbox_access == "session")
' <"$stream" >/dev/null || fail 'session-relative paths or the domain allowlist asked for approval'
SF_TEST_PROFILE=$grant_profile

# The core refuses malformed grant requests without asking.
for grant_input in '{"request_sandbox_access":true}' \
    '{"request_sandbox_access":"yes"}' \
    '{"request_sandbox_access":{"read":"/x","reason":"bad type"}}' \
    '{"request_sandbox_access":{"unrestricted":"true","reason":"bad type"}}' \
    '{"request_sandbox_access":{"read":["/x"]}}' \
    '{"request_sandbox_access":{"domains":["a b"],"reason":"bad host"}}' \
    '{"request_sandbox_access":{"read":["/x"],"unrestricted":true,"reason":"both"}}'; do
  session="$tmp/grant-invalid.jsonl"
  sf_test_session "$session"
  SF_TEST_PROVIDER_TOOL_CALL=1 SF_TEST_PROVIDER_TOOL_EXTRA=$grant_input \
    sf_test_run grant "$session" >"$stream" || fail 'invalid grant failed the turn'
  jq -eRn '[inputs | fromjson] as $events |
    ($events | any(.type == "_tool_permission_request") | not) and
    ($events | map(select(.type == "tool_result"))[0] |
      .exit_code == 126 and (.model_content[0].text | startswith("request_sandbox_access")) and
      (has("sandbox_access") | not))
  ' <"$stream" >/dev/null || fail "invalid grant was not refused: $grant_input"
done

# Empty access values run normally without requesting permission.
for grant_input in '{}' 'null' 'false' '""' \
    '{"read":[],"write":[],"domains":[],"unrestricted":false,"reason":"not needed"}' \
    '{"reason":"not needed"}'; do
  session="$tmp/access-empty.jsonl"
  sf_test_session "$session"
  SF_TEST_PROVIDER_TOOL_CALL=1 \
    SF_TEST_PROVIDER_TOOL_EXTRA="{\"request_sandbox_access\":$grant_input}" \
    SF_TEST_PROVIDER_TOOL_COMMAND='print -rn -- ordinary' \
    sf_test_run empty "$session" >"$stream" || fail 'empty access request failed the turn'
  jq -eRn '[inputs | fromjson] as $events |
    ($events | all(.type != "_tool_permission_request")) and
    ($events | map(select(.type == "tool_result"))[0] |
      .exit_code == 0 and (has("sandbox_access") | not) and
      .model_content[0].text == "ordinary\nexit 0")
  ' <"$stream" >/dev/null || fail "empty access requested permission: $grant_input"
done

# A sandboxed tool starts clean apart from its declared names.
sf_test_shell_tool '.environment=["DECLARED"]'
session="$tmp/sandbox-env.jsonl"
sf_test_session "$session"
SF_TEST_PROVIDER_TOOL_CALL=1 SF_TEST_PROVIDER_TOOL_COMMAND=$env_command \
  sf_test_run sandbox "$session" >"$stream" || fail 'sandboxed environment turn failed'
jq -eRn --arg share "$SF_SHARE" '[inputs | fromjson | select(.type == "tool_result")][0].model_content[0].text ==
  ("declared-file unset unset " + $share + "\nexit 0")' <"$stream" >/dev/null ||
  fail 'sandboxed tool saw values beyond its declared names'
for manifest in '.environment=[]' 'del(.environment)'; do
  sf_test_shell_tool "$manifest"
  sf_test_session "$session"
  SF_TEST_PROVIDER_TOOL_CALL=1 SF_TEST_PROVIDER_TOOL_COMMAND=$env_command \
    sf_test_run sandbox "$session" >"$stream" || fail 'empty sandbox environment turn failed'
  jq -eRn --arg share "$SF_SHARE" '[inputs | fromjson | select(.type == "tool_result")][0].model_content[0].text ==
    ("unset unset unset " + $share + "\nexit 0")' <"$stream" >/dev/null ||
    fail 'a sandboxed tool without declarations received .env credentials'
done
