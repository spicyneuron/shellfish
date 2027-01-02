emulate -R zsh
setopt no_aliases no_multios pipe_fail

(( $+functions[sf_process_run] )) || source "$SF_ROOT/lib/process.zsh"

typeset -gA SF_COMPONENT=()

# COMPONENT holds the template, the input, and the preview a client shows while the
# component runs. A preview with no text claims no row.
sf_run_component_begin() {
  SF_COMPONENT=( session "$1" values "$2" error '' )
}

sf_run_component_start() {
  local draft
  draft=$(jq -c '.draft | select(.user_text != "")' <<<"$1") || return 1
  [[ -z $draft ]] || sf_run_emit "$draft"
}

# One fd 3 line. State updates commit immediately unless the caller stages them.
# Additional allowed keys return unvalidated in REPLY.
sf_run_component_line() {
  local record
  local -A line
  integer stage=0
  if [[ $1 == --stage ]]; then stage=1; shift; fi
  [[ -z $SF_COMPONENT[error] ]] || return 1
  sf_jq_fields -cR --argjson stage "$stage" '
      include "lib/fields";
      include "lib/session";
      (try fromjson catch null) as $line |
      if $line | type == "object" and
        ((keys - ["state_update"] - $ARGS.positional) | length == 0) and
        ((has("state_update") | not) or (.state_update | type == "array" and
          all(.[]; type == "object" and
            ($stage == 1 or (.name | sandbox_state_name | not)) and
            ({type:"state_update"} + . | canonical_state_update))))
      then
        entry("state_updates"; [$line.state_update[]? | {type:"state_update"} + . | tojson] |
          join("\n")),
        entry("rest"; $line | del(.state_update) | if . == {} then "" else tojson end),
        ("ok" | field)
      else error("invalid component line") end
    ' --args "${@:2}" <<<"$1" || { SF_COMPONENT[error]=invalid; return 1; }
  line=( "${reply[@]}" )
  if (( stage )); then
    [[ -z $line[state_updates] ]] || SF_COMPONENT[updates]+="$line[state_updates]"$'\n'
  else
    for record in ${(f)line[state_updates]}; do
      sf_run_append "$SF_COMPONENT[session]" "$record" ||
        { SF_COMPONENT[error]=$SF_ERROR; return 1; }
    done
  fi
  REPLY=$line[rest]
}

# Content accumulates within one component's model-content budget.
sf_run_component_content() {
  local parts
  integer bytes
  sf_process_bytes "$1"
  bytes=$REPLY
  (( (content_bytes += bytes) <= max_content )) || return 0
  parts=$(sf_jq -c '
    include "lib/session";
    if .content | type == "array" and length > 0 and all(.[]; canonical_content_part)
    then .content[] else error("invalid content") end
  ' <<<"$1" 2>/dev/null) || { SF_COMPONENT[error]=invalid; return 1; }
  content+=( "${(@f)parts}" )
}

# Run a prepared command into CAPTURE, streaming fd 3 lines of at most
# MAX_CONTROL bytes to the supplied handler. reply is (status code), with the
# signal status when interrupted and the child exit status otherwise. Status is
# ok, interrupted, cancelled, invalid, or overflow; ok leaves the outcome in REPLY.
# Failure leaves a message in SF_ERROR. Unicode tag characters, which the user
# cannot see but the model can read, become replacement characters.
sf_run_component_execute() {
  local -a watch=()
  if [[ $1 == --poll ]]; then watch=( "$1" "$2" ); shift 2; fi
  local capture=$1 limit=$4 max_control=$5 state=ok stdout stderr
  local -A process
  sf_process_run "${watch[@]}" "$@" || return
  process=( "${reply[@]}" )
  if (( process[interrupted] )); then
    reply=( interrupted $process[interrupted] )
    return 0
  elif (( process[cancelled] )); then
    state=cancelled
  elif [[ $SF_COMPONENT[error] == invalid ]]; then
    state=invalid
  elif [[ -n $SF_COMPONENT[error] ]]; then
    sf_fail "$SF_COMPONENT[error]"
    return
  elif (( process[control_bytes] > max_control )); then
    state=overflow
  else
    sf_run_component_bound "$capture/stdout" $process[stdout_bytes] "$limit" &&
      stdout=$REPLY &&
      sf_run_component_bound "$capture/stderr" $process[stderr_bytes] "$limit" &&
      stderr=$REPLY &&
      REPLY=$(jq -cn --rawfile stdout "$stdout" \
        --rawfile stderr "$stderr" --argjson exit_code "$process[exit_code]" \
        --argjson filter "$SF_RUN[filter_tags]" '
        # U+E0000 through U+E007F.
        def tag: . >= 917504 and . <= 917631;
        # One pass, since gsub slows quadratically with the number of matches.
        def visible: if $filter == 0 then . else
          explode as $c | [range($c | length) as $i |
            if $c[$i] | tag | not then $c[$i]
            elif $i > 0 and ($c[$i - 1] | tag) then empty
            else 65533 end] | implode end;
        {output:{stdout:($stdout | visible),stderr:($stderr | visible),exit_code:$exit_code},ran:true}') ||
      { sf_fail 'cannot capture component output'; return; }
  fi
  reply=( $state $process[exit_code] )
}

# Sets REPLY to SOURCE, or to a marked copy of its tail when BYTES exceed LIMIT.
sf_run_component_bound() {
  local source=$1 marker=$'[output truncated]\n'
  integer bytes=$2 limit=$3
  REPLY=$source
  (( bytes > limit )) || return 0
  sf_process_bytes "$marker"
  limit=$(( limit - REPLY ))
  REPLY=$source.bounded
  print -rn -- "$marker" >"$REPLY" && tail -c $limit "$source" >>"$REPLY"
}
