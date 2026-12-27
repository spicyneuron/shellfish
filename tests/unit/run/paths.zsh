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

# Run TOOL with INPUT from the project, answering any prompt with DECISION.
call() {
  local tool=$1 input=$2 decision=${3:-deny}
  SF_TEST_PROFILE=$(jq -c --arg tool "@tools/$tool" --argjson sandbox "${SANDBOX:-[\"@sandboxes/basic\"]}" \
    '.tools=[$tool] | .sandbox=$sandbox' <<<"$SF_TEST_PROFILE")
  ( builtin cd -- "$project"; [[ ${KEEP:-0} == 1 ]] || sf_test_session "$session" )
  SF_TEST_PROVIDER_TOOL_CALL=1 SF_TEST_PROVIDER_TOOL_NAME=$tool SF_TEST_PROVIDER_TOOL_INPUT=$input \
    sf_test_run call "$session" \
    "$(jq -cn --arg decision "$decision" '{type:"_tool_permission_response",id:"permission_1",decision:$decision}')" \
    >"$stream" || fail "$tool call failed the turn: $input"
  asked=$(jq -c 'select(.type == "_tool_permission_request") | .access' "$stream")
  code=$(jq -r 'select(.type == "tool_result") | .exit_code' "$stream")
  output=$(jq -r 'select(.type == "tool_result") | .model_content[0].text' "$stream")
}
typeset asked code output target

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
for target in "$outside/secret" notes/outside sub/link/../secret; do
  call read_file "$(jq -cn --arg target "$target" '{file_path:$target}')"
  assert_equal "$(jq -cn --arg path "${outside:A}/secret" '{read:[$path],write:[],domains:[]}')" "$asked"
  assert_equal 126 "$code"
done
for target in ../outside/new missing/../../outside/new sub/link/../new; do
  call write_file "$(jq -cn --arg target "$target" '{file_path:$target,content:"x"}')"
  assert_equal "$(jq -cn --arg path "${outside:A}" '{read:[],write:[$path],domains:[]}')" "$asked"
  [[ ! -e $outside/new ]] || fail "$target escaped"
done
call read_file "$(jq -cn --arg target "$outside/secret" '{file_path:$target}')" approve_session
assert_equal 0 "$code"
[[ $output == *'note outside'*'granted for the rest of this session'* ]]
KEEP=1 call read_file "$(jq -cn --arg target "$outside/secret" '{file_path:$target}')"
assert_equal '' "$asked" 'a session grant asked again'
call write_file "$(jq -cn --arg target "$outside/made" '{file_path:$target,content:"made"}')" approve
assert_equal "$(jq -cn --arg path "${outside:A}" '{read:[],write:[$path],domains:[]}')" "$asked"
assert_equal made "$(<"$outside/made")"

# Protected files are refused without asking, however they are spelled.
for target in notes/.env notes/alias .env notes/.direnv/state dangling dangling/child; do
  call read_file "$(jq -cn --arg target "$target" '{file_path:$target}')"
  assert_equal "|126" "$asked|$code" "$target was not refused"
done
for target in .git/config .GIT/hooks/post-commit .git/hooks/pre-commit .shellfish/tools/x/run; do
  call write_file "$(jq -cn --arg target "$target" '{file_path:$target,content:"x"}')"
  assert_equal "|126" "$asked|$code" "$target was not refused"
  [[ ! -e $project/$target ]] || fail "$target was written"
done
# Denies name single folders, not everything beneath a hidden one.
mkdir -p "$tmp/home/.notes/history"
print -r -- kept >"$tmp/home/.notes/history/plan"
( export HOME="$tmp/home"
  call read_file "$(jq -cn --arg target "$HOME/.notes/history/plan" '{file_path:$target}')" approve
  assert_equal 0 "$code" )
call read_file "$(jq -cn --arg target "$project/notes" \
  '{file_path:"notes/keep",request_sandbox_access:{read:["~/.ssh"],reason:"Look"}}')"
assert_equal "|126" "$asked|$code" 'a protected folder was offered for approval'

# Folder searches receive only the files the rules allow.
call grep_files '{"path":"notes","pattern":"note"}'
assert_equal '' "$asked"
assert_equal $'notes/a [b] c:1:note spaced\nnotes/keep:1:note public' "$output"
call grep_files '{"pattern":"note p"}'
assert_equal 'notes/keep:1:note public' "$output"
call grep_files '{"path":"notes/keep","pattern":"note"}'
assert_equal 'notes/keep:1:note public' "$output"
call grep_files '{"path":"notes/none","pattern":"note"}'
assert_equal 2 "$code"
call grep_files "$(jq -cn --arg path "$outside" '{path:$path,pattern:"note"}')" approve
assert_equal "$outside/secret:1:note outside" "$output"
SANDBOX=false call grep_files '{"path":"notes","pattern":"protected"}'
assert_equal $'notes/.direnv/state:1:note protected\nnotes/.env:1:note protected' "$output"
SANDBOX=false call read_file "$(jq -cn --arg target "$outside/secret" '{file_path:$target}')"
assert_equal '|0' "$asked|$code"

# Without named paths, every call asks to run with full permissions.
call shell '{"command":"print ran >marker"}'
assert_equal '{"unrestricted":true}|126' "$asked|$code"
[[ ! -e $project/marker ]] || fail 'a denied command ran'
call shell '{"command":"print ran >marker"}' approve
assert_equal 0 "$code"
assert_equal ran "$(<"$project/marker")"
KEEP=1 call shell '{"command":"true"}'
assert_equal '{"unrestricted":true}' "$(tail -n 1 <<<"$asked")" 'an approved command stopped asking'

# The same calls get the same answers when Fence enforces them.
if (( $+commands[fence] )); then
  SANDBOX='["@sandboxes/fence"]'
  call shell '{"command":"print -rn -- confined"}'
  assert_equal '|0' "$asked|$code"
  call grep_files '{"path":"notes","pattern":"note"}'
  assert_equal $'notes/a [b] c:1:note spaced\nnotes/keep:1:note public' "$output"
  call read_file "$(jq -cn --arg target "$outside/secret" '{file_path:$target}')" approve
  assert_equal 0 "$code"
  call write_file "$(jq -cn --arg target "$outside/fenced" '{file_path:$target,content:"made"}')" approve
  assert_equal 0 "$code" "Fence refused an approved new file: $output"
  assert_equal made "$(<"$outside/fenced")"
  call read_file '{"file_path":"notes/.env"}'
  assert_equal '|126' "$asked|$code"
fi
