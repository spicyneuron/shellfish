# Keep an unavailable sandbox in the catalog so only sandboxed calls fail.
sf_run_sandbox_load() {
  SF_RUN[sandbox_error]=''
  SF_RUN[sandbox_capabilities]='[]'
  if sf_profile_sandbox "$SF_RUN[sandbox_directory]" "$(jq -c '.config // {}' <<<"$1")"; then
    SF_RUN+=( "${reply[@]}" )
  else
    SF_RUN[sandbox_error]=$SF_ERROR
  fi
}

sf_run_sandbox_check() {
  [[ -z $SF_RUN[sandbox_error] ]] || { sf_fail "$SF_RUN[sandbox_error]"; return; }
  local missing
  missing=$(jq -rn --argjson rules "$SF_TOOL_PLAN[sandbox_rules]" \
    --argjson requested "$SF_TOOL_PLAN[access]" --argjson supports "$SF_RUN[sandbox_capabilities]" '
      [($rules, ($requested // {} | del(.unrestricted))) | to_entries[] |
        select(.value != [] and .value != false) | .key] | unique - $supports | join(", ")
    ') || { sf_fail 'cannot check sandbox capabilities'; return; }
  [[ -z $missing ]] || { sf_fail "sandbox component cannot enforce: $missing"; return; }
}

# Lifecycle scripts share private state across calls in this turn, not across
# processes opening the same transcript.
sf_run_sandbox_phase() {
  local phase=$1 script=$SF_RUN[sandbox_directory]/$1 capture detail
  local -A result
  [[ -x $script ]] || return 0
  sf_scratch -d sandbox-$phase || { sf_fail "cannot prepare sandbox $phase"; return; }
  capture=$REPLY
  {
    sf_process_run "$capture" "$sandbox_state" /dev/null "$SF_RUN[max_capture]" 0 : \
      env "SHELLFISH_CONFIG=$SF_RUN[sandbox_config]" "SHELLFISH_SHARED_CONFIG=$SF_RUN[shared_config]" \
      "$script" "$sandbox_state" "$SF_RUN[cwd]" || return
    result=( "${reply[@]}" )
    (( ! result[interrupted] )) || return $result[interrupted]
    if (( result[exit_code] )); then
      detail=$(<"$capture/stderr")
      [[ -n $detail ]] || detail=$(<"$capture/stdout")
      sf_fail "sandbox $phase failed (exit $result[exit_code])${detail:+: $detail}"
      return
    fi
  } always {
    zf_rm -rf -- "$capture"
  }
}

sf_run_sandbox_open() {
  [[ -z $sandbox_failure ]] || { sf_fail "$sandbox_failure"; return; }
  [[ -z $sandbox_state ]] || return 0
  sf_scratch -d sandbox || { sf_fail 'cannot prepare sandbox state'; return; }
  sandbox_state=$REPLY
  sf_run_sandbox_phase start || {
    local code=$?
    sandbox_failure=$SF_ERROR
    return $code
  }
}

sf_run_sandbox_close() {
  [[ -n $sandbox_state ]] || return 0
  {
    sf_run_sandbox_phase end || print -r -u2 -- "$SF_ERROR"
  } always {
    zf_rm -rf -- "$sandbox_state"
  }
}
