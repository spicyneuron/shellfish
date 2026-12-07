emulate -R zsh
setopt no_aliases no_bg_nice no_multios pipe_fail

source "$SF_ROOT/lib/profile.zsh"
source "$SF_ROOT/lib/session.zsh"

sf_run_create() {
  local requested_out='' source_session='' parent='' config session header cwd created window
  local -a forwarded=() excluded=()
  integer resolve_status=0 take=0

  while (( $# )); do
    case $1 in
      --session-out)
        [[ -z $requested_out ]] || { sf_die '--session-out may only be specified once'; return 2; }
        [[ -n $2 ]] || { sf_die '--session-out requires a nonempty path'; return 2; }
        requested_out=$2
        shift 2
        ;;
      --without-tool)
        [[ -n $2 ]] || { sf_die '--without-tool requires a tool name'; return 2; }
        excluded+=( "$2" )
        shift 2
        ;;
      --session-parent)
        [[ -n $2 ]] || { sf_die '--session-parent requires a path'; return 2; }
        parent=$2
        shift 2
        ;;
      --session-from)
        [[ -z $source_session ]] || { sf_die '--session-from may only be specified once'; return 2; }
        [[ -n $2 ]] || { sf_die '--session-from requires a nonempty path'; return 2; }
        source_session=$2
        shift 2
        ;;
      *)
        take=$(( ${SF_CREATE_OPTIONS[(Ie)$1]} ? 2 : 1 ))
        (( $# >= take )) || { sf_die "$1 requires a value"; return 2; }
        forwarded+=( "${@:1:$take}" )
        shift $take
        ;;
    esac
  done

  if [[ -n $source_session ]]; then
    (( ! ${#forwarded} )) || {
      sf_die 'profile overrides cannot be used with --session-from'
      return 2
    }
    sf_session_select_path "$source_session" || { sf_die "$SF_ERROR"; return 1; }
    parent=$REPLY
    sf_session_read_config "$REPLY" || { sf_die "$SF_ERROR"; return 1; }
    config=$REPLY
  else
    sf_profile_resolve_args "${forwarded[@]}" || {
      resolve_status=$?
      sf_die "$SF_ERROR"
      return $resolve_status
    }
    config=$REPLY
  fi
  if (( $#excluded )); then
    config=$(jq -c '
      $ARGS.positional as $names |
      .profile.tools |= map(select(split("/") | last | IN($names[]) | not)) |
      .profile.sandbox.tools |= with_entries(select(.key | IN($names[]) | not))
    ' --args "${excluded[@]}" <<<"$config") || return 1
  fi
  local provider window_command
  provider=$(jq -r .model.provider <<<"$config") || return 1
  window_command=$provider/context_window
  if [[ -z $source_session && -x $window_command && $(jq -r .model.context_window <<<"$config") == null ]]; then
    sf_provider_context_window "$window_command" "$SF_RUN[max_capture]" || return $?
    window=$REPLY
    if [[ $window != null ]]; then
      config=$(jq -c --argjson window "$window" '.model.context_window=$window' <<<"$config") || return 1
    fi
  fi
  local lineage=null
  if [[ -n $parent ]]; then
    sf_session_select_path "$parent" || return 1
    parent=$REPLY
    [[ -r $parent && -f $parent && ! -L $parent ]] || { sf_die "invalid parent: $parent"; return 1; }
    lineage=$(jq -cn --arg path "$parent" --argjson line "$(wc -l <"$parent")" '{path:$path,line:$line}') || return 1
  fi
  SF_RUN[profile]=$(jq -c '.profile' <<<"$config") &&
    SF_RUN[model]=$(jq -c '.model' <<<"$config") || { sf_die 'cannot read configuration'; return 1; }
  sf_run_components "$SF_RUN[profile]" || { sf_die "$SF_ERROR"; return 1; }
  # Grants are inert for tools whose manifest disables sandboxing.
  REPLY=$(jq -rn --argjson profile "$SF_RUN[profile]" --argjson tools "$SF_RUN[tools]" '
    [$tools[] | select(.manifest.sandbox | not) | .name] as $open |
    first($profile.sandbox.tools | keys[] | select(IN($open[])))
  ') || { sf_die 'cannot read configuration'; return 1; }
  [[ -z $REPLY ]] || { sf_die "sandbox grants name an unsandboxed tool: $REPLY"; return 1; }
  sf_session_select_path "$requested_out" || { sf_die "$SF_ERROR"; return 1; }
  session=$REPLY
  cwd=$(pwd -P) && created=$(date -u '+%Y-%m-%dT%H:%M:%SZ') || {
    sf_die 'cannot prepare session header'
    return 1
  }
  header=$(sf_jq -cne --argjson parent "$lineage" --arg cwd "$cwd" --arg created "$created" --arg share "$SF_SHARE" \
    --arg home "${HOME:+${HOME:A}}" --argjson config "$config" '
    include "lib/profile";
    {type:"session",format_version:1,cwd:($cwd | store_path(""; $home)),created:$created} +
      ($config | header_store($share; $home)) |
      if $parent == null then . else .parent = $parent end | select(canonical_session_header)
  ') || { sf_die 'cannot prepare session header'; return 1; }
  sf_run_lock "$session" || return 1
  (
    umask 077
    setopt no_clobber
    print -r -- "$header" >"$session"
  ) 2>/dev/null || {
    [[ ! -e $session && ! -L $session ]] || sf_die "session already exists: $session" || return 1
    sf_die "cannot create session: $session"
    return 1
  }

  SF_RUN[cwd]=$cwd
  SF_RUN[turn_id]=1
  SF_RUN[hook_id]=1
  if (( SF_RUN[jsonl] )); then
    sf_run_emit "$(jq -cn --arg path "$session" '{type:"_session_load",path:$path}')" || return 1
    sf_run_emit "$header" || return 1
  fi
  sf_run_hooks "$session" session_start '' '' || {
    (( ! SF_RUN[signal_status] )) || return $SF_RUN[signal_status]
    sf_die "$SF_ERROR"
    return 1
  }
  REPLY=$session
}
