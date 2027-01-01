#!/usr/bin/env zsh

source "${0:A:h:h:h}/_helpers.zsh"
sf_test_tmp command
sf_test_frozen_profile

typeset entry="$ROOT/bin/shellfish" session="$tmp/source.jsonl" child
SF_TEST_PROFILE=$(jq -c '.commands=["@commands/fork","@commands/rewind","@commands/user_shell",
  "@commands/copy","@commands/sandbox","@commands/new"] |
  .tools=["@tools/shell"] | .sandbox="@sandboxes/fence"' <<<"$SF_TEST_PROFILE")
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
typeset capture_dir="$tmp/shell captures"
mkdir "$capture_dir"
typeset -a captures
TMPDIR="$capture_dir" "$entry" command "$session" shell $'printf first\nprintf second' | jq -e '
  .type == "command_context" and (.model_content[0].text | endswith("firstsecond"))
' >/dev/null

# Oversized output goes to a file the model can read in a later turn.
typeset oversized="printf 'output-start\\n%2048s' X; printf ERR-TAIL >&2; exit 23" capture
capture=$(TMPDIR="$capture_dir" SHELLFISH_MAX_CAPTURE_KB=1 "$entry" command "$session" shell "$oversized" |
  jq -er --rawfile command <(print -rn -- "$oversized") '
    select(.type == "command_context" and
      (.user_text | test("XERR-TAIL\n\\[output saved: [^\n]+\n\n\\(exit 23\\)\n$"))) |
    .model_content[0].text | split("\n") |
    select(.[0] == "The user ran this shell command:" and .[1] == ("$ " + $command) and
      .[3] == "(exit 23)" and length == 4) |
    .[2] | capture("^\\[output saved: 2069 bytes, 1 lines\\] (?<path>.+)$").path
  ') || fail 'oversized shell output lost its command, saved path, or exit status'
[[ $capture == "$capture_dir/"* ]] || fail 'capture path is outside TMPDIR'
printf 'output-start\n%2047sXERR-TAIL' '' | cmp -s - "$capture" ||
  fail 'capture file did not contain the full combined output'

TMPDIR="$capture_dir" SF_TEST_PROVIDER_REQUEST="$tmp/request" SF_TEST_PROVIDER_TOOL_CALL=1 \
  SF_TEST_PROVIDER_TOOL_COMMAND="head -n 1 -- ${(q)capture}" sf_test_run 'Follow up' "$session" >"$tmp/follow-up"
jq -e '[.messages[] | select(.type == "user")] | last | .content[0].text |
  contains("firstsecond") and contains("[output saved: ") and endswith("Follow up")' "$tmp/request" >/dev/null
jq -es 'any(.[]; .type == "tool_result" and .exit_code == 0 and
  (.model_content[0].text | startswith("output-start\n")))' "$tmp/follow-up" >/dev/null ||
  fail 'a later sandboxed tool could not read the saved output'
rm -f -- "$capture"

