#!/usr/bin/env zsh

source "${0:A:h:h:h}/_helpers.zsh"
sf_test_tmp command
sf_test_frozen_profile

typeset entry="$ROOT/bin/shellfish" session="$tmp/source.jsonl" child
SF_TEST_PROFILE=$(jq -c '.commands=["@commands/fork","@commands/rewind","@commands/user_shell",
  "@commands/copy","@commands/sandbox","@commands/new"] | .tools=["@tools/shell"]' <<<"$SF_TEST_PROFILE")
sf_test_session "$session"
sf_test_run 'First' "$session" >/dev/null
sf_test_run $'Next\nline\n' "$session" >/dev/null
cp "$session" "$tmp/before"

child=$("$entry" command "$session" fork 4 | jq -er 'select(.type == "_session_switch") | .path')
head -n 1 "$child" | jq -e 'has("parent") | not' >/dev/null
head -n 4 "$session" | tail -n +2 >"$tmp/expected"
tail -n +2 "$child" | cmp -s "$tmp/expected" - || fail 'fork changed the copied records'

"$entry" command "$session" rewind 4 >"$tmp/rewind"
jq -e '.type == "_session_switch" and .draft == "Next\nline\n"' "$tmp/rewind" >/dev/null
child=$(jq -r .path "$tmp/rewind")
head -n 1 "$child" | jq -e --arg parent "$session" '.parent == {path:$parent,line:3}' >/dev/null
head -n 3 "$session" | tail -n +2 >"$tmp/expected"
tail -n +2 "$child" | cmp -s "$tmp/expected" - || fail 'rewind changed the copied records'
cmp -s "$session" "$tmp/before" || fail 'history command mutated the source'
"$entry" command "$session" rewind 3 | jq -e '.type == "_notice"' >/dev/null

# Independent forks and /new do not supersede the source in discovery.
sf_test_source libexec/resume/discovery.zsh
sf_session_directory
typeset picker_dir=$REPLY picker_source="$REPLY/source.jsonl"
mkdir -p "$picker_dir"
cp "$session" "$picker_source"
typeset forked fresh
forked=$("$entry" command "$picker_source" fork | jq -er '.path')
fresh=$("$entry" command "$picker_source" new | jq -er '.path')
[[ ${fresh:t} =~ '^[0-9]{8}T[0-9]{6}Z-[0-9]+-[0-9]+\.jsonl$' ]] ||
  fail "new session name does not contain a PID: $fresh"
sf_resume_find
for candidate in "$picker_source" "$forked" "$fresh"; do
  (( ${SF_RESUME_MATCHES[(Ie)$candidate]} )) || fail "independent session missing from picker: $candidate"
done
"$entry" command "$picker_source" rewind 4 >/dev/null
sf_resume_find
(( ! ${SF_RESUME_MATCHES[(Ie)$picker_source]} )) || fail 'superseded session stayed in picker'

mkdir "$tmp/bin"
cat >"$tmp/bin/pbcopy" <<'SH'
#!/bin/sh
cat >"$CLIPBOARD"
SH
chmod +x "$tmp/bin/pbcopy"
PATH="$tmp/bin:$PATH" CLIPBOARD="$tmp/clipboard" "$entry" command "$session" copy 4 |
  jq -e '.type == "_notice" and .user_text == "Copied.\n"' >/dev/null
printf 'Next\nline\n' | cmp -s "$tmp/clipboard" - || fail 'copy did not use record numbers'

"$entry" command "$session" shell | jq -e '.user_text == "usage: /shell COMMAND"' >/dev/null
"$entry" command "$session" shell $'printf first\nprintf second' | jq -e '
  .type == "command_context" and (.model_content[0].text | endswith("firstsecond"))
' >/dev/null
typeset oversized="printf 'discard-me%8192s' X; printf OUT-TAIL; printf ERR-TAIL >&2; exit 23"
SHELLFISH_MAX_CAPTURE_KB=1 "$entry" command "$session" shell "$oversized" |
  jq -e --arg command "$oversized" '
    .type == "command_context" and (.model_content[0].text |
      split("\n") | .[0] == "The user ran this shell command:" and .[1] == ("$ " + $command) and
      .[2] == "[output truncated]" and (.[3] | endswith("XOUT-TAILERR-TAIL")) and
      (.[3] | contains("discard-me") | not) and .[4] == "(exit 23)") and
      (.model_content[0].text | utf8bytelength <= 1024)
  ' >/dev/null || fail 'oversized shell output lost its command, tail, or exit status'
