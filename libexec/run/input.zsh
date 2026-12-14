zmodload zsh/zselect

# Consume ready input in the turn owner. During a permission request, keep
# steers in order but let the reviewer and client settle access as before.
sf_run_input() {
  local line kind
  REPLY=''
  while (( ! input_closed )) && zselect -r 0 -t 0 >/dev/null 2>&1; do
    if ! IFS= read -r line; then input_closed=1; break; fi
    kind=$(sf_jq -ers '
      include "lib/session";
      if length != 1 then error("invalid input") else .[0] end |
      if canonical_user_message then "user"
      elif .type == "_tool_permission_response" then .type
      else error("invalid input") end
    ' <<<"$line" 2>/dev/null) || { sf_fail 'invalid turn input'; return 1; }
    if [[ $kind == user ]]; then
      # REPLY is this function's result, so measure in a scope of its own.
      () { local REPLY; sf_process_bytes "$1"; (( REPLY <= SF_RUN[max_content] )) } "$line" || {
        sf_fail 'user message exceeds content limit'
        return 1
      }
      # JSONL input may contain surrounding whitespace and is stored compactly.
      line=$(jq -c . <<<"$line") || return 1
      steering+=( "$line" )
    elif [[ -n ${1-} ]]; then
      REPLY=$line
      return 0
    fi
  done
}

sf_run_steering() {
  local record
  sf_run_input || return
  for record in "${steering[@]}"; do
    sf_run_append "$1" "$record" || return
  done
  REPLY=${#steering}
  steering=()
}
