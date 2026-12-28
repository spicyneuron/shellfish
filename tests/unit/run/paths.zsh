#!/usr/bin/env zsh

# Calls whose paths the core checks, under a sandbox that confines nothing else.
source "${0:A:h:h:h}/_helpers.zsh"
sf_test_source lib/session.zsh
sf_test_tmp run-paths
sf_test_frozen_profile

# Tools may use the temporary directory, so keep the fixtures out of it.
export TMPDIR="$tmp/host-temp"
mkdir "$TMPDIR"
typeset project="$tmp/project" outside="$tmp/outside" session="$tmp/session.jsonl" stream="$tmp/stream"
mkdir -p "$project"/{notes/.git,notes/.direnv,sub,.git/hooks} "$outside/deep"
print -r -- 'note public' >"$project/notes/keep"
print -r -- 'note spaced' >"$project/notes/a [b] c"
print -r -- 'note protected' >"$project/notes/.env"
print -r -- 'note protected' >"$project/notes/.direnv/state"
print -r -- 'note outside' >"$outside/secret"
ln -s "$outside/deep" "$project/sub/link"
ln -s "$outside/secret" "$project/notes/outside"
ln -s "$project/notes/.env" "$project/notes/alias"
ln -s "$project/notes/keep" "$project/.env"
ln -s "$outside/missing" "$project/dangling"

# Run TOOL from the project, once per object in INPUT, answering the first prompt
# with DECISION. Later prompts find no client and are denied.
call() {
  local tool=$1 input=$2 decision=${3:-deny}
  SF_TEST_PROFILE=$(jq -c --arg tool "@tools/$tool" --argjson sandbox "${SANDBOX:-[\"@sandboxes/basic\"]}" \
    '.tools=[$tool] | .sandbox=$sandbox' <<<"$SF_TEST_PROFILE")
  ( builtin cd -- "$project"; sf_test_session "$session" )
  SF_TEST_PROVIDER_TOOL_CALL=1 SF_TEST_PROVIDER_TOOL_NAME=$tool SF_TEST_PROVIDER_TOOL_INPUT=$input \
    sf_test_run call "$session" \
    "$(jq -cn --arg decision "$decision" '{type:"_tool_permission_response",id:"permission_1",decision:$decision}')" \
    >"$stream" || fail "$tool call failed the turn: $input"
  asked=$(jq -c 'select(.type == "_tool_permission_request") | .access' "$stream")
  code=$(jq -r 'select(.type == "tool_result") | .exit_code' "$stream")
  output=$(jq -r 'select(.type == "tool_result") | .model_content[0].text' "$stream")
}
files() { jq -cn '$ARGS.positional[] | {file_path:.}' --args -- "$@"; }
writes() { files "$@" | jq -c '.content = "x"'; }
typeset asked code output target
typeset -a targets

# Paths inside the rules run without asking.
call read_file '{"file_path":"notes/keep"}'
assert_equal '' "$asked"
assert_equal $'L1-1 of 1\n1\tnote public' "$output"
call write_file '{"file_path":"new/file","content":"made"}'
assert_equal '' "$asked"
assert_equal made "$(<"$project/new/file")"
print -r -- saved >"$TMPDIR/saved"
call read_file "$(jq -cn --arg target "$TMPDIR/saved" '{file_path:$target}')"
assert_equal '|0' "$asked|$code"
call list_files '{}'
assert_equal '' "$asked"
assert_equal 0 "$code"

# A path outside asks for that file, or for a new file's folder, following links first.
call read_file "$(files "$outside/secret" notes/outside sub/link/../secret)"
assert_equal "$(jq -cn --arg path "${outside:A}/secret" 'range(3) | {read:[$path],write:[],domains:[]}')" "$asked"
assert_equal $'126\n126\n126' "$code"
call write_file "$(writes ../outside/new missing/../../outside/new sub/link/../new)"
assert_equal "$(jq -cn --arg path "${outside:A}" 'range(3) | {read:[],write:[$path],domains:[]}')" "$asked"
[[ ! -e $outside/new ]] || fail 'a write escaped'
call read_file "$(files "$outside/secret" "$outside/secret")" approve_session
assert_equal "$(jq -cn --arg path "${outside:A}/secret" '{read:[$path],write:[],domains:[]}')" "$asked" \
  'a session grant asked again'
