#!/usr/bin/env zsh

source "${0:A:h:h:h}/_helpers.zsh"
sf_test_tmp default-tools-file

typeset tools="$ROOT/share/tools"
typeset output

run_tool() {
  local tool=$1 input=$2
  ( cd -- "$tmp" && print -rn -- "$input" | "$tools/$tool/run" 3>>"$tmp/fd3" )
}

# List one folder or match files recursively, including files at its root.
mkdir -p "$tmp/Notes folder"/{drafts/.git,empty}
print -rl -- 'First line' 'Budget [draft]' >"$tmp/Notes folder/Plan.md"
print -r -- 'Budget [draft]' >"$tmp/Notes folder/drafts/Next.md"
print -r -- 'Budget [draft]' >"$tmp/Notes folder/drafts/.git/Hidden.md"
printf 'Budget [draft]\0binary\n' >"$tmp/Notes folder/binary.dat"
assert_equal $'Notes folder/Plan.md\nNotes folder/binary.dat\nNotes folder/drafts/\nNotes folder/empty/' \
  "$(LC_ALL=C run_tool list_files '{"path":"Notes folder"}')"
assert_equal $'Notes folder/Plan.md\nNotes folder/drafts/Next.md' \
  "$(LC_ALL=C run_tool list_files '{"path":"Notes folder","glob":"**/*.md"}')"
assert_equal $'Notes folder/Plan.md\nNotes folder/binary.dat\nNotes folder/drafts/Next.md' \
  "$(run_tool list_files '{"path":"Notes folder","glob":"{Plan,binary,*.md,drafts/N}*"}')"
assert_equal '(no entries)' "$(run_tool list_files '{"path":"Notes folder/empty"}')"
assert_equal '(no entries)' \
  "$(run_tool list_files '{"path":"Notes folder","glob":"*(e:print unexpected:)"}')"
assert_equal 'list_files: invalid input' \
  "$(run_tool list_files '{"glob":"../*"}' || true)"
assert_equal 'list_files: invalid input' \
  "$(run_tool list_files '{"glob":"{.,x}./*"}' || true)"
assert_equal 'list_files: no such directory: missing' \
  "$(run_tool list_files '{"path":"missing"}' || true)"
assert_equal 'list_files: not a directory: Notes folder/Plan.md' \
  "$(run_tool list_files '{"path":"Notes folder/Plan.md"}' || true)"
mkdir -m 000 "$tmp/locked"
assert_equal 'list_files: permission denied: locked' \
  "$(run_tool list_files '{"path":"locked"}' || true)"
rmdir "$tmp/locked"

# Search the files Shellfish lists, with extended expressions, skipping binary
# files and .git directories.
typeset notes='["Notes folder/Plan.md","Notes folder/binary.dat","Notes folder/drafts/Next.md","Notes folder/drafts/.git/Hidden.md"]'
assert_equal $'Notes folder/Plan.md:2:Budget [draft]\nNotes folder/drafts/Next.md:1:Budget [draft]' \
  "$(run_tool grep_files '{"path":'"$notes"',"pattern":"^budget|^bill","ignore_case":true}')"
print -r -- '-draft' >"$tmp/-draft"
assert_equal '-draft:1:-draft' "$(run_tool grep_files '{"path":["-draft"],"pattern":"-draft"}')"
print -r -- dash >"$tmp/-"
assert_equal './-:1:dash' "$(run_tool grep_files '{"path":["-"],"pattern":"dash"}')"
assert_equal '(no matches)' "$(run_tool grep_files '{"path":'"$notes"',"pattern":"budget"}')"
assert_equal 'grep_files: invalid input' "$(run_tool grep_files '{"path":[],"pattern":"\n"}' || true)"
assert_equal 'grep_files: invalid input' \
  "$(run_tool grep_files '{"path":[],"pattern":"draft","ignore_case":"true"}' || true)"
integer regex_code=0
run_tool grep_files '{"path":[],"pattern":"["}' >/dev/null || regex_code=$?
assert_equal 2 "$regex_code" 'invalid regular expression was not a search failure'

# Oversized results reach the model with the shared capture marker and a tail.
typeset capture_provider="$tmp/capture-provider" capture_request="$tmp/capture-request.json"
typeset padding=${(l:200::x:)''} i
mkdir "$capture_provider" "$tmp/many"
for i in {001..200}; do
  : >"$tmp/many/$i-$padding"
  print -r -- "match-$i $padding"
done >"$tmp/matches.txt"
cat >"$capture_provider/run" <<'ZSH'
#!/usr/bin/env zsh
cat >"$CAPTURE_REQUEST" || exit 1
jq -c '
  if any(.messages[]; .type == "tool_result") then
    {stop:"end",content:[{type:"text",text:"done"}]}
  else {stop:"tool_calls",content:[
    {type:"tool_call",id:"list",name:"list_files",input:{path:"many"}},
    {type:"tool_call",id:"grep",name:"grep_files",input:{path:"matches.txt",pattern:"^match"}}
  ]} end | {type:"assistant"} + .
' "$CAPTURE_REQUEST"
ZSH
chmod +x "$capture_provider/run"
(
  cd -- "$tmp"
  SHELLFISH_MAX_CAPTURE_KB=32 CAPTURE_REQUEST="$capture_request" "$ROOT/bin/shellfish" run --json \
    -p '{}' --sandbox basic -t list_files -t grep_files \
    -m '{"provider":"'"$capture_provider"'","endpoint":"https://example.invalid/test","request":{"model":"test"}}' \
    'scan files' >/dev/null
)
jq -e '[.messages[] | select(.type == "tool_result")] |
  map(.name) == ["list_files","grep_files"] and
  all(.[]; .exit_code == 0 and (.content[0].text |
    startswith("[output truncated]\n") and utf8bytelength == 32768)) and
  (.[0].content[0].text | contains("many/200-") and (contains("many/001-") | not)) and
  (.[1].content[0].text | contains(":200:match-200") and (contains(":1:match-001") | not))
' "$capture_request" >/dev/null || fail 'model did not receive marked, bounded file results'

# Read populated and empty files.
print -r -- alpha >"$tmp/file-tool.txt"
assert_equal $'L1-1 of 1\n1\talpha' \
  "$(run_tool read_file '{"file_path":"file-tool.txt"}')"
: >"$tmp/empty.txt"
assert_equal '(empty)' "$(run_tool read_file '{"file_path":"empty.txt"}')"

typeset long_line=${(l:10000::x:)''}
printf 'first\n%s\nlast\n' "$long_line" >"$tmp/long.txt"
output=$(SHELLFISH_MAX_CAPTURE_KB=32 run_tool read_file '{"file_path":"long.txt"}')
[[ $output == $'L1-3 of 3\n1\tfirst\n2\t'"$long_line"$'\n3\tlast' ]] ||
  fail 'read_file did not return the full long line'
assert_equal $'L1-1 of 3, byte-limited\n1\tfirst' \
  "$(SHELLFISH_MAX_CAPTURE_KB=8 run_tool read_file '{"file_path":"long.txt"}')"

# The second line fits in characters but not in bytes.
(
  if (( $+commands[gawk] )); then
    mkdir "$tmp/gnu"
    ln -s "$commands[gawk]" "$tmp/gnu/awk"
    export PATH="$tmp/gnu:$PATH"
  fi
  LC_ALL=$(locale -a | grep -iEm1 'utf-?8$' || print C)
  export LC_ALL SHELLFISH_MAX_CAPTURE_KB=1
  printf 'café\n%s\nlast\n' "$(printf '漢字%.0s' {1..200})" >"$tmp/utf8.txt"
  assert_equal $'L1-1 of 3, byte-limited\n1\tcafé' \
    "$(run_tool read_file '{"file_path":"utf8.txt"}')"
  integer read_code=0
  output=$(run_tool read_file '{"file_path":"utf8.txt","offset":2}') || read_code=$?
  assert_equal 2 "$read_code"
  assert_equal 'read_file: line 2 of utf8.txt is 1200 bytes and does not fit the 504 byte read budget' \
    "$output"
)

# Images return on fd 3 for the model to view, and other binary files are refused.
typeset small_png=iVBORw0KGgoAAAANSUhEUgAAAAQAAAACAQMAAABFZu8gAAAAA1BMVEUAgACc+aWRAAAADElEQVQI12NgYGAAAAAEAAEnNCcKAAAAAElFTkSuQmCC
typeset wide_png=iVBORw0KGgoAAAANSUhEUgAACcQAAAAKAQMAAACqx11pAAAAA1BMVEUAgACc+aWRAAAAGklEQVR42u3BgQAAAADDoPlTX+EAVQEAAPwGDEQAAWCjMYgAAAAASUVORK5CYII=
print -rn -- $small_png | base64 -d >"$tmp/small.png"
print -rn -- $wide_png | base64 -d >"$tmp/wide.png"
if (( $+commands[sips] || $+commands[magick] || ($+commands[identify] && $+commands[convert]) )); then
  # Images default to WebP, or JPEG where only sips, which cannot write WebP, is present.
  typeset encoded=webp png='{"image_format":"png","image_quality":75,"image_max_edge":2000}'
  (( $+commands[magick] || ($+commands[identify] && $+commands[convert]) )) || encoded=jpeg
  assert_equal "[image 4x2 $encoded]" "$(SHELLFISH_CONFIG=$(jq -c .config "$ROOT/share/tools/read_file/manifest.json") run_tool read_file '{"file_path":"small.png"}')"
  jq -e --arg prefix "data:image/$encoded;base64," '.content | length == 1 and
    .[0].type == "image" and (.[0].url | startswith($prefix))' \
    "$tmp/fd3" >/dev/null || fail 'read_file did not return an encoded image as content'
  : >|"$tmp/fd3"
  # An image already in the configured format and size is sent unchanged.
  assert_equal '[image 4x2 png]' \
    "$(SHELLFISH_CONFIG=$png run_tool read_file '{"file_path":"small.png"}')"
  jq -e --rawfile url <(print -rn -- "data:image/png;base64,$small_png") '.content == [{type:"image",url:$url}]' \
    "$tmp/fd3" >/dev/null || fail 'read_file re-encoded an image it could send unchanged'
  : >|"$tmp/fd3"
  assert_equal '[image 2000x8 png, downscaled from 2500x10]' \
    "$(SHELLFISH_CONFIG=$png run_tool read_file '{"file_path":"wide.png"}')"
  : >|"$tmp/fd3"
  assert_equal '[image 1000x4 png, downscaled from 2500x10]' \
    "$(SHELLFISH_CONFIG='{"image_format":"png","image_quality":75,"image_max_edge":1000}' \
      run_tool read_file '{"file_path":"wide.png"}')"
  : >|"$tmp/fd3"
  print -r -- 'GIF89a is not an image' >"$tmp/fake.gif"
  assert_equal 'read_file: cannot decode image fake.gif' \
    "$(SHELLFISH_CONFIG=$png run_tool read_file '{"file_path":"fake.gif"}' || true)"
  { cat "$tmp/small.png"; head -c 1024 /dev/zero; } >"$tmp/padded.png"
  assert_equal 'read_file: padded.png is too large to view (1108 bytes)' \
    "$(SHELLFISH_MAX_CONTENT_KB=1 SHELLFISH_CONFIG=$png \
      run_tool read_file '{"file_path":"padded.png"}' || true)"
  for config in '{"image_format":"avif"}' '{"image_quality":0}' \
      '{"quality":40}' '5' '{"image_max_edge":0}' \
      '{"image_max_edge":8001}'; do
    assert_equal 'read_file: config.read_file allows image_format (webp, jpeg, png), image_quality (1-100), and image_max_edge (1-8000)' \
      "$(SHELLFISH_CONFIG=$config run_tool read_file '{"file_path":"small.png"}' || true)"
  done
fi
# Without a way to check an image, it is refused rather than stored unchecked.
# zsh -f keeps startup files from restoring a resizer to PATH.
mkdir -p "$tmp/bare"
for command in jq head od tr; do ln -sf "${commands[$command]}" "$tmp/bare/$command"; done
assert_equal 'read_file: viewing small.png needs sips or ImageMagick to check it' \
  "$(cd -- "$tmp" && print -rn -- '{"file_path":"small.png"}' |
    SHELLFISH_CONFIG="$(jq -c .config "$tools/read_file/manifest.json")" \
    PATH=$tmp/bare "${commands[zsh]}" -f "$tools/read_file/run" 3>>"$tmp/fd3" || true)"
printf 'GIF\0binary' >"$tmp/blob.bin"
assert_equal 'read_file: blob.bin appears to be binary' \
  "$(run_tool read_file '{"file_path":"blob.bin"}' || true)"
assert_equal '' "$(<$tmp/fd3)" 'read_file wrote content for a refused read'

# Edit matching file content.
output=$(run_tool edit_file \
  '{"file_path":"file-tool.txt","old_string":"alpha","new_string":"beta"}')
assert_equal $'@@ -1 +1 @@ +1 −1\n-alpha\n+beta' "$output"
assert_equal '' "$(<$tmp/fd3)" 'edit_file wrote presentation control data'

# Skip unchanged edits.
assert_equal 'edit_file: file-tool.txt is already up to date' \
  "$(run_tool edit_file \
    '{"file_path":"file-tool.txt","old_string":"beta","new_string":"beta"}')"

# Count all hunks against the file as it stood before the call.
printf 'old\nkeep 1\nkeep 2\nkeep 3\nkeep 4\nold\n' >"$tmp/hunks.txt"
output=$(run_tool edit_file \
  '{"file_path":"hunks.txt","old_string":"old","new_string":"+a\n-b","replace_all":true}')
assert_equal '@@ -1,2 +1,3 @@ +4 −2' "${output%%$'\n'*}"

# Pattern characters in old_string match literally.
print -r -- 'a [x] * b' >"$tmp/literal.txt"
run_tool edit_file '{"file_path":"literal.txt","old_string":"[x] *","new_string":"y"}' >/dev/null
assert_equal 'a y b' "$(<$tmp/literal.txt)"

# Exact matches preserve CRLF and convert only bare LF in the replacement.
printf 'one\r\ntwo\r\nthree\r\n' >"$tmp/crlf.txt"
run_tool edit_file \
  '{"file_path":"crlf.txt","old_string":"two","new_string":"2\n2.5\r\n2.75"}' >/dev/null
printf 'one\r\n2\r\n2.5\r\n2.75\r\nthree\r\n' |
  cmp -s -- "$tmp/crlf.txt" - || fail 'edit_file did not preserve CRLF after an exact match'

# Without an exact match, edits follow the file's CRLF line endings and quote style.
printf 'one\r\ntwo\r\n' >"$tmp/crlf.txt"
run_tool edit_file '{"file_path":"crlf.txt","old_string":"one\ntwo","new_string":"1\n2"}' >/dev/null
[[ "$(cat -v -- $tmp/crlf.txt)" == $'1^M\n2^M' ]] || fail 'edit_file lost CRLF line endings'
print -r -- 'say “hi” and it’s' >"$tmp/quotes.txt"
run_tool edit_file \
  '{"file_path":"quotes.txt","old_string":"say \"hi\" and it\u0027s","new_string":"done"}' >/dev/null
assert_equal 'done' "$(<$tmp/quotes.txt)"
print -r -- '‘a’ and ‘a’' >"$tmp/twice.txt"
assert_equal 'edit_file: old_string appears 2 times in twice.txt; include more surrounding context or set replace_all' \
  "$(run_tool edit_file '{"file_path":"twice.txt","old_string":"\u0027a\u0027","new_string":"b"}' || true)"

# Write new files and report the change.
output=$(run_tool write_file '{"file_path":"created.txt","content":"created\n"}')
assert_equal $'@@ -0,0 +1 @@ +1 −0\n+created' "$output"
assert_equal created "$(<$tmp/created.txt)"

# Overwrite existing files and report the change against their old contents.
output=$(run_tool write_file '{"file_path":"created.txt","content":"replaced\n"}')
assert_equal $'@@ -1 +1 @@ +1 −1\n-created\n+replaced' "$output"
assert_equal replaced "$(<$tmp/created.txt)"

# An unchanged write must not advance the file's modification time.
zmodload -F zsh/stat b:zstat
touch -t 200101010000 "$tmp/created.txt"
typeset mtime
mtime=$(zstat +mtime -- "$tmp/created.txt")
output=$(run_tool write_file '{"file_path":"created.txt","content":"replaced\n"}')
assert_equal 'write_file: created.txt is already up to date' "$output"
assert_equal "$mtime" "$(zstat +mtime -- "$tmp/created.txt")"

# Diff the contents of a symlink target without treating the symlink as a change.
ln -s created.txt "$tmp/linked.txt"
chmod +x "$tmp/created.txt"
output=$(run_tool write_file '{"file_path":"linked.txt","content":"linked"}')
assert_equal $'@@ -1 +1 @@ +1 −1\n-replaced\n+linked\n\\ No newline at end of file' "$output"
[[ -L "$tmp/linked.txt" && -x "$tmp/created.txt" ]]
assert_equal linked "$(<$tmp/created.txt)"
mkdir -p "$tmp/folder"
assert_equal 'write_file: folder is a directory' \
  "$(run_tool write_file '{"file_path":"folder","content":"x"}' || true)"

# Empty files and trailing newlines survive creation and replacement.
assert_equal '' "$(run_tool write_file '{"file_path":"new-empty.txt","content":""}')"
[[ -f $tmp/new-empty.txt && ! -s $tmp/new-empty.txt ]]
assert_equal 'write_file: new-empty.txt is already up to date' \
  "$(run_tool write_file '{"file_path":"new-empty.txt","content":""}')"
run_tool write_file '{"file_path":"nested/parent/file.txt","content":"one\n\n"}' >/dev/null
printf 'one\n\n' >"$tmp/expected"
cmp -s "$tmp/expected" "$tmp/nested/parent/file.txt"
run_tool edit_file '{"file_path":"nested/parent/file.txt","old_string":"one","new_string":"two"}' >/dev/null
printf 'two\n\n' >"$tmp/expected"
cmp -s "$tmp/expected" "$tmp/nested/parent/file.txt"

# A rejected binary target is unchanged by either tool.
cp "$tmp/blob.bin" "$tmp/before.bin"
typeset tool input
integer exit_code
for tool in edit_file write_file; do
  if [[ $tool == edit_file ]]; then
    input='{"file_path":"blob.bin","old_string":"GIF","new_string":"x"}'
  else
    input='{"file_path":"blob.bin","content":"x"}'
  fi
  exit_code=0
  output=$(run_tool "$tool" "$input") || exit_code=$?
  assert_equal 2 "$exit_code"
  assert_equal "$tool: blob.bin is not a text file" "$output"
  cmp -s "$tmp/before.bin" "$tmp/blob.bin"
done

# Diff failures leave the target unchanged and clean up temporary files.
mkdir "$tmp/fail-bin" "$tmp/scratch"
printf '#!/bin/sh\nexit 2\n' >"$tmp/fail-bin/git"
chmod +x "$tmp/fail-bin/git"
for tool in edit_file write_file; do
  print -rn -- old >"$tmp/fail.txt"
  if [[ $tool == edit_file ]]; then
    input='{"file_path":"fail.txt","old_string":"old","new_string":"new"}'
  else
    input='{"file_path":"fail.txt","content":"new"}'
  fi
  exit_code=0
  output=$(PATH="$tmp/fail-bin:$PATH" TMPDIR="$tmp/scratch" run_tool "$tool" "$input") || exit_code=$?
  assert_equal 2 "$exit_code"
  assert_equal "$tool: cannot render diff for fail.txt" "$output"
  assert_equal old "$(<"$tmp/fail.txt")" "$tool changed the target despite the diff failure"
  [[ -z $(find "$tmp/scratch" -mindepth 1 -print -quit) ]] || fail "$tool leaked temporary files"
done

# File changes show their per-call counts and complete diff.
sf_test_frozen_profile
mkdir "$tmp/copied"
for tool in edit_file write_file; do
  jq -e '.user_preview_lines == "full"' "$tools/$tool/manifest.json" >/dev/null ||
    fail "$tool lost its full preview"
  cp -R "$tools/$tool" "$tmp/copied/"
  SF_TEST_PROFILE=$(jq -c --arg tool "$tmp/copied/$tool" \
    '.tools=[$tool] | .sandbox="@sandboxes/fence"' <<<"$SF_TEST_PROFILE")
  sf_test_session "$tmp/$tool.jsonl"
  SF_TEST_PROVIDER_TOOL_BYPASS=false \
    sf_test_run "${tool%_file}" "$tmp/$tool.jsonl" >"$tmp/$tool.stream"
  jq -eRn '[inputs | fromjson | select(.type == "tool_result")] |
    length == 1 and .[0].exit_code == 0 and (.[0] |
      .model_content[0].text as $diff |
      ($diff | split("\n")[0] | test("^@@ .* @@ \\+[0-9]+ −[0-9]+$")) and
      (.user_text | endswith($diff)))' \
    <"$tmp/$tool.stream" >/dev/null || fail "copied sandboxed $tool failed"
done

# Bundled baselines declare only the access their tools need.
for tool in "$tools"/*(/); do
  [[ -f $tool/run && -x $tool/run ]] || fail "${tool:t} has no executable run"
  jq -e -L "$ROOT/libexec/run" --arg name "${tool:t}" '
    include "sandbox-defaults";
    (.sandbox | if . then .access else . end) ==
      (if $name | IN("read_file", "list_files", "grep_files") then {read:["."]}
       elif $name | IN("edit_file", "write_file") then {read:["."],write:["."],
         deny_write:(sandbox_defaults.deny_write + ["**/.git"])}
       elif $name == "shell" then {read:["."],write:["."],execute:["."],pty:true}
       else false end)
  ' "$tool/manifest.json" >/dev/null || fail "${tool:t} has unexpected sandbox access"
done
