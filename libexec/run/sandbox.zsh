# Use the first selected sandbox that works here. Without one, the catalog
# still loads and only sandboxed calls fail.
sf_run_sandbox_load() {
  local config directory
  SF_RUN+=( sandbox_directory '' sandbox_error '' sandbox_capabilities '[]' )
  config=$(jq -c '.config // {}' <<<"$1") || { sf_fail 'cannot read sandbox config'; return; }
  for directory in ${(f)"$(jq -r '.[]' <<<"$SF_RUN[sandbox]")"}; do
    if sf_profile_sandbox "$directory" "$config"; then
      SF_RUN+=( "${reply[@]}" sandbox_directory "$directory" sandbox_error '' )
      return 0
    fi
    [[ -n $SF_RUN[sandbox_error] ]] || SF_RUN[sandbox_error]=$SF_ERROR
  done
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
