emulate -R zsh
setopt no_aliases no_bg_nice no_multios pipe_fail
zmodload -F zsh/files b:zf_rm

(( $+functions[sf_environment_load] )) || source "$SF_ROOT/lib/environment.zsh"
(( $+functions[sf_scratch] )) || source "$SF_ROOT/lib/scratch.zsh"
(( $+functions[sf_run_component_begin] )) || source "$SF_ROOT/libexec/run/component.zsh"

# Plan the matching lifecycle hooks.
sf_run_hook_project() {
  local lifecycle=$1 input=$2
  print -rn -- "$input" | sf_jq_fields -Rs --argjson model "$SF_RUN[model]" --argjson hooks "$SF_RUN[hooks]" \
    --arg lifecycle "$lifecycle" \
    --argjson max_capture "$SF_RUN[max_capture]" '
      include "lib/fields";
      include "lib/profile";
      def planned($input):
        .command[:-4] as $directory | .manifest as $manifest |
        if $manifest.match == null or ($input | test($manifest.match.pattern)) then
          # Use the configured hook name in model context.
          {template:$manifest.user_text, input:$input,
           script:.name,
           draft:({type:"_execution_start",lifecycle:$lifecycle,
             user_text:render_template($manifest.user_text; {input:$input})} +
             ($manifest | with_entries(select(.key == "user_preview_lines")))),
           max_capture:(if $manifest.max_capture_kb then $manifest.max_capture_kb * 1024
             else $max_capture end)} |
          [$directory, (.max_capture | tostring),
           (.draft | if .user_text == "" then "" else tojson end), tojson,
           ($manifest.config | tojson)]
        else [$directory, "", "", "", ""] end | .[] | field;
      . as $input |
      ($model.request.model | field),
      ($hooks[] | select(.manifest.on == $lifecycle) | planned($input)),
      ("ok" | field)
    '
}

# The last action wins. It is validated when the hook settles.
sf_run_hook_line() {
  local -a line
  sf_run_component_line "$1" action path reason content || return
  [[ -n $REPLY ]] || return 0
  line=( "${(@f)$(jq -c 'has("content"), del(.content)' <<<"$REPLY")}" ) || return
  if [[ $line[1] == true ]]; then
    sf_run_component_content "$REPLY" || return
  fi
  [[ $line[2] == '{}' ]] || control=$line[2]
}

