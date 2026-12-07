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
SF_TEST_PROVIDER_REQUEST="$tmp/request" sf_test_run 'Follow up' "$session" >/dev/null
jq -e '.messages[-1].content[0].text | contains("firstsecond") and endswith("Follow up")' "$tmp/request" >/dev/null

# Run treats slash text like any other prompt.
sf_test_run /fork "$session" | jq -es 'any(.[]; .type == "user" and .content[0].text == "/fork")' >/dev/null
# A configuration command derives a child, preserving the exact history.
typeset configure="$tmp/configure"
sf_test_hook "$configure" '{"description":"Choose a model"}' <<'ZSH'
#!/usr/bin/env zsh
head -n 1 "$SHELLFISH_SESSION" |
  jq -c '{model:(.model | .request.model="next-model"),draft:"Resume here"}' >&3
ZSH
SF_TEST_PROFILE=$(jq -c --arg command "$configure" '.commands=[$command]' <<<"$SF_TEST_PROFILE")
session="$tmp/configured.jsonl"
sf_test_session "$session"
sf_test_run 'Original' "$session" >/dev/null
cp "$session" "$tmp/config-before"
"$entry" command "$session" configure >"$tmp/switched"
jq -e '.type == "_session_switch" and .draft == "Resume here"' "$tmp/switched" >/dev/null
child=$(jq -r .path "$tmp/switched")
head -n 1 "$child" | jq -e --arg parent "$session" '
  .parent == {path:$parent,line:3} and .model.request.model == "next-model"
' >/dev/null
cmp -s "$session" "$tmp/config-before"
tail -n +2 "$session" | cmp -s - <(tail -n +2 "$child")
print -r -- ok
