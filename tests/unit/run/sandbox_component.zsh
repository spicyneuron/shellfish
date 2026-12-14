#!/usr/bin/env zsh

source "${0:A:h:h:h}/_helpers.zsh"
sf_test_source lib/session.zsh
sf_test_tmp sandbox-component
sf_test_frozen_profile

typeset backend="$tmp/backend" session="$tmp/session.jsonl" stream="$tmp/stream"
typeset host_cwd="$tmp/project" marker="$tmp/unprotected" baseline
mkdir "$backend" "$host_cwd"
print -r -- '{"capabilities":["read","write","execute","deny_read","deny_write","pty"],
  "config":{"options":{"keep":true,"modes":["default"]}}}' >"$backend/manifest.json"
cat >"$backend/start" <<'SH'
#!/bin/sh
set -eu
jq -e '. == {options:{keep:true,modes:["profile"]}}' <<EOF >/dev/null
$SHELLFISH_CONFIG
EOF
printf 'start\n' >>"${0%/*}/trace"
printf '%s\n' "$2" >"$1/host-cwd"
if [ -f "${0%/*}/fail-start" ]; then
  echo 'fixture startup denied' >&2
  exit 2
fi
SH
cat >"$backend/run" <<'SH'
#!/bin/sh
set -eu
jq -e '. == {options:{keep:true,modes:["profile"]}}' <<EOF >/dev/null
$SHELLFISH_CONFIG
EOF
printf 'run\n' >>"${0%/*}/trace"
test "$PWD" = "$1"
jq -en --argjson spec "$2" --rawfile host "$1/host-cwd" '
  $spec.cwd == ($host | rtrimstr("\n")) and
  ($spec.executable | endswith("/tools/shell/run")) and
  $spec.config == {tool_only:true} and
  ($spec.rules | .write == ["."] and .pty and
    (.deny_read | index("**/.env.*") != null))
' >/dev/null
jq -e '(.command | startswith("touch ")) and (has("request_sandbox_access") | not)' >/dev/null
if [ -f "${0%/*}/cancel-session" ]; then
  touch "${0%/*}/run-active"
  sleep 30
