zmodload zsh/datetime
zmodload zsh/zselect
typeset -ri SF_PERMISSION_SECONDS=120

# Poll client input, then apply the default once its countdown ends. These
# locals belong to sf_run_permission, and review hooks poll through it too.
sf_run_permission_poll() {
  local response choice
  (( ! SF_RUN[write_failed] )) || { permission_error='session writing has stopped'; return 1; }
  while true; do
    sf_run_input permission || { permission_error=$SF_ERROR; return 1; }
    response=$REPLY
    [[ -n $response ]] || break
    choice=$(jq -r --arg id "$permission_id" --argjson access "$SF_TOOL_PLAN[access]" '
      if type == "object" and .type == "_tool_permission_response" and
        (.id | type == "string") and (.decision | IN("approve", "approve_session", "deny", "hold"))
      then if .id != $id then ""
        elif .decision == "approve_session" and ($access.unrestricted // false) then error
        else .decision end
      else error end
    ' <<<"$response" 2>/dev/null) || { permission_error='invalid permission response'; return 1; }
    case $choice in
      (hold)
        permission_held=1
        sf_run_permission_countdown deny '' "$SF_PERMISSION_SECONDS" || return 1 ;;
      (approve|approve_session|deny)
        permission_decision=$choice
        [[ $choice != deny ]] || permission_reason='sandbox access denied by user'
        return 1 ;;
    esac
  done
  (( ! SF_RUN[signal_status] )) || { permission_error='permission request interrupted'; return 1; }
  (( EPOCHREALTIME >= permission_deadline )) || return 0
  permission_decision=$permission_default
  permission_reason=${permission_default_reason:-sandbox access approval timed out}
  return 1
}

# Apply DEFAULT with REASON after SECONDS unless the client answers first.
sf_run_permission_countdown() {
  permission_default=$1 permission_default_reason=$2
  (( permission_deadline = EPOCHREALTIME + $3 ))
  sf_run_emit "$(jq -cn --arg id "$permission_id" --arg decision "$1" --argjson timeout "$3" '
    {type:"_tool_permission_update",id:$id,decision:$decision,timeout:$timeout}')" ||
    { permission_error='cannot emit permission update'; return 1; }
}

# The client and review hooks race under one countdown. It starts on deny,
# switches to a reviewer verdict for ten seconds, and returns to deny for the
# full timeout once the user takes control. A client answer always applies at
# once and cancels unfinished hooks.
sf_run_permission() {
  local session=$1 turn_state=$2 permission_id='' permission_decision=''
  local permission_reason='' permission_error='' permission_default=deny
  local permission_default_reason='' request
  float permission_deadline=$(( EPOCHREALTIME + SF_PERMISSION_SECONDS ))
  integer permission_held=0 reviewing=0
  local -A review
  (( SF_RUN[permission_count] += 1 ))
  permission_id="permission_$SF_RUN[permission_count]"
  [[ " $SF_RUN[lifecycles] " != *' permission_request '* ]] || reviewing=1
  # Reviewers judge the same resolved access the client shows.
  request=$(jq -c --argjson access "$SF_TOOL_PLAN[access]" \
    --rawfile reason <(print -rn -- "$SF_TOOL_PLAN[permission_reason]") \
    '.sandbox_access = $access + {reason:$reason}' <<<"$SF_TOOL_PLAN[request]") ||
    { sf_fail 'cannot prepare permission request'; return; }
  sf_run_emit "$(jq -c --arg id "$permission_id" --arg name "$SF_TOOL_PLAN[name]" \
    --rawfile reason <(print -rn -- "$SF_TOOL_PLAN[permission_reason]") \
    --argjson access "$SF_TOOL_PLAN[access]" --argjson reviewing $reviewing \
    --argjson timeout "$SF_PERMISSION_SECONDS" '
      {type:"_tool_permission_request",id:$id,tool:{name:$name,input:.},
       access:$access,reason:$reason,timeout:$timeout,reviewing:($reviewing == 1)}
    ' <<<"$SF_TOOL_PLAN[execution_input]")" || return 1
  {
    if (( reviewing )) && sf_run_permission_poll; then
      if sf_run_hooks --poll sf_run_permission_poll "$session" permission_request \
          "$request" "$turn_state" "$SF_TOOL_PLAN[name]" "$SF_TOOL_PLAN[id]"; then
        review=( "${reply[@]}" )
      elif [[ -z $permission_decision && -z $permission_error ]]; then
        (( ! SF_RUN[signal_status] && ! SF_RUN[write_failed] )) || permission_error=$SF_ERROR
        review=( action '' reason 'Review failed; waiting for your decision.' )
      fi
      # An answer that arrived with the verdict still wins.
      if [[ -z $permission_decision && -z $permission_error ]] && sf_run_permission_poll; then
        [[ $review[action] != deny || -n $review[reason] ]] ||
          review[reason]='sandbox access denied by permission_request hook'
        sf_run_emit "$(print -rn -- "$review[reason]" |
          jq -cRs --arg id "$permission_id" --arg decision "$review[action]" '
            {type:"_tool_permission_review",id:$id,decision:$decision,reason:.}')" ||
          permission_error='cannot emit permission review'
        if [[ -n $review[action] && -z $permission_error ]] && (( ! permission_held )); then
          sf_run_permission_countdown "$review[action]" "$review[reason]" 10
        fi
      fi
    fi
    while [[ -z $permission_decision && -z $permission_error ]]; do
      sf_run_permission_poll || break
      if (( input_closed )); then
        permission_decision=$permission_default
        permission_reason=${permission_default_reason:-no client to approve sandbox access}
        break
      fi
      zselect -t 10 2>/dev/null || true
    done
  } always {
    sf_run_emit "$(jq -cn --arg id "$permission_id" '{type:"_tool_permission_end",id:$id}')" ||
      permission_error='cannot end permission request'
  }
  (( ! SF_RUN[signal_status] )) || return $SF_RUN[signal_status]
  [[ -z $permission_error ]] || { sf_fail "$permission_error"; return; }
  reply=( "$permission_decision" "$permission_reason" )
}

# Settle what a call must ask for. Its named paths and any requested access
# are checked first. A call the sandbox cannot confine asks to run outside it.
sf_run_access_prepare() {
  [[ $(jq -r '.unrestricted // false' <<<"$SF_TOOL_PLAN[access]") != true ]] || return 0
  local decoded kind origin entry
  local -A needed=( read '' write '' )
  integer code
  sf_run_path_rules || return
  decoded=$(jq -r --argjson access "$SF_TOOL_PLAN[access]" '
    [($access // {} | {read,write} | to_entries[] | .key as $kind | .value[]? | [$kind, "asked", .]),
     (to_entries[] | [.key, "named", .value.path])] |
    if all(.[]; .[2] | type == "string" and . != "" and (test("[[:cntrl:]]") | not))
    then .[][] else "invalid" end
  ' <<<"$SF_TOOL_PLAN[paths]") || { sf_fail 'cannot read requested paths'; return; }
  if [[ $decoded == invalid ]]; then
    SF_TOOL_PLAN+=( access_status invalid permission_reason 'the call needs a valid path to check' )
    return 0
  fi
  for kind origin entry in ${(f)decoded}; do
    if [[ $origin == asked ]]; then
      case $entry in
        ('~') entry=$HOME ;;
        ('~/'*) entry=$HOME/${entry#\~/} ;;
      esac
    fi
    sf_run_path_check $kind "$entry" && continue
    code=$?
    if (( code == 2 )); then
      SF_TOOL_PLAN+=( access_status invalid
        permission_reason "$kind access to $entry is protected by the sandbox rules" )
      return 0
    fi
    # Sandboxes can only open a new file through a folder that exists.
    if [[ $kind == write && $origin == named ]]; then
      until [[ -e $REPLY ]]; do REPLY=${REPLY:h}; done
    fi
    needed[$kind]+=$REPLY$'\n'
  done
  sf_jq_fields -n --argjson access "$SF_TOOL_PLAN[access]" --argjson rules "$SF_TOOL_PLAN[sandbox_rules]" \
    --argjson paths "$SF_TOOL_PLAN[paths]" --argjson supports "$SF_RUN[sandbox_capabilities]" \
    --arg read "$needed[read]" --arg write "$needed[write]" '
    include "lib/fields";
    def paths: split("\n") | map(select(. != "")) | unique;
    ($write | paths) as $write |
    {read:([$read | paths[] | select(. as $path | any($write[]; . as $grant |
       $path == $grant or ($path | startswith(($grant | rtrimstr("/")) + "/"))) | not)]), $write,
     domains:[$access.domains[]? | . as $target | select(any($rules.domains[]; . as $grant |
       . == "*" or . == $target or (startswith("*.") and ($target | endswith($grant[1:])))) | not)]} |
    ([($rules, .) | to_entries[] | select(.value != [] and .value != false) | .key] +
      if $paths == {} then ["processes"] else [] end - $supports) as $missing |
    entry("access"; if $missing != [] then {unrestricted:true} else . end | tojson),
    entry("missing"; $missing | unique | join(", ")),
    entry("empty"; all(.[]; . == []) | tostring),
    ("ok" | field)
  ' || { sf_fail 'cannot inspect sandbox access'; return; }
  local -A settled=( "${reply[@]}" )
  if [[ -z $settled[missing] && $settled[empty] == true ]]; then
    [[ $SF_TOOL_PLAN[access_status] == none ]] || SF_TOOL_PLAN[access_status]=covered
    return 0
  fi
  if [[ -n $settled[missing] ]]; then
    entry="The ${SF_RUN[sandbox_directory]:t} sandbox cannot confine this call."
    SF_TOOL_PLAN[permission_reason]=$entry${SF_TOOL_PLAN[permission_reason]:+ $SF_TOOL_PLAN[permission_reason]}
  elif [[ -z $SF_TOOL_PLAN[permission_reason] ]]; then
    SF_TOOL_PLAN[permission_reason]="This path is outside the tool's access."
  fi
  SF_TOOL_PLAN+=( access "$settled[access]" access_status pending )
  SF_TOOL_PLAN[component]=$(jq -c '.draft.sandbox_access = "requested"' <<<"$SF_TOOL_PLAN[component]") ||
    { sf_fail 'cannot prepare sandbox access request'; return; }
}

# Extend this call and keep its access when approved for the session.
sf_run_access_grant() {
  local session=$1 authorization=$2
  local -A grant
  sf_run_reduce '
    ($grants | with_entries(.value = ((.value + $access[.key]) | unique))) as $next |
    if ($next | canonical_sandbox_grants) then
      entry("sandbox_rules"; $rules | add_sandbox_grants($access) | tojson),
      entry("record"; {type:"state_update",name:("sandbox/" + $name),value:$next} | tojson)
    else error("invalid sandbox grant") end
  ' --argjson grants "$SF_TOOL_PLAN[grants]" --argjson access "$SF_TOOL_PLAN[access]" \
    --argjson rules "$SF_TOOL_PLAN[sandbox_rules]" --arg name "$SF_TOOL_PLAN[name]" ||
    { sf_fail 'cannot resolve sandbox access'; return; }
  grant=( "${reply[@]}" )
  SF_TOOL_PLAN[sandbox_rules]=$grant[sandbox_rules]
  [[ $authorization != session ]] || sf_run_append "$session" "$grant[record]"
}

# reply holds none or the settled access, followed by any refusal outcome.
sf_run_authorize() {
  local session=$1 turn_state=$2 authorization outcome=''
  [[ $SF_TOOL_PLAN[sandbox] == true ]] || { reply=( none ); return 0; }
  if [[ -n $SF_RUN[sandbox_error] ]]; then
    SF_TOOL_PLAN+=( access_status invalid permission_reason "$SF_RUN[sandbox_error]" )
  elif [[ $SF_TOOL_PLAN[access_status] != invalid ]]; then
    sf_run_access_prepare || return 1
  fi
  case $SF_TOOL_PLAN[access_status] in
    (none) reply=( none ); return 0 ;;
    (invalid)
      sf_run_tool_refused "$SF_TOOL_PLAN[permission_reason]" 126
      reply=( denied "$REPLY" )
      return 0 ;;
  esac
  if [[ $SF_TOOL_PLAN[access_status] == covered ]]; then
    authorization=session
  else
    sf_run_component_start "$SF_TOOL_PLAN[component]" ||
      { sf_fail 'cannot emit tool draft'; return; }
    sf_run_permission "$session" "$turn_state" || return 1
    case $reply[1] in
      (approve) authorization=approved ;;
      (approve_session) authorization=session ;;
      (deny)
        authorization=denied
        sf_run_tool_refused "$reply[2]" 126
        outcome=$(jq -c '.output.stdout |= "<sandbox_notice>\nSandbox access denied. The tool was not run.\nReason: \(.)\n</sandbox_notice>"' <<<"$REPLY") ||
          { sf_fail 'cannot decode tool result'; return; } ;;
    esac
    if [[ $authorization != denied ]]; then
      if [[ $(jq -r '.unrestricted // false' <<<"$SF_TOOL_PLAN[access]") == true ]]; then
        SF_TOOL_PLAN[sandbox]=false
      else
        sf_run_access_grant "$session" "$authorization" || return 1
      fi
    fi
  fi
  SF_TOOL_PLAN[component]=$(jq -c --arg authorization "$authorization" '
    .draft.sandbox_access = $authorization
  ' <<<"$SF_TOOL_PLAN[component]") ||
    { sf_fail 'cannot settle sandbox access request'; return; }
  reply=( "$authorization" "$outcome" )
}
