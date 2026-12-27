#!/usr/bin/env zsh

source "${0:A:h:h:h}/_helpers.zsh"
sf_test_tmp git-tool

export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$tmp/gitconfig" GIT_CONFIG_COUNT=0 GIT_CONFIG_PARAMETERS=''
git config --global user.name 'Git tool fixture'
git config --global user.email 'fixture@example.invalid'
typeset remote="$tmp/remote" ours="$tmp/ours" theirs="$tmp/theirs" runner="$ROOT/share/tools/git/run"
git init -q --bare -b published "$remote"
git init -q -b published "$theirs"
print -rl -- base '' 'A paragraph to recover.' >"$theirs/shared file"
git -C "$theirs" add -- 'shared file'
GIT_COMMITTER_DATE='2026-12-20T12:00:00+00:00' git -C "$theirs" commit -qm initial
git -C "$theirs" remote add origin "$remote"
git -C "$theirs" push -qu origin published
git clone -q "$remote" "$ours"
git -C "$ours" branch -m draft

tool() { (cd -- "$ours" && "$runner" <<<"$1") }

assert_equal '## draft...origin/published' "$(tool '{"operation":"status"}')"
[[ $(tool '{"operation":"log"}') == *initial* ]]
[[ $(tool '{"operation":"show"}') == *initial* ]]
[[ $(tool '{"operation":"diff"}') == '' ]]

print -r -- unrelated >"$ours/unrelated"
print -r -- 'first addition' >"$ours/a note"
print -r -- 'second addition' >"$ours/--force"
git -C "$ours" add -- unrelated
[[ $(tool '{"operation":"diff"}') == *unrelated* ]]
mkdir "$tmp/hooks"
export GIT_TOOL_HOOK_LOG="$tmp/hook-log"
cat >"$tmp/hooks/pre-commit" <<'SH'
#!/bin/sh
printf 'ran\n' >>"$GIT_TOOL_HOOK_LOG"
SH
chmod +x "$tmp/hooks/pre-commit"
git -C "$ours" config core.hooksPath "$tmp/hooks"
assert_equal 'git: invalid input' "$(tool '{"operation":"push","args":["--force"]}' || true)"
assert_equal 'git: commit expects file paths, not a directory: .' \
  "$(tool '{"operation":"commit","message":"all","files":["."]}' || true)"
tool '{"operation":"commit","message":"two notes","files":["a note","--force"]}' >/dev/null
[[ ! -e $GIT_TOOL_HOOK_LOG ]] || fail 'the git tool ran a hook'
assert_equal $'--force\na note' "$(git -C "$ours" diff-tree --no-commit-id --name-only -r HEAD)"
assert_equal unrelated "$(git -C "$ours" diff --cached --name-only)"
git -C "$ours" restore --staged -- unrelated

# Inspect older snapshots and filter by a literal file path.
[[ $(tool '{"operation":"log","revision":"HEAD^","file":"shared file"}') == *'2026-12-20 initial' ]]
assert_equal '' "$(tool '{"operation":"log","revision":"HEAD^","file":"a note"}')"
[[ $(tool '{"operation":"show","revision":"HEAD^"}') == *initial* ]]
print -r -- base >"$ours/shared file"
output=$(tool '{"operation":"diff","revision":"HEAD^","file":"shared file"}')
[[ $output == *'-A paragraph to recover.'* && $output != *'a note'* ]]
assert_equal $'base\n\nA paragraph to recover.' \
  "$(tool '{"operation":"show","revision":"HEAD^","file":"shared file"}')"
assert_equal 'second addition' "$(tool '{"operation":"show","file":"--force"}')"
git -C "$ours" restore -- 'shared file'
for operation in log diff show; do
  code=0
  output=$(tool '{"operation":"'"$operation"'","revision":"--all"}') || code=$?
  assert_equal 2 "$code"
  assert_equal 'git: revision must not start with -' "$output"
done
assert_equal 'git: invalid input' "$(tool '{"operation":"push","revision":"HEAD"}' || true)"

# An older Git refuses before fetching. The other operations are still available.
mkdir "$tmp/old-git"
export REAL_GIT=$commands[git]
cat >"$tmp/old-git/git" <<'SH'
#!/bin/sh
for arg do
  if [ "$arg" = version ]; then printf 'git version 2.37.9\n'; exit 0; fi
done
exec "$REAL_GIT" "$@"
SH
chmod +x "$tmp/old-git/git"
assert_equal 'git: pull requires Git 2.38 or newer' \
  "$(PATH="$tmp/old-git:$PATH" tool '{"operation":"pull"}' || true)"

# A clean divergence merges and pushes to the upstream name, not the local name.
print -r -- peer >"$theirs/peer"
git -C "$theirs" add peer
git -C "$theirs" commit -qm peer
git -C "$theirs" push -q
code=0
output=$(tool '{"operation":"push"}') || code=$?
(( code == 1 )) && [[ $output == *'Pull first'* ]]
tool '{"operation":"pull"}' >/dev/null
assert_equal peer "$(<"$ours/peer")"
[[ $(git -C "$ours" show -s --format=%P HEAD) == *' '* ]]
tool '{"operation":"push"}' >/dev/null
assert_equal "$(git -C "$ours" rev-parse HEAD)" "$(git --git-dir="$remote" rev-parse refs/heads/published)"
[[ -z $(git --git-dir="$remote" branch --list draft) ]]

# Conflicts leave the local branch, index, and working tree as they were.
git -C "$theirs" pull -q --ff-only
print -r -- theirs >"$theirs/shared file"
git -C "$theirs" commit -qam theirs
git -C "$theirs" push -q
print -r -- ours >"$ours/shared file"
tool '{"operation":"commit","message":"ours","files":["shared file"]}' >/dev/null
head_before=$(git -C "$ours" rev-parse HEAD)
index_before=$(git -C "$ours" write-tree)
code=0
output=$(tool '{"operation":"pull"}') || code=$?
assert_equal 1 "$code"
[[ $output == *'Pull stopped before merging. Conflicting files:'*'shared\ file'* ]]
assert_equal "$head_before" "$(git -C "$ours" rev-parse HEAD)"
assert_equal "$index_before" "$(git -C "$ours" write-tree)"
assert_equal ours "$(<"$ours/shared file")"
[[ ! -e $ours/.git/MERGE_HEAD ]]

git -C "$ours" switch -qc local-only
assert_equal 'git: the current branch has no upstream branch' "$(tool '{"operation":"push"}' || true)"

# A folder laid out like a bare repository can name commands to run, so it is refused.
mkdir -p "$tmp/planted"/{objects,refs}
print -r -- 'ref: refs/heads/main' >"$tmp/planted/HEAD"
cat >"$tmp/planted/config" <<CONFIG
[core]
  repositoryformatversion = 0
  worktree = $tmp/planted
  fsmonitor = touch $tmp/planted-ran
CONFIG
assert_equal 'git: not in a Git working tree' \
  "$(cd -- "$tmp/planted" && "$runner" <<<'{"operation":"status"}' || true)"
[[ ! -e $tmp/planted-ran ]] || fail 'the git tool ran a command from a bare repository'
