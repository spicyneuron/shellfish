sf_file_target() {
  REPLY=${2:P}
  if [[ /${2:l}/ == */.git/* || /${REPLY:l}/ == */.git/* ]]; then
    printf '%s: cannot modify Git metadata: %s\n' "$1" "$2"
    return 2
  fi
}

sf_file_write() {
  setopt local_options no_err_exit
  local tool=$1 file_path=$2 content=$3 scratch diff line
  local -i existed=0 diff_status=0 added=0 removed=0
  scratch=$(mktemp -d "${TMPDIR:-/tmp}/shellfish-file-diff.XXXXXX") || {
    printf '%s: cannot prepare diff for %s\n' "$tool" "$file_path"
    return 2
  }
  scratch=${scratch:A}
  {
    [[ ! -e $file_path && ! -L $file_path ]] || existed=1
    if ! { if (( existed )); then cat -- "$file_path"; fi } >"$scratch/before" ||
       ! printf '%s' "$content" >"$scratch/after"; then
      printf '%s: cannot prepare diff for %s\n' "$tool" "$file_path"
      return 2
    fi
    diff=$(GIT_DIR="$scratch/.git" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
      GIT_CONFIG_COUNT=0 GIT_CONFIG_PARAMETERS='' git -C "$scratch" \
      diff --no-index --no-color --no-ext-diff --no-textconv --text --unified=1 \
      -- before after) || diff_status=$?
    if (( diff_status > 1 )) || { (( diff_status == 1 )) && [[ $diff != *$'\n@@ '* ]]; }; then
      printf '%s: cannot render diff for %s\n' "$tool" "$file_path"
      return 2
    fi
    if (( existed && diff_status == 0 )); then
      printf '%s: %s is already up to date\n' "$tool" "$file_path"
      return
    fi
    cat -- "$scratch/after" >"$file_path" || {
      printf '%s: cannot write %s\n' "$tool" "$file_path"
      return 2
    }
    if (( diff_status == 1 )); then
      diff="@@ ${diff#*$'\n@@ '}"
      for line in "${(@f)diff}"; do
        case $line in
          (+*) (( ++added )) ;;
          (-*) (( ++removed )) ;;
        esac
      done
      printf '%s +%d −%d\n%s\n' "${diff%%$'\n'*}" "$added" "$removed" "${diff#*$'\n'}"
    fi
  } always {
    rm -rf -- "$scratch"
  }
}
