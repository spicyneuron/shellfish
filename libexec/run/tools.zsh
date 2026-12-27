emulate -R zsh
setopt no_aliases no_bg_nice no_multios pipe_fail
zmodload -F zsh/files b:zf_rm

(( $+functions[sf_environment_load] )) || source "$SF_ROOT/lib/environment.zsh"
(( $+functions[sf_jq] )) || source "$SF_ROOT/lib/jq.zsh"
(( $+functions[sf_scratch] )) || source "$SF_ROOT/lib/scratch.zsh"
(( $+functions[sf_run_component_execute] )) || source "$SF_ROOT/libexec/run/component.zsh"

# The call being executed, as the turn's step planned it.
typeset -gA SF_TOOL_PLAN=()

sf_run_tool_refused() {
  local reason=$1 ran=${3:-false}
  integer exit_code=$2
  REPLY=$(print -rn -- "$reason" | jq -cRs --argjson ran "$ran" \
    --argjson exit_code "$exit_code" '
    {output:{stdout:.,stderr:.,exit_code:$exit_code},ran:$ran}
  ')
}

# Content parts accumulate for the result, within the content limit per call.
sf_run_tool_line() {
  sf_run_component_line "$1" content || return
  [[ -n $REPLY ]] || return 0
  sf_run_component_content "$REPLY"
}

# Replace each folder a call names with the files it may read there. Clears
# execution_input, with a refusal in REPLY, when there is nothing to read.
sf_run_tool_files() {
  local trees field target
  trees=$(jq -r '.[] | select(.tree and (.path | type == "string" and . != "" and
    (test("[[:cntrl:]]") | not))) | .field, .path' <<<"$SF_TOOL_PLAN[paths]") ||
    { sf_fail 'cannot read tool paths'; return; }
  for field target in ${(f)trees}; do
    [[ $target == /* ]] || target=$cwd/$target
    if [[ ! -f $target && ! -d $target || ! -r $target ]]; then
      sf_run_tool_refused "cannot read file or folder: $target" 2
      execution_input=''
      return 0
    fi
    execution_input=$(sf_run_path_files "${target#$cwd/}" $sandbox |
      jq -cRs --arg field "$field" --slurpfile input <(print -r -- "$execution_input") '
        . as $files | $input[0] | .[$field] = ($files | split("\u0000") | map(select(. != "")))') ||
      { sf_fail 'cannot list files'; return; }
  done
}

sf_run_tool_execute() {
  setopt local_options no_err_exit
  local session=$1 command=$SF_TOOL_PLAN[executable]
  local selected=$SF_TOOL_PLAN[environment]
  local config_dir
  local execution_input=$SF_TOOL_PLAN[execution_input] sandbox=$SF_TOOL_PLAN[sandbox]
  local cwd=$SF_RUN[cwd] capture stdin spec
  local temp_dir=${TMPDIR:-/tmp}
  local -a arguments content process_command
  integer max_capture=$SF_TOOL_PLAN[max_capture] max_content=$SF_RUN[max_content]
  integer content_bytes=0 sandbox_status=0

  if [[ $sandbox == true ]]; then
    sf_run_sandbox_open || sandbox_status=$?
    if (( sandbox_status )); then
      (( sandbox_status == 1 )) || return $sandbox_status
      sf_run_tool_refused "$SF_ERROR" 126
      return
    fi
  fi

  sf_run_tool_files || return
  [[ -n $execution_input ]] || return 0

  sf_environment_load "$selected" || return
  config_dir=$REPLY
  [[ -d $temp_dir ]] || { sf_fail 'temporary directory is unavailable'; return; }
  temp_dir=${temp_dir:A}
  sf_scratch tool-input || { sf_fail 'cannot prepare tool input'; return; }
  stdin=$REPLY
  print -r -- "$execution_input" >"$stdin" || {
    zf_rm -f -- "$stdin"
    sf_fail 'cannot prepare tool input'
    return
  }
  sf_scratch -d tool || {
    zf_rm -f -- "$stdin"
    sf_fail 'cannot prepare tool capture'
    return
  }
  capture=$REPLY
  {
  arguments=(
    "${SF_ENVIRONMENT_VALUES[@]}"
    "HOME=${HOME:-$cwd}" "PATH=$PATH" "TERM=${TERM:-dumb}"
    "LANG=${LANG:-C}" "SHELLFISH_DIR=$config_dir"
    "SHELLFISH_MAX_CAPTURE_KB=$(( max_capture / 1024 ))" "SHELLFISH_MAX_CONTENT_KB=$(( max_content / 1024 ))"
    "SHELLFISH_SESSION=$session"
    "SHELLFISH_SHARED_CONFIG=$SF_RUN[shared_config]"
    "SHELLFISH_EXECUTABLE=$SF_ENTRY" "SHELLFISH_SHARE_DIR=$SF_SHARE"
  )
  [[ -z ${LC_ALL-} ]] || arguments+=( "LC_ALL=$LC_ALL" )
  [[ -z ${LC_CTYPE-} ]] || arguments+=( "LC_CTYPE=$LC_CTYPE" )
  [[ -z ${XDG_CONFIG_HOME-} ]] || arguments+=( "XDG_CONFIG_HOME=$XDG_CONFIG_HOME" )
  arguments+=( "TMPDIR=$temp_dir" "TMPPREFIX=$temp_dir/zsh" )
  if [[ $sandbox == true ]]; then
    # The component receives host paths separately from the tool's stdin and fd 3.
    spec=$(jq -c --arg cwd "$cwd" --arg executable "${command:A}" \
      --argjson config "$SF_TOOL_PLAN[config]" \
      '{cwd:$cwd,executable:$executable,rules:.,config:$config}' <<<"$SF_TOOL_PLAN[sandbox_rules]") ||
      { sf_fail 'cannot prepare sandbox request'; return; }
    # A successful exec replaces the launcher and never runs its exit trap.
    process_command=( /usr/bin/env -i "${arguments[@]}" "SHELLFISH_CONFIG=$SF_RUN[sandbox_config]" /bin/sh -c '
      if [ -n "${BASH_VERSION-}" ]; then shopt -s execfail; fi
      trap '\''printf "cannot launch sandbox component: %s (exit %s)\n" "$1" "$?"'\'' 0
      exec "$@"
    ' --
      "$SF_RUN[sandbox_directory]/run" "$sandbox_state" "$spec" )
    cwd=$sandbox_state
  else
    process_command=( /usr/bin/env "${arguments[@]}" "SHELLFISH_CONFIG=$SF_TOOL_PLAN[config]" "$command" )
  fi
  sf_run_component_begin "$session" "$SF_TOOL_PLAN[component]"
  sf_run_component_start "$SF_TOOL_PLAN[component]" || {
    sf_fail 'cannot emit tool draft'
    return
  }
  sf_run_component_execute "$capture" "${cwd:A}" "${stdin:A}" "$max_capture" "$max_content" \
    sf_run_tool_line "${process_command[@]}" || return
  # Only a completed call can overflow, so interruption and invalid data win.
  [[ $reply[1] != ok ]] || (( content_bytes <= max_content )) || reply[1]=overflow
  case $reply[1] in
    (interrupted) return $reply[2] ;;
    (invalid) sf_run_tool_refused 'tool returned invalid control data' 1 true; return ;;
    (overflow) sf_run_tool_refused 'tool result exceeds content limit' 1 true; return ;;
  esac
  if (( $#content )); then
    REPLY=$(print -rl -- "$REPLY" "${content[@]}" | jq -cs '.[0] + {content:.[1:]}') ||
      { sf_fail 'cannot decode tool content'; return; }
  fi
  } always {
    zf_rm -rf -- "$capture"
    zf_rm -f -- "$stdin"
  }
}

sf_run_tool_complete() {
  print -rl -- "$SF_TOOL_PLAN[component]" "$SF_TOOL_PLAN[request]" "$1" | sf_run_reduce '
    input as $component | input as $request | input as $outcome |
    entry("result"; tool_result($component; $outcome) | tojson),
    entry("post_request"; $request + {tool_response:$outcome.output} | tojson)
  ' ||
    { sf_fail "cannot finish tool result: $SF_TOOL_PLAN[name]"; return; }
}