assert_equal $'0\n0' "$code"
[[ $output == *'note outside'*'granted for the rest of this session'* ]]
jq -es --arg path "${outside:A}/secret" 'any(.[]; . == {type:"state_update",name:"sandbox/read_file",
  value:{read:[$path],write:[],domains:[]}})' "$session" >/dev/null || fail 'a session grant was not saved'
call write_file "$(jq -cn --arg target "$outside/made" '{file_path:$target,content:"made"}')" approve
assert_equal "$(jq -cn --arg path "${outside:A}" '{read:[],write:[$path],domains:[]}')" "$asked"
assert_equal made "$(<"$outside/made")"

# Protected files are refused without asking, however they are spelled.
call read_file "$(files notes/.env notes/alias .env notes/.direnv/state dangling dangling/child)"
assert_equal "|126 126 126 126 126 126" "$asked|${code//$'\n'/ }"
targets=( .git/config .GIT/hooks/post-commit .git/hooks/pre-commit .git/commondir sub/.git .shellfish/tools/x/run )
call write_file "$(writes $targets)"
assert_equal "|126 126 126 126 126 126" "$asked|${code//$'\n'/ }"
for target in $targets; do [[ ! -e $project/$target ]] || fail "$target was written"; done
call read_file "$(jq -cn --arg target "$project/notes" \
  '{file_path:"notes/keep",request_sandbox_access:{read:["notes/.direnv"],reason:"Look"}}')"
assert_equal "|126" "$asked|$code" 'a protected folder was offered for approval'

# Folder searches receive only the files the rules allow.
call grep_files '{"path":"notes","pattern":"note"} {"pattern":"note p"}
  {"path":"notes/keep","pattern":"note"} {"path":"notes/none","pattern":"note"}'
assert_equal '|0 0 0 2' "$asked|${code//$'\n'/ }"
jq -es 'map(select(.type == "tool_result") | .model_content[0].text)[:3] == [
  "notes/a [b] c:1:note spaced\nnotes/keep:1:note public\n",
  "notes/keep:1:note public\n", "notes/keep:1:note public\n"]' "$stream" >/dev/null ||
  fail "folder search returned the wrong files: $output"
call grep_files "$(jq -cn --arg path "$outside" '{path:$path,pattern:"note"}')" approve
assert_equal "$outside/secret:1:note outside" "$output"
SANDBOX=false call grep_files '{"path":"notes","pattern":"protected"}'
assert_equal $'notes/.direnv/state:1:note protected\nnotes/.env:1:note protected' "$output"

# Without named paths, every call asks to run with full permissions.
call shell '{"command":"print ran >marker"}'
assert_equal '{"unrestricted":true}|126' "$asked|$code"
[[ ! -e $project/marker ]] || fail 'a denied command ran'
call shell '{"command":"print ran >marker"} {"command":"print again >marker"}' approve
assert_equal $'{"unrestricted":true}\n{"unrestricted":true}|0\n126' "$asked|$code" 'an approved command stopped asking'
assert_equal ran "$(<"$project/marker")"

# The same calls get the same answers when Fence enforces them.
if (( $+commands[fence] )); then
  SANDBOX='["@sandboxes/fence"]'
  call shell '{"command":"print -rn -- confined"}'
  assert_equal '|0' "$asked|$code"
  call grep_files '{"path":"notes","pattern":"note"}'
  assert_equal $'notes/a [b] c:1:note spaced\nnotes/keep:1:note public' "$output"
  call write_file "$(jq -cn --arg target "$outside/fenced" '{file_path:$target,content:"made"}')" approve
  assert_equal 0 "$code" "Fence refused an approved new file: $output"
  assert_equal made "$(<"$outside/fenced")"
fi
