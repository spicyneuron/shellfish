# Keeps command output inline when it fits, else in a file the model can read later.

# Sets REPLY to a new private file for command output.
sf_output_file() {
  REPLY=$(mktemp "${${TMPDIR:-/tmp}:A}/shellfish-output.XXXXXX")
}

# Prints FILE and removes it when it fits in BUDGET bytes. Otherwise keeps FILE
# and prints its size and path.
sf_output_print() {
  local file=$1 bytes lines
  integer budget=$2
  bytes=$(wc -c <"$file") || return
  if (( bytes <= budget )); then
    cat -- "$file" && rm -f -- "$file"
    return
  fi
  lines=$(wc -l <"$file") || return
  print -r -- "[output saved: ${bytes// /} bytes, ${lines// /} lines] $file"
}
