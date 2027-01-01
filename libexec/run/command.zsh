#!/usr/bin/env zsh

source "${0:A:h}/bootstrap.zsh"
source "$SF_ROOT/libexec/run/turn.zsh"

sf_run_command_line() {
  sf_run_component_line --stage "$1" draft line fork path transcript || return
  [[ -n $REPLY ]] || return 0
  if [[ -n $control[kind] ]] || ! sf_jq_fields -r '
    include "lib/fields";
    include "lib/profile";
    include "lib/session";
    select(if has("draft") then .draft | nul_free_string else true end) |
    (del(.draft) | keys) as $keys |
    (if $keys == ["line"] and (.line | positive_integer) then {kind:"rewind",line}
     elif $keys == ["fork"] and (.fork | positive_integer) then {kind:"fork",line:.fork}
     elif $keys == ["path"] and (.path | nul_free_string and startswith("/")) then {kind:"path",path}
     elif $keys == ["transcript"] and .transcript == true then {kind:"transcript"}
     else empty end) + {draft:(.draft | tojson)} |
    (to_entries[] | entry(.key; .value | tostring)), ("ok" | field)
  ' <<<"$REPLY"; then
    SF_COMPONENT[error]=invalid
    return 1
  fi
  control=( "${reply[@]}" )
}

