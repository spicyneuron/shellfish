emulate -R zsh
setopt no_aliases no_bg_nice no_multios pipe_fail

(( $+functions[sf_process_stop] )) || source "$SF_ROOT/lib/process.zsh"
(( $+functions[sf_scratch] )) || source "$SF_ROOT/lib/scratch.zsh"

typeset -ga SF_TUI_TRANSPORT_COMMAND=() SF_TUI_TRANSPORT_LINES=()
typeset -g SF_TUI_TRANSPORT_WRITER='' SF_TUI_TRANSPORT_PID='' SF_TUI_TRANSPORT_INPUT_FD=''
typeset -g SF_TUI_TRANSPORT_OUTPUT_FD='' SF_TUI_TRANSPORT_ERROR_FILE=''
typeset -gi SF_TUI_TRANSPORT_EOF=0 SF_TUI_TRANSPORT_EXIT_STATUS=0
typeset -g SF_TUI_TRANSPORT_EXIT_DETAIL='' SF_TUI_TRANSPORT_ERROR=''

sf_tui_transport_reset() {
  SF_TUI_TRANSPORT_LINES=()
  SF_TUI_TRANSPORT_EOF=0
  SF_TUI_TRANSPORT_EXIT_STATUS=0
  SF_TUI_TRANSPORT_EXIT_DETAIL=''
  SF_TUI_TRANSPORT_ERROR=''
}