# The budget counts the command's bytes, so non-ASCII text cannot push output past the limit.
typeset accented=": café; printf '%964s' X"
capture=$(TMPDIR="$capture_dir" SHELLFISH_MAX_CAPTURE_KB=1 "$entry" command "$session" shell "$accented" |
  jq -er --rawfile command <(print -rn -- "$accented") '
    select(.type == "command_context") | .model_content[0].text | split("\n") |
    select(.[1] == ("$ " + $command)) |
    .[2] | capture("^\\[output saved: 964 bytes, 0 lines\\] (?<path>.+)$").path
  ') || fail 'non-ASCII shell command lost its attribution or saved path at the limit'
rm -f -- "$capture"
captures=("$capture_dir"/shellfish-output.*(N))
(( ! ${#captures} )) || fail 'shell output left an unreported file'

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
# A failed command reports stderr without publishing context or staged state.
typeset updater="$tmp/update"
sf_test_hook "$updater" '{"description":"Write state"}' <<'ZSH'
#!/usr/bin/env zsh
print -r -u3 -- '{"state_update":[{"name":"test/first","value":1}]}'
print -r -u3 -- '{"state_update":[{"name":"test/second","value":2}]}'
print -r -- 'unpublished context'
print -r -u2 -- 'shellfish: settings directory is read-only'
exit 1
ZSH
SF_TEST_PROFILE=$(jq -c --arg command "$updater" '.commands=[$command]' <<<"$SF_TEST_PROFILE")
session="$tmp/state.jsonl"
sf_test_session "$session"
cp "$session" "$tmp/before"
integer command_status=0
"$entry" command "$session" update >"$tmp/state-output" 2>"$tmp/state-error" || command_status=$?
assert_equal 1 "$command_status"
print -r -- 'shellfish: settings directory is read-only' | cmp -s - "$tmp/state-error" ||
  fail "failed command changed stderr: $(cat "$tmp/state-error")"
[[ ! -s $tmp/state-output ]] || fail 'failed command emitted output'
cmp -s "$session" "$tmp/before" || fail 'failed command changed the transcript'

# Rewind drops prompt context and contiguous records from rejected submissions.
typeset context="$tmp/context" state="$tmp/hook-state" request="$tmp/rewind-request"
sf_test_hook "$context" '{"on":"user_prompt_submit"}' <<'ZSH'
#!/usr/bin/env zsh
print -r -- "Context for: $(cat)"
ZSH
sf_test_hook "$state" '{"on":"user_prompt_submit"}' <<'ZSH'
#!/usr/bin/env zsh
print -r -u3 -- '{"state_update":[{"name":"test/submission","value":true}]}'
case $(cat) in
  Denied) print -r -u3 -- '{"action":"deny"}' ;;
  Failed) exit 1 ;;
esac
ZSH
SF_TEST_PROFILE=$(jq -c --arg context "$context" --arg state "$state" '
  .commands=["@commands/rewind","@commands/sandbox"] | .hooks=[$context,$state]
' <<<"$SF_TEST_PROFILE")
session="$tmp/context.jsonl"
sf_test_session "$session"
sf_test_run 'First' "$session" >/dev/null
tail -n +2 "$session" >"$tmp/pre-submit"
if sf_test_run 'Failed' "$session" >/dev/null 2>"$tmp/failed"; then
  fail 'fixture did not fail the submission'
fi
grep -q 'hook failed with status 1' "$tmp/failed" || fail 'submission failed for an unexpected reason'
sf_test_run 'Denied' "$session" >/dev/null
sf_test_run 'Discarded' "$session" >/dev/null
typeset second
second=$(jq -s '[to_entries[] | select(.value.type == "user") | .key + 1] | last' "$session")
child=$("$entry" command "$session" rewind "$second" | jq -er .path)
tail -n +2 "$child" | cmp -s "$tmp/pre-submit" - || fail 'rewind kept rejected submission records'
SF_TEST_PROVIDER_REQUEST="$request" sf_test_run 'Edited' "$child" >/dev/null
jq -e '
  [.messages[] | select(.type == "user") | .content[0].text] as $texts |
  ($texts[0] | contains("Context for: First")) and
  ($texts[-1] | contains("Context for: Edited") and (contains("Discarded") | not))
' "$request" >/dev/null || fail 'provider received stale submission context after rewind'

# Old counts are readable but no longer cut the preceding records.
session="$tmp/old-submission.jsonl"
sf_test_session "$session"
cat >>"$session" <<'JSONL'
{"type":"state_update","name":"test/submission","value":true}
{"type":"user","content":[{"type":"text","text":"Old prompt"}],"submission_records":1}
{"type":"assistant","stop":"end","content":[]}
JSONL
child=$("$entry" command "$session" rewind | jq -er 'select(.draft == "Old prompt") | .path')
jq -es 'length == 2 and .[1].name == "test/submission"' "$child" >/dev/null ||
  fail 'rewind used an old submission count'

# Rewind drops the Git identity update so resubmitting reports the branch change again.
typeset repo="$tmp/repo"
git init -q -b main "$repo"
SF_TEST_PROFILE=$(jq -c '.hooks=["@hooks/git/identity"]' <<<"$SF_TEST_PROFILE")
session="$tmp/git-rewind.jsonl"
(cd "$repo" && sf_test_session "$session")
print -r -- '{"type":"state_update","name":"git/identity","value":"branch:main"}' >>"$session"
sf_test_run 'First' "$session" >/dev/null
"$entry" command "$session" sandbox shell +read "$repo" >/dev/null
tail -n +2 "$session" >"$tmp/pre-submit"
git -C "$repo" symbolic-ref HEAD refs/heads/feature
SF_TEST_PROVIDER_REQUEST="$request" sf_test_run 'Second' "$session" >/dev/null
jq -e 'last(.messages[] | select(.type == "user")).content[0].text |
  contains("Git branch changed from main to feature.")
' "$request" >/dev/null || fail 'fixture did not report the initial branch change'
"$entry" command "$session" rewind >"$tmp/rewind"
child=$(jq -er .path "$tmp/rewind")
tail -n +2 "$child" | cmp -s "$tmp/pre-submit" - || fail 'rewind did not restore the pre-submit prefix'
SF_TEST_PROVIDER_REQUEST="$request" sf_test_run "$(jq -er .draft "$tmp/rewind")" "$child" >/dev/null
jq -e 'last(.messages[] | select(.type == "user")).content[0].text |
  contains("Git branch changed from main to feature.") and
  contains("The user added a session sandbox read grant")
' "$request" >/dev/null || fail 'resubmission lost the branch change or intervening /sandbox context'
print -r -- ok
