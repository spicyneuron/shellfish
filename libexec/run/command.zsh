sf_run_command_line() {
  if [[ $control != '{}' ]]; then
    SF_COMPONENT[error]=invalid
    return 1
  fi
  control=$(sf_jq -ces '
    include "lib/session";
    select(length == 1) | .[0] | objects |
    select(if has("draft") then .draft | nul_free_string else true end) |
    select((del(.draft) | keys) as $keys |
      if $keys == ["line"] then .line | type == "number" and floor == . and . >= 1
      elif $keys == ["path"] then .path | nul_free_string and startswith("/")
      elif $keys == ["transcript"] then .transcript == true
      elif $keys | IN(["profile"], ["model"], ["model","profile"]) then
        all(.profile?, .model?; . == null or type == "object") and any(.profile, .model; type == "object")
      else false end)
  ' <<<"$1" 2>/dev/null) || { SF_COMPONENT[error]=invalid; return 1; }
}

sf_run_command() {
  (( $# >= 2 )) || { sf_die 'usage: shellfish command SESSION NAME [ARGUMENTS]'; return 2; }
  local session name=$2 control='{}' state input cwd config record source child line
  local -A plan SF_COMPONENT
  sf_session_select_path "$1" || return 1
  session=$REPLY
  shift 2
  input="$*"
  input=${input#${input%%[^[:space:]]*}}
  [[ -f $session && ! -L $session && -r $session ]] || { sf_die "invalid session: $session"; return 1; }
  sf_run_limits || { sf_die "$SF_ERROR"; return 1; }
  sf_scratch -d command || { sf_die 'cannot prepare command'; return 1; }
  state=$REPLY
  source=$state/source
  SF_RUN[jsonl]=1
  {
    # Derivations use a fixed prefix. Only commands appending context need to
    # lock the source, so a submission hook can run a derivation.
    cat -- "$session" >"$source" && sf_run_inspect "$source" || { sf_die "cannot read session: $session"; return 1; }
    cwd=$SF_RUN[cwd]
    sf_jq_fields -rn --arg name "$name" --arg input "$input" --argjson list "$SF_RUN[commands]" \
      --argjson max_capture "$SF_RUN[max_capture]" '
      include "lib/fields";
      ($list | first(.[] | select(.name == $name or any(.manifest.aliases[]?; . == $name)))) as $cmd |
      $cmd.manifest as $m |
      entry("command"; $cmd.command),
      entry("template"; $m.user_text // ""),
      entry("capture"; (($m.max_capture_kb // ($max_capture / 1024)) * 1024) | tostring),
      entry("catalog"; [$list[] | {name} + (.manifest | {aliases,arguments,description})] | tojson),
      entry("usage"; if ($m.arguments == null and $input != "") or ($m.requires_arguments and $input == "")
        then "usage: /" + $cmd.name + (if $m.arguments then " " + $m.arguments else "" end)
        else "" end),
      ("ok" | field)
    ' || { sf_die "unknown command: $name"; return 2; }
    plan=( "${reply[@]}" )
    if [[ -n $plan[usage] ]]; then
      sf_run_emit "$(jq -cn --arg text "$plan[usage]" '{type:"_notice",user_text:$text}')"
      return
    fi
    sf_environment_load || { sf_die "$SF_ERROR"; return 1; }
    config=$REPLY
    print -rn -- "$input" >"$state/input" && mkdir "$state/capture" || return 1
    sf_run_component_begin "$session" '{}'
    sf_run_component_execute "$state/capture" "${cwd:A}" "$state/input" "$plan[capture]" \
      "$SF_RUN[max_content]" sf_run_command_line env "${SF_ENVIRONMENT_VALUES[@]}" \
      "SHELLFISH_SESSION=$session" "SHELLFISH_CONFIG=$SF_RUN[config]" \
      "SHELLFISH_COMMAND_STATE=$state" "SHELLFISH_COMMANDS=$plan[catalog]" \
      "SHELLFISH_EXECUTABLE=$SF_ENTRY" "SHELLFISH_SHARE_DIR=$SF_SHARE" "SHELLFISH_DIR=$config" \
      "SHELLFISH_MAX_CAPTURE_KB=$(( plan[capture] / 1024 ))" \
      "SHELLFISH_MAX_CONTENT_KB=$(( SF_RUN[max_content] / 1024 ))" \
      "$plan[command]" || { sf_die "$SF_ERROR"; return 1; }
    [[ $reply[1] == ok && $reply[2] == 0 ]] || {
      sf_die "command failed: $name ($reply[1], $reply[2])"
      return 1
    }
    record=$(sf_jq -ce --arg template "$plan[template]" --arg input "$input" '
      include "lib/profile";
      {type:"command_context",
       model_content:(if .output.stdout == "" then [] else [{type:"text",text:.output.stdout}] end),
       user_text:(if $template == "" then .output.stderr else render_template($template; . + {input:$input}) end)}
    ' <<<"$REPLY") || return 1
    if [[ $control != '{}' ]]; then
      line=$(wc -l <"$source") || return 1
      if [[ $(jq 'has("line")' <<<"$control") == true ]]; then
        integer cutoff
        cutoff=$(jq -er --argjson end "$line" '
          .line | select(. <= $end)
        ' <<<"$control") || { sf_die 'invalid command cutoff'; return 1; }
        head -n "$cutoff" -- "$source" >"$state/derived" || return 1
        sf_run_derive "$session" "$cutoff" "$state/derived" || { sf_die "$SF_ERROR"; return 1; }
        child=$REPLY
      elif [[ $(jq 'has("profile") or has("model")' <<<"$control") == true ]]; then
        config=$(jq -c --argjson profile "$SF_RUN[profile]" --argjson model "$SF_RUN[model]" \
          '{profile:(.profile // $profile),model:(.model // $model)}' <<<"$control") || return 1
        sf_run_derive "$session" "$line" "$source" "$config" || { sf_die "$SF_ERROR"; return 1; }
        child=$REPLY
      elif [[ $(jq 'has("transcript")' <<<"$control") == true ]]; then
        sf_run_inspect "$state/derived" || { sf_die 'invalid derived transcript'; return 1; }
        sf_run_derive "$session" "$line" "$state/derived" || { sf_die "$SF_ERROR"; return 1; }
        child=$REPLY
      else
        child=$(jq -r .path <<<"$control") || return 1
        sf_run_inspect "$child" || { sf_die "$SF_ERROR"; return 1; }
        [[ $(head -n 1 "$child" | jq -r .parent.path) == "$session" ]] || {
          sf_die 'command did not return a child session'
          return 1
        }
      fi
    fi
    if jq -e '.model_content != []' <<<"$record" >/dev/null; then
      sf_run_lock "${child:-$session}" || return 1
      [[ -n $child ]] || cmp -s -- "$source" "$session" || { sf_die 'session changed during command'; return 1; }
      sf_session_append "${child:-$session}" "$record" || { sf_die "$SF_ERROR"; return 1; }
    else
      record=$(jq -c 'select(.user_text != "") | {type:"_notice",user_text}' <<<"$record") || return 1
    fi
    if [[ -n $child ]]; then
      sf_run_emit "$(jq -c --arg path "$child" '{type:"_session_switch",path:$path} + ({draft} | with_entries(select(.value != null)))' <<<"$control")" || return 1
    fi
    [[ -z $record ]] || sf_run_emit "$record"
  } always { zf_rm -rf -- "$state" }
}
