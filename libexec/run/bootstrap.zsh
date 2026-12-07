emulate -R zsh
setopt no_aliases no_bg_nice no_multios pipe_fail
zmodload -F zsh/files b:zf_rm

typeset -gr SF_ROOT=${0:A:h:h:h}
typeset -gr SF_ENTRY="$SF_ROOT/bin/shellfish"

source "$SF_ROOT/lib/cli.zsh"
source "$SF_ROOT/lib/jq.zsh"

typeset -g SF_RUN_LOCK_FD=''

sf_run_lock() {
  local lock="$1.lock"
  zmodload zsh/system || { sf_die 'cannot load session locking'; return 1; }
  if [[ ! -e $lock && ! -L $lock ]]; then
    (umask 077; setopt no_clobber; : >"$lock") 2>/dev/null || true
  fi
  [[ -f $lock && ! -L $lock && -w $lock ]] || {
    sf_die "invalid session lock: $lock"
    return 1
  }
  zsystem flock -t 0 -f SF_RUN_LOCK_FD "$lock" 2>/dev/null || {
    sf_die "session turn already active: $1"
    return 1
  }
}
