#!/usr/bin/env zsh

source "${0:A:h:h:h}/_helpers.zsh"
sf_test_tmp run-create-command
sf_test_config
typeset system="$SF_TEST_CONFIG/system"
mkdir -p "$tmp/home/work" "$system"
print -r -- 'initial system' >"$system/source.md"
export HOME="${tmp:A}/home"

sf_test_model default "{
  \"provider\": \"$ROOT/tests/fixtures/provider\",
  \"request\": {\"model\": \"test-model\"}
}"
sf_test_profile default '{"system": ["source.md"]}'

typeset entry="$ROOT/bin/shellfish"
typeset created reused explicit lock_fd=''
zmodload zsh/system || fail 'cannot load session locking'

# Create a complete idle session.
created="$tmp/created.jsonl"
zsh -f "$entry" run --jsonl --session-create --session-out "$created" \
  >/dev/null || fail 'create failed'
[[ -f $created && $created == /* ]] || fail 'run did not create the session'
jq -es 'length == 1 and .[0].type == "session" and
  .[0].profile.system == [{text:"initial system"}]' \
  "$created" >/dev/null || fail 'create did not write the initial session header'

# Select an explicit destination.
explicit="$tmp/explicit.jsonl"
zsh -f "$entry" run --session-create --session-out "$explicit" ||
  fail 'run ignored --session-out'
jq -es 'length == 1' "$explicit" >/dev/null || fail 'create did not populate --session-out'

# The bundled profile runs tools as the user and offers no access request.
typeset starter="$tmp/starter.jsonl" marker="$tmp/host-marker"
(builtin cd -- "$HOME/work" &&
  "$entry" run --jsonl --session-create --session-out "$starter" -p @profiles/default.jsonc) >/dev/null
SF_TEST_PROVIDER_TOOL_CALL=1 SF_TEST_PROVIDER_TOOL_COMMAND="touch ${(q)marker}" \
  SF_TEST_PROVIDER_REQUEST="$tmp/starter-request.json" sf_test_run 'create marker' "$starter" >/dev/null
[[ -f $marker ]] || fail 'starter tool did not write outside the session directory'
jq -e '(.system | contains("request_sandbox_access") | not) and
  (.tools | any(.name == "shell") and
    all(.[]; .input_schema.properties | has("request_sandbox_access") | not))' \
  "$tmp/starter-request.json" >/dev/null || fail 'starter provider request advertised sandbox access'

# The readonly profile must not run its shell without write enforcement.
typeset readonly_session="$tmp/readonly.jsonl" readonly_marker="$HOME/work/readonly-marker"
cp "$ROOT/share/template/system/readonly.md" "$system/readonly.md"
(builtin cd -- "$HOME/work" &&
  "$entry" run --jsonl --session-create --session-out "$readonly_session" -p @template/profiles/readonly.jsonc) >/dev/null
SF_TEST_PROVIDER_TOOL_CALL=1 SF_TEST_PROVIDER_TOOL_NAME=shell_readonly \
  SF_TEST_PROVIDER_TOOL_COMMAND="touch ${(q)readonly_marker}" \
  sf_test_run 'create marker' "$readonly_session" >/dev/null
[[ ! -e $readonly_marker ]] || fail 'readonly shell ran without a sandbox'
jq -es '[.[] | select(.type == "tool_result") | [.exit_code,.model_content[0].text]] ==
  [[126,"tool requires a sandbox: shell_readonly (no sandbox configured)"]]' \
  "$readonly_session" >/dev/null || fail 'readonly shell did not explain why it was refused'

# Freeze forwarded sandbox grants.
typeset granted="$tmp/granted.jsonl"
zsh -f "$entry" run --session-create --session-out "$granted" \
  -t shell --sandbox fence -p "{\"config\":{\"shell\":{\"sandbox\":{\"access\":{\"read\":[\"${system:A}\"],\"write\":[\"~/work\"]}}}}}" >/dev/null || \
  fail 'create rejected forwarded sandbox grants'
jq -e --arg read "${system:A}" '
  select(.type == "session") |
  (.profile.config.shell.sandbox.access.read | index($read)) != null and
  (.profile.config.shell.sandbox.access.write | index("~/work")) != null
' "$granted" >/dev/null || fail 'create did not store forwarded sandbox grants'

# Grants for a tool that never runs sandboxed fail creation.
typeset unsandboxed="$tmp/unsandboxed.jsonl" unsandboxed_error="$tmp/unsandboxed.err"
if zsh -f "$entry" run --session-create --session-out "$unsandboxed" \
    -t subagent -p '{"config":{"subagent":{"sandbox":{"access":{"read":["/x"]}}}}}' 2>"$unsandboxed_error"; then
  fail 'create accepted grants for an unsandboxed tool'
fi
grep -q 'sandbox access overrides require a sandboxable tool: subagent' "$unsandboxed_error" ||
  fail 'create did not name the unsandboxed tool'
[[ ! -e $unsandboxed ]] || fail 'unsandboxed grants left a transcript'

# Derived sessions reuse the frozen profile, system text included.
print -r -- 'changed configured system' >"$system/source.md"
print -r -- '{"type":"user","content":[{"type":"text","text":"old"}]}' \
  >>"$created"
reused="$tmp/reused.jsonl"
zsh -f "$entry" run --session-create --session-from "$created" --session-out "$reused" ||
  fail 'sourced create failed'
jq -e -s --slurpfile source "$created" '
  length == 1 and .[0].profile.system == [{text:"initial system"}] and
  (.[0] | has("parent") | not) and
  (.[0] | del(.created,.parent)) == ($source[0] | del(.created))
' "$reused" >/dev/null || fail 'create did not reuse the stored profile'

# Reject a missing source.
zsh -f "$entry" run --session-create --session-from "$tmp/absent.jsonl" >/dev/null 2>&1 &&
  fail 'create accepted a missing source'

# Preserve occupied destinations.
zsh -f "$entry" run --session-create --session-out "$explicit" >/dev/null 2>&1 &&
  fail 'create overwrote an existing session'

# Creation must own the lock before publishing its header.
typeset locked="$tmp/locked.jsonl" lock_error="$tmp/lock-error"
: >"$locked.lock"
zsystem flock -t 0 -f lock_fd "$locked.lock" || fail 'cannot hold creation lock'
if zsh -f "$entry" run --session-create --session-out "$locked" >/dev/null 2>"$lock_error"; then
  fail 'creation ignored an active session lock'
fi
grep -q 'session turn already active' "$lock_error" || fail 'creation reported the wrong lock failure'
[[ ! -e $locked ]] || fail 'creation published a header without owning the lock'
zsystem flock -u "$lock_fd"

# Reject overrides for stored sessions.
zsh -f "$entry" run --session-create --session-from "$created" --model test >/dev/null 2>&1 &&
  fail 'create accepted a profile override with --session-from'

# Retain the valid prefix when a startup hook fails.
typeset hook="$tmp/failing-hook"
sf_test_hook "$hook" '{"on":"session_start"}' <<'ZSH'
#!/usr/bin/env zsh
[[ $# == 0 && -z ${SHELLFISH_TURN_STATE-} ]] || exit 2
print -u2 -r -- 'startup detail'
exit 9
ZSH
sf_test_profile hook \
  "{\"system\": [\"source.md\"], \"hooks\": [\"$hook\"]}"
typeset failed="$tmp/failed.jsonl" hook_error="$tmp/hook-error"
zsh -f "$entry" run --session-create --session-out "$failed" \
  -p hook >/dev/null 2>"$hook_error" &&
  fail 'a failing session_start script created a session'
[[ $(<"$hook_error") == *"session_start hook failed with status 9: ${hook:A}: startup detail"* ]] ||
  fail 'create hid the session_start failure'
[[ -f $failed ]] || fail 'create removed the failed startup transcript'
jq -se 'map(.type) == ["session"]' \
  "$failed" >/dev/null || fail 'create did not retain the failed startup prefix'
zsystem flock -t 0 -f lock_fd "$failed.lock" || fail 'failed startup kept its lock'
zsystem flock -u "$lock_fd"

# Join static and executable system sources in profile order, running each once.
typeset joined="$tmp/joined.jsonl" forked actions="$tmp/prompt-fork.jsonl"
export PROMPT_RUNS="$tmp/prompt-runs"
printf 'first prompt\n\n\n' >"$system/first.md"
cat >"$system/z-first" <<'SH'
#!/bin/sh
echo first >>"$PROMPT_RUNS"
printf 'generated first\n\n'
SH
cat >"$system/a-second" <<'SH'
#!/bin/sh
[ "$(cat "$PROMPT_RUNS")" = first ] || exit 7
echo second >>"$PROMPT_RUNS"
printf 'generated second\n'
SH
chmod +x "$system/z-first" "$system/a-second"
sf_test_hook "$SF_TEST_CONFIG/hooks/group/report" \
  '{"on":"user_prompt_submit","config":{"settings":{"keep":true,"list":["default"]}}}' <<'SH'
#!/bin/sh
printf '%s' "$SHELLFISH_CONFIG"
SH
sf_test_hook "$SF_TEST_CONFIG/commands/report" '{"description":"Print settings","config":{"value":"default"}}' <<'SH'
#!/bin/sh
printf '%s' "$SHELLFISH_CONFIG"
SH
sf_test_profile joined '{"system":["first.md","z-first","a-second","z-first"],
  "hooks":["group/report"],"commands":["report"],
  "config":{"group/report":{"settings":{"list":["profile"]}},"report":{"value":"profile"}}}'
zsh -f "$entry" run --session-create --session-out "$joined" -p joined --command fork \
  --config '{"group/report":{"settings":{"list":[]}},"report":{"value":"cli"}}' >/dev/null ||
  fail 'multi-component create failed'
typeset expected=$'first prompt\n\ngenerated first\n\ngenerated second'
jq -e --rawfile text <(print -rn -- "$expected") '.profile.system == [{text:$text}]' "$joined" >/dev/null ||
  fail 'create did not freeze the generated system text in order'
sf_test_profile joined '{"config":{"group/report":{"settings":{"list":["changed"]}},"report":{"value":"changed"}}}'
forked=$joined
for generation in 1 2; do
  SF_TEST_PROVIDER_REQUEST="$tmp/prompt-request" sf_test_run hello "$forked" >/dev/null ||
    fail 'resuming a session with a generated prompt failed'
  jq -e --rawfile text <(print -rn -- "$expected") '.system == $text' "$tmp/prompt-request" >/dev/null ||
    fail 'provider did not receive the frozen system text'
  jq -es 'any(.[]; .type == "hook_result" and
    (.model_content[0].text | contains("{\"settings\":{\"keep\":true,\"list\":[]}}")))' "$forked" >/dev/null ||
    fail 'hook did not receive frozen overrides merged with manifest defaults'
  "$entry" command "$forked" report | jq -e '.type == "command_context" and
    .model_content[0].text == "{\"value\":\"cli\"}"' >/dev/null ||
    fail 'command did not receive its own frozen config'
  "$entry" command "$forked" fork >"$actions" || fail 'could not fork the session'
  forked=$(jq -er 'select(.type == "_session_switch") | .path' "$actions") ||
    fail 'fork did not return a session'
done
jq -se --rawfile text <(print -rn -- "$expected") '.[0].profile.system == [{text:$text}]' "$forked" >/dev/null ||
  fail 'the second fork did not inherit the frozen system text'
[[ $(<"$PROMPT_RUNS") == $'first\nsecond' ]] || fail 'resume or fork reran a prompt source'

# Failure after writing stdout does not leave a partial session.
typeset bad_prompt="$tmp/bad-prompt" bad_session="$tmp/bad-prompt.jsonl" bad_error="$tmp/bad-prompt.err"
cat >"$bad_prompt" <<'SH'
#!/bin/sh
echo partial
exit 9
SH
chmod +x "$bad_prompt"
if zsh -f "$entry" run --session-create --session-out "$bad_session" \
    --system "$bad_prompt" > /dev/null 2>"$bad_error"; then
  fail 'a failing system prompt source created a session'
fi
[[ ! -e $bad_session && $(<"$bad_error") == *"status 9: $bad_prompt"* ]] ||
  fail 'failing system prompt left a transcript or did not identify the source'

# System options append after the profile's prompts, in order.
typeset override="$tmp/override.jsonl" override_file="$tmp/override.md" derived
printf 'file prompt\n' >"$override_file"
zsh -f "$entry" run --session-create --session-out "$override" \
  --system '{"text":"inline\nprompt\n\n"}' --system "$override_file" \
  --system '{"text":"last prompt"}' >/dev/null || fail 'create rejected system options'
jq -se '
  .[0].profile.system == [{
    text:"changed configured system\n\ninline\nprompt\n\nfile prompt\n\nlast prompt"}]
' "$override" >/dev/null || fail 'create did not materialize ordered system options'
printf 'updated file prompt\n' >"$override_file"
derived="$tmp/derived.jsonl"
zsh -f "$entry" run --session-create --session-from "$override" --session-out "$derived" || \
  fail 'create did not reuse the stored system text'
jq -se --slurpfile source "$override" '.[0].profile == $source[0].profile' \
  "$derived" >/dev/null || fail 'derived create reread the system files'
zsh -f "$entry" run --session-create --session-from "$override" \
  --system '{"text":"extra"}' >/dev/null 2>&1 &&
  fail 'derived create accepted a system option'

# Empty prompts leave no system text.
typeset empty_file="$tmp/empty.md" empty_session="$tmp/empty.jsonl"
printf '\n\n' >"$empty_file"
sf_test_profile empty "{\"system\": [{\"text\": \"\"}, \"$empty_file\"]}"
zsh -f "$entry" run --session-create --session-out "$empty_session" -p empty ||
  fail 'empty system prompts failed'
jq -se '.[0].profile.system == []' "$empty_session" >/dev/null ||
  fail 'empty prompts left system text'

# Reject unreadable system components.
typeset missing="$tmp/missing.jsonl"
sf_test_profile missing-system "{\"system\": [\"$tmp/absent.md\"]}"
zsh -f "$entry" run --session-create --session-out "$missing" -p missing-system >/dev/null 2>&1 &&
  fail 'a missing system component created a session'
[[ ! -e $missing ]] || fail 'create left a transcript for a missing component'
zsh -f "$entry" run --session-create --session-out "$missing" \
  --system "$tmp/absent.md" >/dev/null 2>&1 &&
  fail 'create accepted a missing system option file'
[[ ! -e $missing ]] || fail 'missing system option left a transcript'

# Reject system input that cannot survive shell transport intact.
typeset binary="$tmp/binary.jsonl" binary_file="$tmp/binary.md"
printf 'before\0after\n' >"$binary_file"
zsh -f "$entry" run --session-create --session-out "$binary" \
  --system "$binary_file" >/dev/null 2>&1 &&
  fail 'create accepted system content containing NUL bytes'
[[ ! -e $binary ]] || fail 'binary system input left a transcript'

# A failed later startup retains and streams the completed prefix.
typeset events="$tmp/events.jsonl" first="$tmp/first-hook"
sf_test_hook "$first" \
  '{"on":"session_start","user_text":"${output.stderr}"}' <<'ZSH'
#!/usr/bin/env zsh
[[ -f $SHELLFISH_SESSION ]] || exit 2
jq -se 'map(.type) == ["_session_load","session"]' \
  "$SF_TEST_EVENTS" >/dev/null || exit 3
print -r -u3 -- '{"state_update":[{"name":"startup/stream","value":true}]}'
print -rn -- 'startup context'
print -rn -u2 -- 'startup display'
ZSH
sf_test_profile stream \
  "{\"system\": [\"source.md\"], \"hooks\": [\"$first\", \"$hook\"]}"
failed="$tmp/later-failed.jsonl"
SF_TEST_EVENTS="$events" zsh -f "$entry" run --jsonl --session-create \
  --session-out "$failed" -p stream >"$events" 2>"$hook_error" &&
  fail 'a later startup failure succeeded'
[[ -f $failed && $(<"$hook_error") == *'session_start hook failed with status 9:'* ]] ||
  fail 'failed startup did not retain its session and diagnostic'
jq -se '
  map(.type) == ["_session_load","session","state_update","hook_result"] and
  .[-1].user_text == "startup display" and .[-1].model_content[0].text == "<context script=\"first-hook\">\nstartup context\n</context>"
' "$events" >/dev/null || fail 'a failed creation lost its durable prefix'
jq -se 'map(.type) == ["session","state_update","hook_result"]' \
  "$failed" >/dev/null || fail 'a failed creation lost its durable prefix'

# Cancel running startup scripts.
typeset slow="$tmp/slow-hook" cancelled="$tmp/cancelled.jsonl"
export SLOW_MARKER="$tmp/slow-active" SLOW_RELEASE="$tmp/slow-release"
export SLOW_EXIT_MARKER="$tmp/slow-exit"
sf_test_hook "$slow" '{"on":"session_start"}' <<'ZSH'
#!/usr/bin/env zsh
: >"$SLOW_MARKER"
# Release detects scripts that survive cancellation.
while [[ ! -e $SLOW_RELEASE ]]; do
  sleep 0.05
done
: >"$SLOW_EXIT_MARKER"
print -rn -- 'startup context'
ZSH
sf_test_profile slow \
  "{\"system\": [\"source.md\"], \"hooks\": [\"$slow\"]}"
zsh -f "$entry" run --jsonl --session-create -p slow --session-out "$cancelled" \
  >"$events" 2>"$hook_error" &
integer create_pid=$! cancel_status=0 waited=0
sf_test_wait test -e "$SLOW_MARKER" || fail 'session_start hook script did not start'
kill -USR1 "$create_pid"
wait "$create_pid" || cancel_status=$?
(( cancel_status == 130 )) || fail 'cancelled creation did not report cancellation'
[[ -f $cancelled ]] || fail 'cancelled creation removed its transcript'
: >"$SLOW_RELEASE"
sleep 0.3
[[ ! -e $SLOW_EXIT_MARKER ]] || fail 'cancelled session_start hook script ran to completion'
jq -se 'map(.type) == ["_session_load","session"]' \
  "$events" >/dev/null || fail 'cancelled creation lost its durable prefix'
jq -se 'map(.type) == ["session"]' "$cancelled" >/dev/null ||
  fail 'cancelled creation lost its transcript prefix'
[[ -s $hook_error ]] || fail 'cancelled creation omitted stderr diagnostic'
zsystem flock -t 0 -f lock_fd "$cancelled.lock" || fail 'cancelled startup kept its lock'
zsystem flock -u "$lock_fd"

# No creation mode admits another turn until startup has completed.
typeset startup_mode startup_session startup_request
typeset -a startup_args
for startup_mode in create foreground background; do
  rm -f -- "$SLOW_MARKER" "$SLOW_RELEASE" "$SLOW_EXIT_MARKER"
  startup_session="$tmp/startup-$startup_mode.jsonl"
  startup_request="$tmp/startup-$startup_mode.request"
  case $startup_mode in
    create) startup_args=( --session-create ) ;;
    foreground) startup_args=( 'startup answer' ) ;;
    background) startup_args=( --background 'startup answer' ) ;;
  esac
  SF_TEST_PROVIDER_REQUEST="$startup_request" \
    zsh -f "$entry" run --session-out "$startup_session" -p slow "${startup_args[@]}" \
    </dev/null >"$events" 2>"$hook_error" &
  create_pid=$!
  sf_test_wait test -e "$SLOW_MARKER" || fail "$startup_mode startup did not start"
  if zsh -f "$entry" run --session "$startup_session" competing \
      </dev/null >/dev/null 2>"$lock_error"; then
    fail "$startup_mode startup admitted a competing turn"
  fi
  grep -q 'session turn already active' "$lock_error" ||
    fail "$startup_mode startup reported the wrong lock failure"
  jq -se 'map(.type) == ["session"]' "$startup_session" >/dev/null ||
    fail "$startup_mode startup allowed another turn to append"
  : >"$SLOW_RELEASE"
  wait "$create_pid" || fail "$startup_mode startup failed"
  if [[ $startup_mode == create ]]; then
    SF_TEST_PROVIDER_REQUEST="$startup_request" \
      zsh -f "$entry" run --session "$startup_session" 'startup answer' \
      </dev/null >/dev/null || fail 'turn after creation failed'
  fi
  waited=0
  until zsystem flock -t 0 -f lock_fd "$startup_session.lock" 2>/dev/null; do
    (( waited++ < 100 )) || fail "$startup_mode turn kept its lock"
    sleep 0.1
  done
  zsystem flock -u "$lock_fd"
  jq -se 'map(.type) == ["session","hook_result","user","assistant"]' \
    "$startup_session" >/dev/null || fail "$startup_mode startup records were out of order"
  jq -e '.messages[0].content[0].text | contains("startup context")' \
    "$startup_request" >/dev/null || fail "$startup_mode inference missed startup context"
done

# Moving a home preserves its frozen home-relative references.
typeset old_home="$tmp/original-home" new_home="$tmp/moved-home"
typeset old_project="$old_home/project" new_project="$new_home/project"
mkdir -p "$old_project" "$old_home/.shellfish/profiles" "$old_home/.shellfish/models"
print -r -- 'original prompt' >"$old_project/prompt.md"
sf_test_hook "$old_project/hook" '{"on":"user_prompt_submit"}' <<'ZSH'
#!/usr/bin/env zsh
pwd -P >"$PWD/hook-cwd"
ZSH
cp "$SF_TEST_CONFIG/models/default.jsonc" "$old_home/.shellfish/models/default.jsonc"
cat >"$old_home/.shellfish/profiles/default.jsonc" <<EOF
{
  "system": ["$old_project/prompt.md"],
  "hooks": ["$old_project/hook"]
}
EOF
(
  builtin cd -- "$old_project"
  HOME="$old_home" SHELLFISH_DIR="$old_home/.shellfish" zsh -f "$entry" run \
    --session-create --session-out "$PWD/session.jsonl"
) || fail 'portable session creation failed'
jq -e 'select(.type == "session") |
  .cwd == "~/project" and .profile.system == [{text:"original prompt"}] and
  .profile.hooks == ["~/project/hook"]
' "$old_project/session.jsonl" >/dev/null || fail 'session did not store portable paths'
mv -- "$old_home" "$new_home"
(
  builtin cd -- "$new_project"
  HOME="$new_home" SHELLFISH_DIR="$new_home/.shellfish" zsh -f "$entry" run \
    --session "$PWD/session.jsonl" 'plain answer' >"$tmp/relocated-answer"
) || fail 'relocated session turn failed'
assert_equal 'plain answer' "$(<"$tmp/relocated-answer")"
assert_equal "${new_project:A}" "$(<"$new_project/hook-cwd")" \
  'relocated hook ran outside the project'
print -r -- ok
