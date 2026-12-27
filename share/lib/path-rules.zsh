# Prepare the path policy once, including when a tool walks multiple files.
sf_path_rules() {
  local decoded kind rule form
  decoded=$(jq -er 'to_entries[] | select(.key | IN("read","write","deny_read","deny_write")) |
    .key as $kind | .value[] | $kind, .' <<<"$1") || return 1
  typeset -gA SF_PATH_RULES=()
  for kind rule in "${(@f)decoded}"; do
    case $rule in
      (\~) rule=$HOME ;;
      (\~/*) rule=$HOME/${rule#\~/} ;;
      (/*|\*\*/*) ;;
      (*) rule=$PWD/$rule ;;
    esac
    if [[ $kind == deny_* ]]; then
      for form in "$rule" "${rule:P}"; do
        SF_PATH_RULES[$kind]+=${form//\*\*\//\(\|\*\/\)}$'\n'
      done
    else
      SF_PATH_RULES[$kind]+=${rule:P}$'\n'
    fi
  done
}

sf_path_allowed() {
  setopt local_options extended_glob
  local kind=$1 resolved=${2:P} spelled=${2:a} parent rule
  parent=$resolved
  while [[ $parent != / ]]; do
    [[ $parent == /* && ! -L $parent ]] || return 1
    parent=${parent:h}
  done
  for rule in ${(f)SF_PATH_RULES[deny_$kind]}; do
    if [[ $resolved == ${~rule}(|/*) || $spelled == ${~rule}(|/*) ||
          $resolved/ == ${~rule} || $spelled/ == ${~rule} ]]; then
      return 1
    fi
  done
  for rule in ${(f)SF_PATH_RULES[$kind]}; do
    [[ $resolved == "$rule" || $resolved == "${rule%/}"/* ]] && return 0
  done
  return 1
}
