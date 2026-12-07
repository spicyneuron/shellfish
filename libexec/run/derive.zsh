# Publish a complete child without ever opening a published file for writing.
sf_run_derive() {
  local parent=$1 line=$2 source=$3 config=${4:-null} child temp header created
  child="$parent:h/$(date -u '+%Y%m%dT%H%M%SZ')-${sysparams[pid]}-$RANDOM$RANDOM.jsonl"
  IFS= read -r header <"$source" && created=$(date -u '+%Y-%m-%dT%H:%M:%SZ') || return 1
  temp=$(mktemp "$child:h/.derived.XXXXXX") || return 1
  {
    sf_jq -ce --arg path "$parent" --argjson line "$line" --arg created "$created" \
      --argjson config "$config" --arg share "$SF_SHARE" --arg home "${HOME:+${HOME:A}}" '
      include "lib/profile";
      .created = $created | .parent = {path:$path,line:$line} |
      if $config == null then . else . + ($config | header_store($share; $home)) end |
      select(canonical_session_header)
    ' <<<"$header" >"$temp" &&
      tail -n +2 -- "$source" >>"$temp" &&
      ln -- "$temp" "$child" || {
        sf_fail "cannot create derived session: $child"
        return 1
      }
  } always { zf_rm -f -- "$temp" }
  REPLY=$child
}

# Change the turn's owner while holding both locks. The new file may contain
# pending work that belongs to this turn, not to recovery.
sf_run_switch() {
  local child=$1 old_lock=$SF_RUN_LOCK_FD turn=$SF_RUN[turn_id]
  [[ $child != "$session" && -f $child && ! -L $child &&
      $(head -n 1 "$child" | jq -r .parent.path) == "$session" ]] || {
    sf_fail "cannot switch to unrelated session: $child"
    return
  }
  sf_run_lock "$child" || { SF_RUN_LOCK_FD=$old_lock; sf_fail "cannot lock derived session: ${child}"; return; }
  if ! sf_run_inspect "$child"; then
    zsystem flock -u "$SF_RUN_LOCK_FD"
    SF_RUN_LOCK_FD=$old_lock
    return 1
  fi
  zsystem flock -u "$old_lock"
  [[ $SF_RUN_STEP[pending] != true ]] || SF_RUN[turn_id]=$turn
  session=$child
  sf_run_emit "$(jq -cn --arg path "$child" '{type:"_session_switch",path:$path}')"
}