SF_TEST_PROVIDER_REQUEST="$tmp/request" sf_test_run 'Follow up' "$session" >/dev/null
jq -e --arg command "$oversized" '.messages[-1].content[0].text |
  contains("firstsecond") and contains("The user ran this shell command:\n$ " + $command) and
  contains("[output truncated]\n") and contains("XOUT-TAILERR-TAIL\n(exit 23)") and endswith("Follow up")
' "$tmp/request" >/dev/null

typeset long_command="$oversized #$(printf '%1200s' X)"
SHELLFISH_MAX_CAPTURE_KB=1 "$entry" command "$session" shell "$long_command" |
  jq -e --arg command "$long_command" '
    (.user_text | startswith("**Shell** " + $command + "\n")) and
    (.model_content[0].text | contains("[command truncated]\n[output truncated]\n") and
      endswith("XOUT-TAILERR-TAIL\n(exit 23)") and utf8bytelength <= 1024)
  ' >/dev/null || fail 'an oversized shell command lost its display text or context tail'

# Each argument fits in argv, but joining them exceeds Linux's per-argument limit.
typeset echo_command="$tmp/echo-command" chunk
sf_test_hook "$echo_command" '{"description":"Echo","arguments":"TEXT","requires_arguments":true,"user_text":"${input}"}' <<'SH'
#!/bin/sh
cmp -s - "$EXPECTED_INPUT"
SH
SF_TEST_PROFILE=$(jq -c --arg command "$echo_command" '.commands += [$command]' <<<"$SF_TEST_PROFILE")
typeset large_session="$tmp/large-command.jsonl"
sf_test_session "$large_session"
chunk=$(jq -nr '"a" * 75000')
print -rn -- "$chunk "$'\n'"$chunk" >"$tmp/large-input"
EXPECTED_INPUT="$tmp/large-input" "$entry" command "$large_session" echo-command "$chunk" $'\n'"$chunk" |
  jq -ej 'select(.type == "_notice").user_text' | cmp -s - "$tmp/large-input" ||
  fail 'command arguments changed before execution or display'

# Run treats slash text like any other prompt.
sf_test_run /fork "$session" | jq -es 'any(.[]; .type == "user" and .content[0].text == "/fork")' >/dev/null
# A failed command must not publish its staged state updates.
typeset updater="$tmp/update"
sf_test_hook "$updater" '{"description":"Write state"}' <<'ZSH'
#!/usr/bin/env zsh
print -r -u3 -- '{"state_update":[{"name":"test/first","value":1}]}'
print -r -u3 -- '{"state_update":[{"name":"test/second","value":2}]}'
exit 1
ZSH
SF_TEST_PROFILE=$(jq -c --arg command "$updater" '.commands=[$command]' <<<"$SF_TEST_PROFILE")
session="$tmp/state.jsonl"
sf_test_session "$session"
if "$entry" command "$session" update >"$tmp/state-output" 2>/dev/null; then
  fail 'command with nonzero exit succeeded'
fi
[[ ! -s $tmp/state-output ]] || fail 'failed command emitted state'
assert_equal 1 "$(wc -l <"$session" | tr -d ' ')"

# Rewind drops the submission context of the prompt it restores.
typeset context="$tmp/context"
sf_test_hook "$context" '{"on":"user_prompt_submit"}' <<'ZSH'
#!/usr/bin/env zsh
print -r -- 'submitted'
ZSH
SF_TEST_PROFILE=$(jq -c --arg hook "$context" '.commands=["@commands/rewind"] | .hooks=[$hook]' <<<"$SF_TEST_PROFILE")
session="$tmp/context.jsonl"
sf_test_session "$session"
sf_test_run 'First' "$session" >/dev/null
sf_test_run 'Second' "$session" >/dev/null
typeset second
second=$(jq -s '[to_entries[] | select(.value.type == "user") | .key + 1] | last' "$session")
child=$("$entry" command "$session" rewind "$second" | jq -er .path)
assert_equal 1 "$(jq -s '[.[] | select(.type == "hook_result")] | length' "$child")"
jq -se '.[-1].type == "assistant"' "$child" >/dev/null || fail 'rewind kept the restored prompt context'
print -r -- ok