sf_run_command() {
  (( $# >= 2 )) || { sf_die 'usage: shellfish command SESSION NAME [ARGUMENTS]'; return 2; }
  local session name=$2 state input has_input=false cwd config record source child line update
  local -A plan SF_COMPONENT control
  integer has_context=0
  sf_session_select_path "$1" || return 1
  session=$REPLY
  shift 2
  input="$*"
  input=${input#${input%%[^[:space:]]*}}
  [[ -z $input ]] || has_input=true
  [[ -f $session && ! -L $session && -r $session ]] || { sf_die "invalid session: $session"; return 1; }
  sf_run_limits || { sf_die "$SF_ERROR"; return 1; }
  sf_scratch -d command || { sf_die 'cannot prepare command'; return 1; }
  state=$REPLY
  source=$state/source
  SF_RUN[jsonl]=1
  {
    # Commands read a fixed prefix. Only commands appending records need a
    # lock, so a submission hook can run a derivation.
    cat -- "$session" >"$source" && sf_run_inspect "$source" || { sf_die "cannot read session: $session"; return 1; }
    cwd=$SF_RUN[cwd]
    sf_run_reduce 'input as $profile | sandbox_view($profile; $tools; ($log | session_records | session_grants); {name:$sandbox,error:$error,capabilities:$capabilities}) | tojson | field' \
      --argjson capabilities "$SF_RUN[sandbox_capabilities]" \
      --arg sandbox "${SF_RUN[sandbox_directory]:t}" --arg error "$SF_RUN[sandbox_error]" \
      --rawfile log "$source" <<<"$SF_RUN[profile]" || { sf_die "$SF_ERROR"; return 1; }
    print -r -- "$reply[1]" >"$state/sandbox.json" || return 1
    sf_jq_fields -rn --arg name "$name" --argjson has_input "$has_input" --argjson list "$SF_RUN[commands]" \
      --argjson max_capture "$SF_RUN[max_capture]" '
      include "lib/fields";
      ($list | first(.[] | select(.name == $name or any(.manifest.aliases[]?; . == $name)))) as $cmd |
      $cmd.manifest as $m |
      entry("command"; $cmd.command),
      entry("config"; $m.config | tojson),
      entry("template"; $m.user_text // ""),
      entry("capture"; (($m.max_capture_kb // ($max_capture / 1024)) * 1024) | tostring),
      entry("catalog"; [$list[] | {name} + (.manifest | {aliases,arguments,description})] | tojson),
      entry("usage"; if ($m.arguments == null and $has_input) or ($m.requires_arguments and ($has_input | not))
        then "usage: /" + $cmd.name + (if $m.arguments then " " + $m.arguments else "" end)
        else "" end),
      ("ok" | field)
    ' || { sf_die "unknown command: $name"; return 2; }
    plan=( "${reply[@]}" )
    if [[ -n $plan[usage] ]]; then
      sf_run_emit "$(print -rn -- "$plan[usage]" | jq -cRs '{type:"_notice",user_text:.}')"
      return
    fi
    sf_environment_load || { sf_die "$SF_ERROR"; return 1; }
    config=$REPLY
    print -rn -- "$input" >"$state/input" && mkdir "$state/capture" || return 1
    sf_run_component_begin "$session" '{}'
    sf_run_component_execute "$state/capture" "${cwd:A}" "$state/input" "$plan[capture]" \
      "$SF_RUN[max_content]" sf_run_command_line env "${SF_ENVIRONMENT_VALUES[@]}" \
      "SHELLFISH_SESSION=$session" "SHELLFISH_CONFIG=$plan[config]" \
      "SHELLFISH_SHARED_CONFIG=$SF_RUN[shared_config]" \
      "SHELLFISH_COMMAND_STATE=$state" "SHELLFISH_COMMANDS=$plan[catalog]" \
      "SHELLFISH_EXECUTABLE=$SF_ENTRY" "SHELLFISH_SHARE_DIR=$SF_SHARE" "SHELLFISH_DIR=$config" \
      "SHELLFISH_MAX_CAPTURE_KB=$(( plan[capture] / 1024 ))" \
      "SHELLFISH_MAX_CONTENT_KB=$(( SF_RUN[max_content] / 1024 ))" \
      "$plan[command]" || { sf_die "$SF_ERROR"; return 1; }
    [[ $reply[1] == ok && $reply[2] == 0 ]] || {
      local detail=''
      if [[ $reply[1] == ok ]]; then
        detail=$(jq -r '.output.stderr' <<<"$REPLY")
      fi
      sf_die "${detail:-command failed: $name ($reply[1], $reply[2])}"
      return 1
    }
    record=$(sf_jq -ce --rawfile template <(print -rn -- "$plan[template]") \
      --rawfile input <(print -rn -- "$input") '
      include "lib/profile";
      {type:"command_context",
       model_content:(if .output.stdout == "" then [] else [{type:"text",text:.output.stdout}] end),
       user_text:(if $template == "" then .output.stderr else render_template($template; . + {input:$input}) end)}
    ' <<<"$REPLY") || return 1
    if [[ -n $control[kind] && -n $SF_COMPONENT[updates] ]]; then
      sf_die 'command cannot switch sessions and update state'
      return 1
    fi
    if [[ -n $control[kind] && $control[kind] != path ]]; then
      line=$(wc -l <"$source") || return 1
      case $control[kind] in
        fork|rewind)
          (( control[line] <= line )) || { sf_die 'invalid command cutoff'; return 1; }
          head -n "$control[line]" -- "$source" >"$state/derived" || return 1
          line=$control[line]
          [[ $control[kind] != fork ]] || line=null
          source=$state/derived
          ;;
        transcript)
          source=$state/derived
          sf_run_inspect "$source" || { sf_die 'invalid derived transcript'; return 1; }
          ;;
      esac
      sf_run_derive "$session" "$line" "$source" || { sf_die "$SF_ERROR"; return 1; }
      child=$REPLY
    elif [[ $control[kind] == path ]]; then
      child=$control[path]
      [[ ${child:h:A} == ${session:h:A} ]] || { sf_die 'command returned a session outside the source directory'; return 1; }
      sf_run_inspect "$child" || { sf_die "$SF_ERROR"; return 1; }
    fi
    if jq -e '.model_content != []' <<<"$record" >/dev/null; then
      has_context=1
    else
      record=$(jq -c 'select(.user_text != "") | {type:"_notice",user_text}' <<<"$record") || return 1
    fi
    if (( has_context )) || [[ -n $SF_COMPONENT[updates] ]]; then
      sf_run_lock "${child:-$session}" || return 1
      [[ -n $child ]] || cmp -s -- "$source" "$session" || { sf_die 'session changed during command'; return 1; }
      for update in ${(f)SF_COMPONENT[updates]}; do
        sf_run_append "$session" "$update" || { sf_die "$SF_ERROR"; return 1; }
      done
      if (( has_context )); then
        sf_session_append "${child:-$session}" "$record" || { sf_die "$SF_ERROR"; return 1; }
      fi
    fi
    if [[ -n $child ]]; then
      sf_run_emit "$(jq -c --arg path "$child" '
        {type:"_session_switch",path:$path} + (if . == null then {} else {draft:.} end)
      ' <<<"$control[draft]")" || return 1
    fi
    [[ -z $record ]] || sf_run_emit "$record"
  } always { zf_rm -rf -- "$state" }
}

trap 'exit 130' INT USR1
sf_run_command "$@"