fi
printf 'sandboxed result'
SH
cat >"$backend/end" <<'SH'
#!/bin/sh
set -eu
jq -e '. == {options:{keep:true,modes:["profile"]}}' <<EOF >/dev/null
$SHELLFISH_CONFIG
EOF
test "$(cat "$1/host-cwd")" = "$2"
if [ -f "${0%/*}/cancel-session" ]; then
  tail -n 1 "$(cat "${0%/*}/cancel-session")" >"${0%/*}/at-end.json"
fi
printf 'end\n' >>"${0%/*}/trace"
printf '%s' "$1" >"${0%/*}/state-path"
SH
chmod +x "$backend"/{start,run,end}

SF_TEST_PROFILE=$(jq -c --arg component "$backend" ' .sandbox=$component |
  .config.backend.options.modes=["profile"] | .config.shell.tool_only=true' <<<"$SF_TEST_PROFILE")
baseline=$SF_TEST_PROFILE
new_session() {
  ( builtin cd -- "$host_cwd"; sf_test_session "$session" )
}
run_turn() {
  SF_TEST_PROVIDER_TOOL_CALL=1 SF_TEST_PROVIDER_TOOL_COMMAND="touch ${(q)marker}" \
    sf_test_run sandbox "$session" >"$stream"
  [[ ! -e $marker ]] || fail 'sandboxed tool ran directly on the host'
}
assert_refused() {
  jq -es --rawfile reason <(print -rn -- "$1") '
    all(.[]; .type != "_tool_permission_request" and .type != "state_update") and
    ([.[] | select(.type == "tool_result")] | length > 0 and
      all(.[]; .exit_code == 126 and (.model_content[0].text | contains($reason))))
  ' "$stream" >/dev/null || fail "sandbox call was not refused: $1"
}

# The component owns execution, and calls in a turn share one lifecycle.
new_session
SF_TEST_PROVIDER_TOOL_COUNT=2 run_turn
assert_equal $'start\nrun\nrun\nend' "$(<"$backend/trace")"
[[ ! -e $(<"$backend/state-path") ]] || fail 'sandbox state survived cleanup'
jq -es '
  [.[] | select(.type == "tool_result") | [.exit_code,.model_content[0].text]] ==
    [[0,"sandboxed result"],[0,"sandboxed result"]]
' "$stream" >/dev/null || fail 'sandbox component did not own execution'
assert_canonical_session "$session"

# Reject an unsupported addition, but let users clear one already saved.
SF_TEST_PROFILE=$(jq -c '.commands=["@commands/sandbox"]' <<<"$baseline")
new_session
"$ROOT/bin/shellfish" command "$session" sandbox shell +domain example.invalid |
  jq -es 'map([.type,.user_text]) == [["_notice","sandbox component cannot enforce: domains\n"]]' >/dev/null
assert_equal 1 "$(wc -l <"$session" | tr -d ' ')"
run_turn
jq -es 'any(.[]; .type == "tool_result" and .exit_code == 0)' "$stream" >/dev/null
sf_session_append "$session" '{"type":"state_update","name":"sandbox/shell","value":{"read":[],"write":[],"domains":["example.invalid"]}}'
"$ROOT/bin/shellfish" command "$session" sandbox shell -domain example.invalid |
  jq -es 'any(.[]; .type == "state_update" and .name == "sandbox/shell" and .value == null)' >/dev/null

# A configured component that disappears does not prevent transcript loading,
# but the core refuses sandboxed calls rather than running the tool directly.
SF_TEST_PROFILE=$(jq -c --arg component "$tmp/missing" '.sandbox=$component' <<<"$baseline")
new_session
run_turn
assert_refused 'sandbox component has no executable run'

# An executable whose interpreter is missing still fails closed and reports
# the launch error to the model.
typeset broken="$tmp/broken"
mkdir "$broken"
cp "$backend/manifest.json" "$broken/"
print -r -- "#!$tmp/missing-interpreter" >"$broken/run"
chmod +x "$broken/run"
SF_TEST_PROFILE=$(jq -c --arg component "$broken" '.sandbox=$component' <<<"$baseline")
new_session
run_turn
jq -es '
  any(.[]; .type == "tool_result" and .exit_code != 0 and
    (.model_content[0].text | contains("broken/run")))
' "$stream" >/dev/null || fail 'sandbox launch error was not reported'

# Unsupported profile rules and requests are refused before starting the
# sandbox, prompting for approval, or changing the session grants.
: >"$backend/trace"
SF_TEST_PROFILE=$(jq -c '.config.shell.sandbox.access={domains:["example.com"]}' <<<"$baseline")
new_session
run_turn
assert_refused 'sandbox component cannot enforce: domains'
SF_TEST_PROFILE=$baseline
new_session
SF_TEST_PROVIDER_TOOL_EXTRA='{"request_sandbox_access":{"domains":["example.com"],"reason":"fixture"}}' run_turn
assert_refused 'sandbox component cannot enforce: domains'
[[ ! -s $backend/trace ]] || fail 'sandbox started for refused access'

# A partial start still gets teardown and does not retry for later calls.
touch "$backend/fail-start"
new_session
SF_TEST_PROVIDER_TOOL_COUNT=2 run_turn
assert_refused 'fixture startup denied'
assert_equal $'start\nend' "$(<"$backend/trace")"
[[ ! -e $(<"$backend/state-path") ]] || fail 'failed sandbox state survived cleanup'

# Cancellation is recorded before teardown can block or fail.
rm -f -- "$backend/fail-start"
: >"$backend/trace"
print -r -- "$session" >"$backend/cancel-session"
new_session
jq -cn '{type:"user",content:[{type:"text",text:"cancel"}]}' |
  SF_TEST_PROVIDER_TOOL_CALL=1 SF_TEST_PROVIDER_TOOL_COUNT=2 \
  SF_TEST_PROVIDER_TOOL_COMMAND="touch ${(q)marker}" \
  "$ROOT/bin/shellfish" run --jsonl --session "$session" >"$stream" &
integer worker=$! code=0
sf_test_wait test -e "$backend/run-active" || fail 'sandbox call did not reach the cancellation point'
kill -TERM "$worker" || fail 'sandboxed turn ended before cancellation'
wait "$worker" || code=$?
assert_equal 143 "$code"
assert_equal $'start\nrun\nend' "$(<"$backend/trace")"
jq -e '. == {type:"error",user_text:"Turn interrupted."}' "$backend/at-end.json" >/dev/null ||
  fail 'sandbox teardown ran before cancellation was durable'
jq -es '
  [.[] | select(.type == "tool_result") | [.id,.model_content[0].text]] ==
    [["call_1","tool call interrupted"],["call_2","tool call cancelled"]]
' "$stream" >/dev/null || fail 'sandbox cancellation did not settle the pending calls'
[[ ! -e $(<"$backend/state-path") && ! -e $marker ]] || fail 'cancelled call was not cleaned up'
assert_canonical_session "$session"
