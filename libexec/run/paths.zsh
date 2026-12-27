# The one check of a path against a call's access rules.
typeset -gA SF_PATH_RULES=()

# Turn the call's rules into one pattern per kind. Write access includes read,
# and every tool may use the temporary directory.
sf_run_path_rules() {
  setopt local_options extended_glob
  local decoded kind rule form cwd=${SF_RUN[cwd]:A}
  local -A patterns
  local -a forms
  decoded=$(jq -r --arg temp "${${TMPDIR:-/tmp}:A}" '.write += [$temp] |
    {read:(.read + .write), write, deny_read, deny_write} |
    to_entries[] | .key as $kind | .value[] | $kind, .' <<<"$SF_TOOL_PLAN[sandbox_rules]") ||
    { sf_fail 'cannot read sandbox path rules'; return; }
  for kind rule in "${(@f)decoded}"; do
    [[ -n $kind ]] || continue
    case $rule in
      (\~) rule=$HOME ;;
      (\~/*) rule=$HOME/${rule#\~/} ;;
      (/*|\*\*/*) ;;
      (*) rule=$cwd/$rule ;;
    esac
    if [[ $kind != deny_* ]]; then
      patterns[$kind]+="|${(b)${rule:P}%/}"
      continue
    fi
    # Only * ? and [] are special, and only ** crosses a slash.
    forms=( "$rule" )
    [[ $rule != /* ]] || forms+=( "${rule:P}" )
    for form in "${(@u)forms}"; do
      form=${(b)form%/\*\*}
      form=${form//(#m)\\[?\[\]]/${MATCH#\\}}
      form=${form//\\\*\\\*\//(|*/)}
      form=${form//\\\*/[^/]#}
      patterns[$kind]+="|$form"
    done
  done
  SF_PATH_RULES=()
  for kind in ${(k)patterns}; do
    SF_PATH_RULES[$kind]="(${patterns[$kind]#\|})(|/*)"
  done
}

# Set REPLY to the file PATH really names. Returns 1 when KIND access needs
# approval and 2 when a deny rule covers it. A dangling link counts as denied,
# since a write would create its target.
sf_run_path_check() {
  setopt local_options extended_glob
  local target=$2 parent denied=$SF_PATH_RULES[deny_$1] allowed=$SF_PATH_RULES[$1]
  [[ $target == /* ]] || target=${SF_RUN[cwd]:A}/$target
  # :P keeps ".." after a missing folder, so drop those and resolve again.
  REPLY=${${${target:P}:a}:P}
  parent=$REPLY
  while [[ $parent != / ]]; do
    [[ ! -L $parent ]] || return 2
    parent=${parent:h}
  done
  [[ -z $denied || ( $REPLY != (#i)${~denied} && ${target:a} != (#i)${~denied} ) ]] || return 2
  [[ -n $allowed && $REPLY == ${~allowed} ]]
}

# Print the files under TARGET, NUL-separated and spelled from TARGET, leaving
# out links. With CHECKED, leave out those a deny rule covers.
sf_run_path_files() {
  setopt local_options extended_glob
  local target=$1 checked=$2 root denied=$SF_PATH_RULES[deny_read]
  local -a files
  builtin cd -q -- "$SF_RUN[cwd]" || return
  if [[ -d $target ]]; then
    root=${${target:P}%/}
    files=( $root/**/*(.DN) )
    [[ $checked != true || -z $denied ]] || files=( ${files:#(#i)${~denied}} )
    target=${target%/}/
    [[ $target != ./ ]] || target=''
    files=( "${(@)files/#$root\//$target}" )
  else
    files=( "$target" )
  fi
  (( ! $#files )) || print -rN -- "${files[@]}"
}