sf_tui_transport_has_pending() {
  (( ${#SF_TUI_TRANSPORT_LINES} ))
}

sf_tui_transport_is_complete() {
  (( SF_TUI_TRANSPORT_EOF ))
}

sf_tui_transport_watch() {
  local callback=$1
  [[ -n $callback ]] || return 1
  [[ -n $SF_TUI_TRANSPORT_OUTPUT_FD ]] || return 0
  zle -F -w "$SF_TUI_TRANSPORT_OUTPUT_FD" "$callback"
}

sf_tui_transport_unwatch() {
  [[ -z $SF_TUI_TRANSPORT_OUTPUT_FD ]] ||
    zle -F "$SF_TUI_TRANSPORT_OUTPUT_FD" 2>/dev/null || true
}

sf_tui_transport_close() {
  local pid=$SF_TUI_TRANSPORT_PID error_file=$SF_TUI_TRANSPORT_ERROR_FILE detail=''
  integer exit_status=0

  sf_tui_transport_unwatch
  [[ -z $SF_TUI_TRANSPORT_INPUT_FD ]] || exec {SF_TUI_TRANSPORT_INPUT_FD}>&-
  [[ -z $SF_TUI_TRANSPORT_OUTPUT_FD ]] || exec {SF_TUI_TRANSPORT_OUTPUT_FD}<&-
  SF_TUI_TRANSPORT_INPUT_FD=''
  sf_tui_transport_wait_writer
  SF_TUI_TRANSPORT_OUTPUT_FD=''
  SF_TUI_TRANSPORT_PID=''
  [[ -z $pid ]] || wait "$pid" 2>/dev/null || exit_status=$?
  if [[ -n $error_file ]]; then
    [[ ! -s $error_file ]] ||
      detail=$(LC_ALL=C tr -s '[:cntrl:]' ' ' <"$error_file" | cut -c 1-1000)
    rm -f -- "$error_file"
  fi
  SF_TUI_TRANSPORT_ERROR_FILE=''
  SF_TUI_TRANSPORT_EXIT_STATUS=$exit_status
  SF_TUI_TRANSPORT_EXIT_DETAIL=$detail
  return $exit_status
}

# Ask the turn owner to cancel, so it stops its children cleanly.
sf_tui_transport_cancel() {
  [[ -n $SF_TUI_TRANSPORT_PID ]] || return 0
  kill -USR1 "$SF_TUI_TRANSPORT_PID" 2>/dev/null || true
  kill -CONT -- "-$SF_TUI_TRANSPORT_PID" 2>/dev/null ||
    kill -CONT "$SF_TUI_TRANSPORT_PID" 2>/dev/null || true
}

sf_tui_transport_stop() {
  local pid=$SF_TUI_TRANSPORT_PID
  SF_TUI_TRANSPORT_PID=''
  sf_process_stop "$pid"
  sf_tui_transport_close || true
}

sf_tui_transport_start() {
  local input=$1 callback=$2 error_file pid
  integer had_monitor=$options[monitor] had_bg_nice=$options[bg_nice]

  [[ -z $SF_TUI_TRANSPORT_PID ]] || {
    SF_TUI_TRANSPORT_ERROR='turn is already running'
    return 1
  }
  (( ${#SF_TUI_TRANSPORT_COMMAND} )) || {
    SF_TUI_TRANSPORT_ERROR='turn command is not configured'
    return 1
  }
  sf_tui_transport_reset
  sf_scratch transport-error || {
    SF_TUI_TRANSPORT_ERROR='cannot create turn error file'
    return 1
  }
  error_file=$REPLY
  SF_TUI_TRANSPORT_ERROR_FILE=$error_file
  unsetopt monitor bg_nice
  coproc "${SF_TUI_TRANSPORT_COMMAND[@]}" 2>"$error_file"
  pid=$!
  SF_TUI_TRANSPORT_PID=$pid
  if ! exec {SF_TUI_TRANSPORT_INPUT_FD}>&p ||
      ! exec {SF_TUI_TRANSPORT_OUTPUT_FD}<&p; then
    (( ! had_monitor )) || setopt monitor
    (( ! had_bg_nice )) || setopt bg_nice
    sf_tui_transport_stop
    SF_TUI_TRANSPORT_ERROR='cannot attach to turn'
    return 1
  fi
  coproc :
  (( ! had_monitor )) || setopt monitor
  (( ! had_bg_nice )) || setopt bg_nice
  # Treat a fast exit that breaks initial input as a startup failure.
  if [[ -n $input ]] && ! (
    trap '' PIPE
    print -r -- "$input" >&$SF_TUI_TRANSPORT_INPUT_FD 2>/dev/null
  ); then
    sf_tui_transport_stop
    SF_TUI_TRANSPORT_ERROR='cannot write to turn'
    return 1
  fi
  if ! sf_tui_transport_watch "$callback"; then
    sf_tui_transport_stop
    SF_TUI_TRANSPORT_ERROR='cannot watch turn'
    return 1
  fi
}

sf_tui_transport_read() {
  local fd=$1 line
  integer received=0

  [[ -n $SF_TUI_TRANSPORT_OUTPUT_FD && $fd == $SF_TUI_TRANSPORT_OUTPUT_FD ]] || return 1
  if IFS= read -r -u "$fd" line; then
    SF_TUI_TRANSPORT_LINES+=( "$line" )
    received=1
    while IFS= read -r -t 0 -u "$fd" line; do
      SF_TUI_TRANSPORT_LINES+=( "$line" )
    done
  fi
  if (( ! received )); then
    sf_tui_transport_close || true
    SF_TUI_TRANSPORT_EOF=1
  fi
}

sf_tui_transport_result() {
  (( SF_TUI_TRANSPORT_EOF )) || return 1
  reply=( "$SF_TUI_TRANSPORT_EXIT_STATUS" "$SF_TUI_TRANSPORT_EXIT_DETAIL" )
  SF_TUI_TRANSPORT_EOF=0
  SF_TUI_TRANSPORT_EXIT_STATUS=0
  SF_TUI_TRANSPORT_EXIT_DETAIL=''
}

sf_tui_transport_wait_writer() {
  [[ -z $SF_TUI_TRANSPORT_WRITER ]] || wait "$SF_TUI_TRANSPORT_WRITER" 2>/dev/null || true
  SF_TUI_TRANSPORT_WRITER=''
}

# A large steer can fill the pipe until the core reaches its next safe point.
sf_tui_transport_steer() {
  setopt local_options no_monitor no_notify
  sf_tui_transport_wait_writer
  (
    trap '' PIPE
    print -r -- "$1" >&$SF_TUI_TRANSPORT_INPUT_FD 2>/dev/null
  ) &
  SF_TUI_TRANSPORT_WRITER=$!
}

sf_tui_transport_reply() {
  local id=$1 decision=$2
  [[ -n $id && $decision == (approve|approve_session|deny|hold) && -n $SF_TUI_TRANSPORT_INPUT_FD ]] ||
    return 1
  sf_tui_transport_wait_writer
  jq -cn --arg id "$id" --arg decision "$decision" \
    '{type:"_tool_permission_response",id:$id,decision:$decision}' \
    >&$SF_TUI_TRANSPORT_INPUT_FD
}
