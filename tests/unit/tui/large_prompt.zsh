#!/usr/bin/env zsh

source "${0:A:h:h:h}/_helpers.zsh"
sf_test_source libexec/tui/controller.zsh
sf_test_tmp large-prompt
sf_test_frozen_profile

typeset entry="$ROOT/bin/shellfish" provider="$tmp/provider" hook="$tmp/hook"
typeset prompt session request="$tmp/request" stream="$tmp/stream" mode
jq -nrj '"large\n" + ("é quote=\" slash=\\\n" * 10000) + "end"' >"$tmp/prompt"
prompt=$(<"$tmp/prompt")
mkdir "$provider"
cat >"$provider/run" <<'SH'
#!/bin/sh
cat >"$REQUEST" || exit 1
printf '%s\n' '{"type":"assistant","stop":"end","content":[{"type":"text","text":"fixed answer"}]}'
SH
chmod +x "$provider/run"
SF_TEST_MODEL=$(jq -c --arg provider "$provider" '.provider=$provider' <<<"$SF_TEST_MODEL")

sf_test_hook "$hook" '{"match":{"pattern":"^large\n"},"user_text":"${input}"}' <<'SH'
#!/bin/sh
cmp -s - "$EXPECTED_PROMPT"
SH
sf_test_hook "$tmp/unmatched" '{"match":{"pattern":"^other"}}' <<'SH'
#!/bin/sh
exit 1
SH
sf_test_bind_hooks user_prompt_submit "$tmp/unmatched" "$hook"
export REQUEST=$request EXPECTED_PROMPT="$tmp/prompt"

for mode in plain jsonl tui; do
  session="$tmp/$mode.jsonl"
  sf_test_session "$session"
  case $mode in
    plain)
      "$entry" run --session "$session" <"$EXPECTED_PROMPT" >"$stream" ||
        fail 'plain stdin prompt failed'
      assert_equal 'fixed answer' "$(<"$stream")"
      ;;
    jsonl)
      jq -cRs '{type:"user",content:[{type:"text",text:.}]}' "$EXPECTED_PROMPT" |
        "$entry" run --jsonl --session "$session" >"$stream" ||
        fail 'JSONL prompt failed'
      ;;
    tui)
      sf_tui_user_record "$prompt" | "$entry" run --jsonl --session "$session" >"$stream" ||
        fail 'TUI prompt failed'
      ;;
  esac
  jq -ej '.messages[-1].content[0].text' "$request" | cmp -s - "$EXPECTED_PROMPT" ||
    fail "$mode changed the provider prompt"
  jq -ej 'select(.type == "hook_result").user_text' "$session" | cmp -s - "$EXPECTED_PROMPT" ||
    fail "$mode changed the rendered hook input"
  jq -es '.[-1].content[0].text == "fixed answer"' "$session" >/dev/null ||
    fail "$mode did not settle the provider response"
done

print -r -- ok