sf_run_hook_complete() {
  local lifecycle=$1 outcome=$2 command=$3
  local -A settled
  print -rl -- "$SF_COMPONENT[values]" "$control" "$outcome" "${content[@]}" | sf_jq_fields -cs \
    --arg lifecycle "$lifecycle" --arg id "$SF_RUN[hook_id]" '
    include "lib/fields";
    include "lib/session";
    include "lib/profile";
    .[0] as $component | .[1] as $control | .[2] as $outcome | .[3:] as $content |
    ({user_prompt_submit:["deny","switch"],
      permission_request:["approve","deny"],pre_tool_use:["deny"],
      stop:["deny"]}[$lifecycle] // []) as $actions |
    if $control == {} or ($control | (.action | IN($actions[])) and
      if .action == "switch" then keys == ["action","path"] and
        (.path | nul_free_string and startswith("/"))
      elif (.action | IN("approve", "deny")) then keys == ["action"] or
        (keys == ["action","reason"] and (.reason | type == "string" and length <= 1000))
      else keys == ["action"] end) then . else error("invalid control") end |
    ($component.draft + {type:"hook_result", id:$id,
      user_text:render_template($component.template; $component + $outcome),
      model_content:([$outcome.output.stdout | select(. != "") |
        ("<context script=\"\($component.script | @html)\">\n" + . +
          (if endswith("\n") then "" else "\n" end) + "</context>") | text_part] + $content)} +
      (if $control.action == "deny" then $control else {} end) |
      with_entries(select(.value != "" and .value != [])) |
      if (has("user_text") or has("model_content") or has("action")) | not then entry("result"; "")
      elif canonical_hook_result then entry("result"; tojson)
      else error("invalid hook result") end,
      entry("model_feedback"; has("model_content") | tostring)),
    entry("action"; $control.action // ""), entry("reason"; $control.reason // ""),
    entry("path"; $control.path // ""),
    ("ok" | field)
  ' || { sf_fail "$lifecycle hook returned invalid control or result: $command"; return; }
  settled=( "${reply[@]}" )
  action=$settled[action] reason=$settled[reason] switch_path=$settled[path]
  if [[ -n $settled[result] ]]; then
    sf_run_append "$SF_COMPONENT[session]" "$settled[result]" || return
    (( SF_RUN[hook_id] += 1 ))
    [[ $settled[model_feedback] != true ]] || model_feedback=1
  fi
}

# Run hooks with the original input and arguments. A submission switch moves
# the remaining hooks to the derived session. Other actions end the list.
sf_run_hooks() {
  setopt local_options no_err_exit
  local -a watch=()
  if [[ $1 == --poll ]]; then watch=( "$1" "$2" ); shift 2; fi
  local hook_session=$1 lifecycle=$2 input_text=$3 turn_state=$4
  shift 4
  local command input config_dir directory error='' control action='' reason='' switch_path=''
  local draft
  local -a environment content plan
  local -A SF_COMPONENT=()
  integer i max_capture model_feedback=0 max_content=$SF_RUN[max_content] content_bytes=0

  reply=( action '' reason '' )
  [[ " $SF_RUN[lifecycles] " == *" $lifecycle "* ]] || return 0
  sf_run_hook_project "$lifecycle" "$input_text" || {
    sf_fail "cannot inspect $lifecycle hooks"
    return
  }
  plan=( "${reply[@]}" )
  (( ${#plan} > 1 )) || { reply=( action '' reason '' ); return 0; }
  sf_environment_load || return
  config_dir=$REPLY
  sf_scratch hook-input || { sf_fail "cannot prepare $lifecycle hook input"; return; }
  input=${REPLY:A}
  # Core values follow configured values so that they win.
  environment=(
    "${SF_ENVIRONMENT_VALUES[@]}"
    "SHELLFISH_SHARED_CONFIG=$SF_RUN[shared_config]"
    "SHELLFISH_MODEL=$plan[1]"
    "SHELLFISH_EXECUTABLE=$SF_ENTRY"
    "SHELLFISH_MODE=${SHELLFISH_MODE-}"
    "SHELLFISH_VERBOSE=${SHELLFISH_VERBOSE:-0}"
    "SHELLFISH_DIR=$config_dir"
    "SHELLFISH_SHARE_DIR=$SF_SHARE"
  )
  if [[ $lifecycle != session_start ]]; then
    environment+=( "SHELLFISH_TURN_ID=$SF_RUN[turn_id]" "SHELLFISH_TURN_STATE=$turn_state" )
  else
    environment=( -u SHELLFISH_TURN_ID -u SHELLFISH_TURN_STATE "${environment[@]}" )
  fi
  if ! print -rn -- "$input_text" >"$input"; then
    error="cannot prepare $lifecycle hook input"
  else
    for (( i = 2; i <= ${#plan}; i += 5 )); do
      command=$plan[i]
      [[ -d $command && -x $command/run ]] || {
        error="hook command is not executable: $command"
        break
      }
      [[ -n $plan[i+1] ]] || continue
      max_capture=$plan[i+1]
      draft=$plan[i+2]
      content=() content_bytes=0
      sf_scratch -d hook || { error='cannot prepare hook capture'; break; }
      directory=$REPLY
      control='{}'
      sf_run_component_begin "$hook_session" "$plan[i+3]"
      # The preceding hook only advanced the ID if it wrote a result.
      if [[ -n $draft ]] && ! sf_run_emit "{\"id\":\"$SF_RUN[hook_id]\",${draft#\{}"; then
        error='cannot emit hook draft'
      elif ! sf_run_component_execute "${watch[@]}" "$directory" "${SF_RUN[cwd]:A}" "$input" "$max_capture" \
          "$max_content" sf_run_hook_line /usr/bin/env "${environment[@]}" "SHELLFISH_MAX_CAPTURE_KB=$(( max_capture / 1024 ))" \
          "SHELLFISH_MAX_CONTENT_KB=$(( max_content / 1024 ))" \
          "SHELLFISH_CONFIG=$plan[i+4]" "SHELLFISH_SESSION=$hook_session" \
          "$command/run" "$@"; then
        error=$SF_ERROR
      else
        [[ $reply[1] != ok ]] || (( content_bytes <= max_content )) || reply[1]=overflow
        case $reply[1] in
          (cancelled) error="$lifecycle hook cancelled" ;;
          (interrupted)
            SF_RUN[signal_status]=$reply[2]
            error="cannot run $lifecycle hook" ;;
          (invalid) error="$lifecycle hook returned invalid control: $command" ;;
          (overflow) error="$lifecycle hook content exceeds content limit: $command" ;;
          (*)
            if (( reply[2] )); then
              error="$lifecycle hook failed with status $reply[2]: $command"
              [[ ! -s $directory/stderr ]] || error+=": $(<"$directory/stderr")"
            else
              sf_run_hook_complete "$lifecycle" "$REPLY" "$command" || error=$SF_ERROR
            fi ;;
        esac
      fi
      zf_rm -rf -- "$directory"
      if [[ -z $error && $action == switch ]]; then
        SF_COMPONENT=()
        sf_run_switch "$switch_path" || { error=$SF_ERROR; break; }
        hook_session=$session
        action=''
      fi
      [[ -z $error && -z $action ]] || break
    done
  fi
  zf_rm -f -- "$input"
  if [[ -z $error && $lifecycle == stop && $action == deny ]] &&
      (( ! model_feedback )); then
    error='stop hook denied without model feedback'
  fi
  [[ -z $error ]] || { sf_fail "$error"; return; }
  reply=( action "$action" reason "$reason" )
}
