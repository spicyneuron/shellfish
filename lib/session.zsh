emulate -R zsh
setopt no_aliases no_bg_nice no_multios pipe_fail
zmodload -F zsh/files b:zf_rm

# Where sessions live and how records are appended.

(( $+functions[sf_environment_dir] )) || source "$SF_ROOT/lib/environment.zsh"

sf_session_directory() {
  local LC_ALL=C root cwd scope
  setopt local_options extended_glob
  sf_environment_dir || return
  root=$REPLY/sessions
  cwd=$(pwd -P) || {
    sf_fail 'cannot resolve the working directory'
    return
  }
  scope=${cwd//[^A-Za-z0-9]##/_}
  REPLY="$root/$scope"
}

# An empty request names a new session in the current project's directory.
sf_session_select_path() {
  local requested=${1-} directory created
  if [[ -n $requested ]]; then
    [[ $requested == /* ]] || requested="$PWD/$requested"
    REPLY=${requested:a}
    return
  fi

  sf_session_directory || return
  directory=$REPLY
  mkdir -p "$directory" && chmod 700 "$directory" || {
    sf_fail "cannot prepare session directory: $directory"
    return
  }
  created=$(date -u '+%Y%m%dT%H%M%SZ') || {
    sf_fail 'cannot timestamp session'
    return
  }
  REPLY="$directory/$created-${sysparams[pid]}-$RANDOM$RANDOM.jsonl"
}

(( $+functions[sf_jq] )) || source "$SF_ROOT/lib/jq.zsh"

# The session's {profile, model} with absolute paths.
sf_session_read_config() {
  local session_path=$1 header
  [[ -f $session_path && ! -L $session_path && -r $session_path ]] || {
    sf_fail "invalid session path: $session_path"
    return
  }
  IFS= read -r header <"$session_path" || {
    sf_fail "cannot read session header: $session_path"
    return
  }
  REPLY=$(sf_jq -cnce --argjson header "$header" --arg share "$SF_SHARE" \
      --arg home "${HOME:+${HOME:A}}" '
    include "lib/profile";
    $header | select(canonical_session_header) | header_expand($share; $home) | {profile, model}
  ' 2>/dev/null) || {
    sf_fail "cannot read session header: $session_path"
    return
  }
}

sf_session_append() {
  local session_path=$1 record=$2
  if ! print -r -- "$record" >>"$session_path"; then
    sf_fail "cannot append session record: $session_path"
    return
  fi
}
