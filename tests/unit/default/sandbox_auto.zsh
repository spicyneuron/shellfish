#!/usr/bin/env zsh

source "${0:A:h:h:h}/_helpers.zsh"
sf_test_source lib/jq.zsh
sf_test_tmp auto-sandbox
typeset project="$tmp/project" share="$ROOT/share" runner="$ROOT/share/sandboxes/auto/run"
typeset bare="$tmp/bare" state="$tmp/state" host_path=$PATH
mkdir -p "$project/notes" "$project/sub" "$tmp/outside/deep" "$state" "$bare"
for cmd in zsh jq grep awk head tr wc od mktemp rm uname; do
  ln -s "${commands[$cmd]}" "$bare/$cmd"
done
print -r -- 'note public' >"$project/notes/keep"
print -r -- 'note protected' >"$project/notes/.env"
print -r -- 'note outside' >"$tmp/outside/secret"
ln -s "$tmp/outside/deep" "$project/sub/link"
ln -s "$tmp/outside/secret" "$project/notes/outside"
ln -s "$project/notes/.env" "$project/notes/alias"
ln -s "$tmp/outside/missing" "$project/dangling"
ln -s "$project/notes/keep" "$project/.env"

typeset rules
rules=$(sf_jq -cn 'include "libexec/run/sandbox-defaults"; sandbox_defaults + {read:["."],write:["."]}')

sandbox_call() {
  local tool=$1 input=$2 paths=$3 policy=${4:-$rules} spec
  spec=$(jq -cn --arg cwd "$project" --arg exe "$share/tools/$tool/run" \
    --argjson paths "$paths" --argjson rules "$policy" \
    '{cwd:$cwd,executable:$exe,paths:$paths,rules:$rules,config:{}}') || return
  PATH="$bare" "$runner" "$state" "$spec" <<<"$input"
}

assert_equal $'L1-1 of 1\n1\tnote public' \
  "$(sandbox_call read_file '{"file_path":"notes/keep"}' '{"read":"notes/keep"}')"
assert_equal 'notes/keep:1:note public' \
  "$(sandbox_call grep_files '{"path":"notes","pattern":"note"}' '{"read":"notes"}')"
assert_equal 'notes/keep:1:note public' \
  "$(sandbox_call grep_files '{"path":"notes","pattern":"note"}' '{"read":"notes"}' \
    "$(jq -c --arg outside "$tmp/outside" '.read += [$outside] | .deny_read += [$outside]' <<<"$rules")")"

# A protected match or a probe diagnostic must not reveal its filename.
export REAL_GREP=$commands[grep]
rm -- "$bare/grep"
cat >"$bare/grep" <<'SH'
#!/bin/sh
for arg do
  if [ "$arg" = --null ]; then printf 'grep: notes/.env: Permission denied\n' >&2; fi
done
exec "$REAL_GREP" "$@"
SH
chmod +x "$bare/grep"
assert_equal '(no matches)' \
  "$(sandbox_call grep_files '{"path":"notes","pattern":"protected"}' '{"read":"notes"}' 2>&1)"
print -r -- 'allowed match' >"$project/notes/"$'file\nname'
assert_equal $'notes/file\nname:1:allowed match' \
  "$(sandbox_call grep_files '{"path":"notes","pattern":"match"}' '{"read":"notes"}' 2>&1)"
code=0
output=$(sandbox_call grep_files '{"path":"notes","pattern":"["}' '{"read":"notes"}' 2>&1) || code=$?
assert_equal 2 "$code"
assert_equal 'grep_files: invalid regular expression' "$output"

for target in notes/.env notes/alias .env sub/link/../secret dangling dangling/child; do
  code=0
  input=$(jq -cn --arg target "$target" '{file_path:$target}')
  paths=$(jq -cn --arg target "$target" '{read:$target}')
  output=$(sandbox_call read_file "$input" "$paths" 2>/dev/null) || code=$?
  assert_equal 126 "$code" "$target escaped the path sandbox"
  [[ $output == *request_sandbox_access* ]]
done
assert_equal $'L1-1 of 1\n1\tnote outside' \
  "$(sandbox_call read_file '{"file_path":"sub/link/../secret"}' '{"read":"sub/link/../secret"}' \
    "$(jq -c --arg outside "$tmp/outside" '.read += [$outside]' <<<"$rules")")"
code=0
output=$(sandbox_call shell '{"command":"print unchecked"}' '{}' 2>/dev/null) || code=$?
assert_equal 126 "$code"
[[ $output == *unrestricted* && $output != *unchecked* ]]

# The wrapper actually invokes Fence rather than substituting its path checks.
cat >"$bare/fence" <<'SH'
#!/bin/sh
printf 'delegated to Fence\n'
SH
chmod +x "$bare/fence"
(
  bare="$bare:$host_path"
  assert_equal 'delegated to Fence' "$(sandbox_call shell '{"command":"print unchecked"}' '{}')"
)
if (( $+commands[fence] )); then
  rm -- "$bare/fence"
  (
    bare=$host_path
    assert_equal $'L1-1 of 1\n1\tnote public' \
      "$(sandbox_call read_file '{"file_path":"notes/keep"}' '{"read":"notes/keep"}')"
  )
fi
