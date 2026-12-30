# Publish a complete child without ever opening a published file for writing.
sf_run_derive() {
  local origin=$1 line=$2 source=$3 prefix='' child temp header created
  local name=${origin:t}
  [[ $line != null && $name == .* ]] && prefix=".${${name#.}%%.*}."
  child="$origin:h/$prefix$(date -u '+%Y%m%dT%H%M%SZ')-${sysparams[pid]}-$RANDOM$RANDOM.jsonl"
  IFS= read -r header <"$source" && created=$(date -u '+%Y-%m-%dT%H:%M:%SZ') || return 1
  temp=$(mktemp "$child:h/.derived.XXXXXX") || return 1
  {
    sf_jq -ce --arg path "$origin" --argjson line "$line" --arg created "$created" \
      '
      include "lib/profile";
      .created = $created | del(.parent) |
      if $line == null then . else .parent = {path:$path,line:$line} end |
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

# Change the enclosing turn's session while holding both locks.
sf_run_switch() {
  local child=$1 old_lock=$SF_RUN_LOCK_FD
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
  session=$child
  sf_run_emit "$(jq -cn --arg path "$child" '{type:"_session_switch",path:$path}')" || return
  sf_run_recover "$session"
}
