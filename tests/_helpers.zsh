# Shared unit-test setup. Sourced, never executed.

emulate -R zsh
setopt err_exit no_aliases no_bg_nice no_multios pipe_fail

typeset -gr ROOT=${${(%):-%x}:A:h:h}
typeset -g SF_ROOT=$ROOT
typeset -g SF_SHARE=$ROOT/share
# Bundled scripts that tests run directly find helpers as Shellfish tells them.
export SHELLFISH_SHARE_DIR=$SF_SHARE
typeset -gr SF_TEST_SESSIONS=$ROOT/tests/fixtures/session
typeset -gr SF_TEST_PROVIDER=$ROOT/tests/fixtures/provider/run
typeset -g tmp=''
# EXIT traps inside functions fire on return; keep cleanup at source scope.
trap '[[ -z $tmp ]] || rm -rf -- "$tmp"' EXIT

sf_test_source() {
  local module
  for module in "$@"; do
    source "$ROOT/$module"
  done
  setopt err_exit no_aliases no_bg_nice no_multios pipe_fail
}

sf_test_tmp() {
  local name=${1:-unit}
  [[ -z $tmp ]] || rm -rf -- "$tmp"
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/shellfish-${name}-test.XXXXXX")
  # mktemp inherits TMPDIR's trailing slash; library code returns :a paths.
  tmp=${tmp:a}
  export SHELLFISH_DIR="$tmp/shellfish"
}

# An isolated config directory for profile fixtures.
sf_test_config() {
  typeset -g SF_TEST_CONFIG="$tmp/shellfish"
  mkdir -p "$SF_TEST_CONFIG/profiles"
}

sf_test_profile() {
  mkdir -p "$SF_TEST_CONFIG/profiles/${1:h}"
  print -r -- "$2" >"$SF_TEST_CONFIG/profiles/$1.jsonc"
}

