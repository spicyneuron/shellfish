#!/usr/bin/env zsh

source "${0:A:h:h:h}/_helpers.zsh"
sf_test_source lib/session.zsh
sf_test_tmp session-mutation
sf_test_frozen_profile

typeset session="$tmp/session.jsonl" before profile model
sf_test_session "$session"

# Project-scoped sessions and scratch are private within the Shellfish directory.
sf_session_select_path
[[ $REPLY == "${tmp:a}/shellfish/sessions/"*.jsonl ]]
assert_mode 700 "$REPLY:h"
sf_test_source lib/scratch.zsh
sf_scratch_root
[[ $REPLY == "${tmp:a}/shellfish/scratch" ]]
assert_mode 700 "$REPLY"

# Scratch is recreated if it disappears between allocations.
rmdir -- "$REPLY"
sf_scratch probe || fail 'could not recreate the scratch directory'
[[ -f $REPLY && $REPLY:h == "${tmp:a}/shellfish/scratch" ]]
assert_mode 700 "$REPLY:h"

# Without SHELLFISH_DIR, the nearest .shellfish above the working directory
# wins, then ~/.shellfish.
(
  unset SHELLFISH_DIR
  export HOME="$tmp/home"
  mkdir -p "$tmp/flavor/.shellfish" "$tmp/flavor/project/nested" "$tmp/elsewhere"
  builtin cd -- "$tmp/flavor/project/nested"
  sf_environment_dir
  [[ $REPLY == "${tmp:a}/flavor/.shellfish" ]]
  builtin cd -- "$tmp/elsewhere"
  sf_environment_dir
  [[ $REPLY == "${tmp:a}/home/.shellfish" ]]
  # A symlinked .shellfish keeps its link path, so siblings stay beside it.
  mkdir -p "$tmp/linked/project"
  ln -s "$tmp/flavor/.shellfish" "$tmp/linked/.shellfish"
  builtin cd -- "$tmp/linked/project"
  sf_environment_dir
  [[ $REPLY == "${tmp:a}/linked/.shellfish" ]]
  SHELLFISH_DIR="$tmp/explicit" sf_environment_dir
  [[ $REPLY == "${tmp:a}/explicit" ]]
)

# A diagnostic survives successful lookups and library sourcing.
(
  unset HOME SHELLFISH_DIR
  builtin cd -- "$tmp/elsewhere"
  if sf_environment_dir; then fail 'environment lookup without a home succeeded'; fi
  assert_equal 'HOME or SHELLFISH_DIR is required' "$SF_ERROR"
  SHELLFISH_DIR="$tmp/explicit" sf_environment_dir
  sf_test_source lib/cli.zsh
  assert_equal 'HOME or SHELLFISH_DIR is required' "$SF_ERROR"
)

# Appends write one complete record and report the failing path plainly.
sf_session_append "$session" \
  '{"type":"user","content":[{"type":"text","text":"hello"}]}'
tail -n 1 "$session" | jq -e '.type == "user"' >/dev/null
mv "$session" "$session.saved"
mkdir "$session"
if sf_session_append "$session" '{"type":"error","user_text":"not written"}'; then
  fail 'append to an unavailable session file succeeded'
fi
[[ $SF_ERROR == "cannot append session record: $session" ]]
rmdir "$session"
mv "$session.saved" "$session"

print -r -- ok
