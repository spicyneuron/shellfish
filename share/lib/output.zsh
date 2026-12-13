# Keeps command output inline when it fits, else in a file the model can read later.

# Sets REPLY to a new private file for command output.
sf_output_file() {
  REPLY=$(mktemp "${${TMPDIR:-/tmp}:A}/shellfish-output.XXXXXX")
}

# Shows FILE to the user on stderr. Prints it for the model on stdout and removes
# it when it fits in BUDGET bytes. Otherwise keeps FILE and reports its size and
# path on both, after the user's copy, whose capture keeps the tail.
sf_output_print() {
  local file=$1 bytes lines saved
  integer budget=$2
  bytes=$(wc -c <"$file") || return
  cat -- "$file" >&2 || return
  if (( bytes <= budget )); then
    cat -- "$file" && rm -f -- "$file"
    return
  fi
  lines=$(wc -l <"$file") || return
  saved="[output saved: ${bytes// /} bytes, ${lines// /} lines] $file"
  [[ -z $(tail -c 1 -- "$file") ]] || print -u2
  print -r -- "$saved" && print -ru2 -- "$saved"
}