# err_exit plus this trap turn every bare test expression into a located
# assertion; the trap names the statement, then err_exit abandons the file.
typeset -ga sf_test_detail=()
TRAPZERR() {
  emulate -L zsh
  setopt extended_glob
  local frame=${funcfiletrace[-1]} source_file source_line statement=''
  local -a source_lines
  [[ -n $frame ]] || return 0
  source_file=${frame%:*}
  source_line=${frame##*:}
  # A compound statement reports the line it opened on, which may be a comment,
  # and a test that changed directory leaves a relative frame unreadable; both
  # degrade to the bare location.
  if [[ -r $source_file ]]; then
    # Quoted so blank lines stay as empty fields and keep the index aligned.
    source_lines=( "${(@f)$(<$source_file)}" )
    statement=${source_lines[source_line]##[[:space:]]#}
    [[ $statement != \#* ]] || statement=''
  fi
  print -u2 -r -- "${source_file#$ROOT/tests/}:$source_line${statement:+: $statement}"
  (( ! ${#sf_test_detail} )) || print -u2 -rl -- ${(@)sf_test_detail/#/  }
  sf_test_detail=()
}

# Assertions describe the mismatch and return, leaving the trap to locate it.
assert_equal() {
  [[ $1 == $2 ]] || {
    sf_test_detail=( "expected ${(qqqq)1}" "     got ${(qqqq)2}" )
    return 1
  }
}

assert_mode() {
  local -A info
  zmodload -F zsh/stat b:zstat || return
  zstat -H info -- "$2" || return
  assert_equal "$1" "$(printf '%o' $(( info[mode] & 8#7777 )))"
}

fail() {
  sf_test_detail=( "$@" )
  return 1
}

# Readiness predicates may fail transiently while another process starts.
sf_test_wait() {
  integer attempts=0
  until "$@" 2>/dev/null; do
    (( ++attempts < 250 )) || return 1
    sleep 0.02
  done
}

# The optional stop reason must match the final record.
# The response a provider's output ends with, when every line before it is a
# delta. REPLY is the response; fails on any other stream.
sf_test_provider_response() {
  REPLY=$(jq -L "$ROOT" -ec -s '
    include "lib/profile";
    include "lib/session";
    include "lib/provider";
    select(length > 0 and all(.[:-1][]; provider_delta) and
      (.[-1] | canonical_response and .stop != "cancelled")) | .[-1]
  ' "$1") || { sf_test_detail=( "not a valid provider stream: $1" ); return 1; }
}

assert_canonical_session() {
  local session=$1 stop=${2-}
  jq -L "$ROOT" -e -s --arg stop "$stop" '
    include "lib/profile";
    include "lib/session";
    (.[0] | canonical_session_header) and
    (.[1:] | session_state | true) and
    ($stop == "" or .[-1].stop == $stop)
  ' "$session" >/dev/null || {
    sf_test_detail=( "not a canonical session${stop:+ ending in stop \"$stop\"}: $session" )
    return 1
  }
}

# Frozen profile and model used by tool and run tests.
sf_test_frozen_profile() {
  typeset -g SF_TEST_PROFILE SF_TEST_MODEL
  SF_TEST_PROFILE=$(jq -cn --arg tool "$ROOT/share/tools/shell" '
    {system:[], tools:[$tool], commands:[], hooks:[], sandbox:false}
  ')
  SF_TEST_MODEL=$(jq -cn --arg provider "${SF_TEST_PROVIDER:h}" '
    {provider:$provider,endpoint:"https://example.invalid/test",request:{model:"test-model"}}
  ')
  export SHELLFISH_MAX_REQUESTS_PER_TURN=8 SHELLFISH_MAX_TOOL_CALLS_PER_REQUEST=16
  export SHELLFISH_MAX_CAPTURE_KB=64
}

# Point the frozen profile at a copy of the bundled shell tool whose manifest
# FILTER edits. An optional RUN script replaces the tool's own.
sf_test_shell_tool() {
  local filter=$1 run=${2-} bundled=$ROOT/share/tools/shell
  local tool="$tmp/tools/shell"
  mkdir -p "$tool"
  cp -f "${run:-$bundled/run}" "$tool/run"
  jq "$filter" "$bundled/manifest.json" >"$tool/manifest.json"
  SF_TEST_PROFILE=$(jq -c --arg tool "$tool" '.tools=[$tool]' <<<"$SF_TEST_PROFILE")
}

# Declare LIFECYCLE in each hook folder's manifest and append them to the
# frozen profile's hooks.
sf_test_bind_hooks() {
  local lifecycle=$1 dir manifest
  shift
  for dir; do
    manifest=$(jq -c --arg on "$lifecycle" '. + {on:$on}' "$dir/manifest.json") &&
      print -r -- "$manifest" >|"$dir/manifest.json" || return
  done
  SF_TEST_PROFILE=$(jq -c '.hooks += $ARGS.positional' --args -- "$@" <<<"$SF_TEST_PROFILE")
}

# A hook folder with MANIFEST (default {}) and a run script read from stdin.
sf_test_hook() {
  local directory=$1 manifest=${2:-'{}'}
  mkdir -p "$directory"
  print -r -- "$manifest" >"$directory/manifest.json"
  cat >"$directory/run"
  chmod +x "$directory/run"
}

# For tests that invoke a bundled component directly.
sf_test_component_config() {
  local name=$1 session=$2
  head -n 1 -- "$session" | jq -c --arg name "$name" --slurpfile manifest "$ROOT/share/$name/manifest.json" '
    ($name | sub("^[^/]+/"; "")) as $key |
    (.profile.config // {} | if has($key) then .[$key] else {} end) as $override |
    if $override | type == "object" then ($manifest[0].config // {}) * $override
    else $override end
  '
}

sf_test_session() {
  local session=$1 cwd created header
  cwd=$(pwd -P)
  created=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
  header=$(print -rn -- "$SF_TEST_PROFILE" | jq -c --arg cwd "$cwd" --arg created "$created" \
    --argjson model "$SF_TEST_MODEL" \
    '{type:"session",format_version:1,cwd:$cwd,created:$created,profile:.,model:$model}')
  (umask 077; print -r -- "$header" >"$session")
}

sf_test_run() {
  local prompt=$1 session=$2 reply=${3-}
  {
    print -rn -- "$prompt" | jq -cRs '{type:"user",content:[{type:"text",text:.}]}'
    [[ -z $reply ]] || print -r -- "$reply"
  } | "$ROOT/bin/shellfish" run --jsonl --session "$session"
}

sf_test_model() {
  mkdir -p "$SF_TEST_CONFIG/models/${1:h}"
  print -r -- "$2" >"$SF_TEST_CONFIG/models/$1.jsonc"
}
