#!/usr/bin/env zsh

source "${0:A:h:h:h}/_helpers.zsh"
sf_test_source lib/session.zsh
sf_test_tmp sandbox-component
sf_test_frozen_profile

typeset backend="$tmp/backend" session="$tmp/session.jsonl" stream="$tmp/stream"
typeset host_cwd="$tmp/project" marker="$tmp/unprotected" baseline
mkdir "$backend" "$host_cwd"
print -r -- '{"capabilities":["read","write","execute","deny_read","deny_write","pty"]}' >"$backend/manifest.json"
cat >"$backend/start" <<'SH'
#!/bin/sh
set -eu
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
printf 'run\n' >>"${0%/*}/trace"
test "$PWD" = "$1"
jq -en --argjson spec "$2" --rawfile host "$1/host-cwd" '
  $spec.cwd == ($host | rtrimstr("\n")) and
  ($spec.executable | endswith("/tools/shell/run")) and
  ($spec.rules | .write == ["."] and .pty and
    (.deny_read | index("**/.env.*") != null))
' >/dev/null
jq -e '(.command | startswith("touch ")) and (has("request_sandbox_access") | not)' >/dev/null
printf 'sandboxed result'
SH
cat >"$backend/end" <<'SH'
#!/bin/sh
set -eu
test "$(cat "$1/host-cwd")" = "$2"
printf 'end\n' >>"${0%/*}/trace"
printf '%s' "$1" >"${0%/*}/state-path"
SH
chmod +x "$backend"/{start,run,end}

SF_TEST_PROFILE=$(jq -c --arg component "$backend" '.sandbox |= (.enabled=true | .component=$component)' <<<"$SF_TEST_PROFILE")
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
  jq -es --arg reason "$1" '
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

# A configured component that disappears does not prevent transcript loading,
# but the core refuses sandboxed calls rather than running the tool directly.
SF_TEST_PROFILE=$(jq -c --arg component "$tmp/missing" '.sandbox.component=$component' <<<"$baseline")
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
SF_TEST_PROFILE=$(jq -c --arg component "$broken" '.sandbox.component=$component' <<<"$baseline")
new_session
run_turn
jq -es '
  any(.[]; .type == "tool_result" and .exit_code != 0 and
    (.model_content[0].text | contains("broken/run")))
' "$stream" >/dev/null || fail 'sandbox launch error was not reported'

# Unsupported profile rules and requests are refused before starting the
# sandbox, prompting for approval, or changing the session grants.
: >"$backend/trace"
SF_TEST_PROFILE=$(jq -c '.sandbox.tools.shell={domains:["example.com"]}' <<<"$baseline")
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
