#!/usr/bin/env zsh

# Executions cover tool calls and hook output. One mutable block shows the
# running work and its result replaces it in place.

source "${0:A:h:h:h:h}/_helpers.zsh"
sf_test_source libexec/tui/render/main.zsh

typeset -gi COLUMNS=80 LINES=10
typeset -g BUFFER='' CURSOR=0 PREDISPLAY='' POSTDISPLAY=''
zle() { return 0; }

view() {
  sf_tui_transcript "${1:-80}" 100 || fail 'rendering executions failed'
  REPLY=${SF_TUI_VIEWPORT_TEXT%$'\n'}
}
assert_tail() { [[ $REPLY == *"$1" ]] || fail "expected tail: $1" "actual: $REPLY" }
# Content settles at the terminal width, so a narrow case sets it up front.
width() { COLUMNS=$(( $1 + 1 )) }
has_style() { (( ${SF_TUI_VIEWPORT_HIGHLIGHTS[(Ie)$1]} )) }
message() {
  local record=${3-}
  [[ $1 == system ]] || record=${3:-1}
  sf_tui_action message_start "$1" "$record" &&
    sf_tui_action message_delta 0 text "$2" '' &&
    sf_tui_action message_end || fail "cannot present a $1 message"
}

# Standalone activity is an unsafe tail.
sf_tui_reset
sf_tui_terminal_reset
sf_tui_activity_start
view
assert_equal '⠃' "$REPLY"
assert_equal 0 "$SF_TUI_SAFE_ROWS"
sf_tui_action message_start agent 1
sf_tui_action message_end
sf_tui_activity_stop
view
assert_equal '' "$REPLY"

# Visible blocks replace activity; inert blocks resume it.
sf_tui_activity_start
sf_tui_action message_start agent 1
sf_tui_action message_delta 0 text before ''
sf_tui_action message_delta 1 inert '' ''
view
assert_tail $'before\n\n⠃'
sf_tui_action message_delta 2 text after ''
sf_tui_action message_end
view
assert_tail $'before\n\nafter'
sf_tui_activity_stop

# A call is one live entry whose text is replaced by its result.
sf_tui_reset
sf_tui_activity_start
sf_tui_action message_start agent 1
sf_tui_action message_delta 0 inert '' ''
sf_tui_action message_end
sf_tui_action execution_update call_1 tool 'shell · make test'
view
assert_tail $'⛭ shell · make test\n╰ ⠃'
assert_equal 0 "$SF_TUI_SAFE_ROWS"
sf_tui_action execution_end call_1 tool $'shell · failed\ndetail\nexit 1' '' agent '' '' 2
view
[[ $REPLY == '─ agent '*$' 2 ─\n\n'* ]] || fail "tool result lost its record number: $REPLY"
assert_tail $'⛭ shell · failed\n│ detail\n╰ exit 1\n\n⠃'
assert_equal 5 "$SF_TUI_SAFE_ROWS"
sf_tui_activity_stop

# Hook activity borrows the live tool block until the tool settles it.
sf_tui_reset
sf_tui_activity_start
sf_tui_action execution_update hooked tool $'shell\nmake test' '' '' 1
sf_tui_action execution_update h1 notice $'guard\nchecking'
view
assert_tail $'⛭ guard\n│ checking\n╰ ⠃'
sf_tui_action execution_update h1 notice $'guard\napproved'
view
assert_tail $'⛭ guard\n│ approved\n╰ ⠃'
sf_tui_action execution_end hooked tool $'shell\nmake test\ndone'
view
assert_tail $'⛭ shell\n│ make test\n╰ done\n\n⠃'
sf_tui_activity_stop

# A hook settling a tool draft keeps the heading the draft already claimed.
sf_tui_reset
sf_tui_action execution_update hooked tool $'shell\nmake test' '' '' 1
sf_tui_action execution_end h1 context 'guard approved' default agent '' '' 1
view
[[ $REPLY == $'─ agent '*$' 1 ─\n\n↪ guard approved' ]] ||
  fail "hook result lost the tool draft heading: $REPLY"

# A settled result with no running block stands on its own.
sf_tui_reset
sf_tui_action execution_end queued tool 'shell · cancelled'
view
assert_tail $'⛭ shell · cancelled'

# A held turn hides only the spinner.
sf_tui_reset
sf_tui_activity_start
sf_tui_action execution_update permission tool $'shell · pwd\nwaiting'
sf_tui_activity_hold
view
assert_tail $'⛭ shell · pwd\n│ waiting'
sf_tui_activity_start
view
assert_tail $'⛭ shell · pwd\n│ waiting\n╰ ⠃'
sf_tui_action execution_end permission tool 'shell · sandbox denied'
view
assert_tail $'⛭ shell · sandbox denied\n\n⠃'
sf_tui_activity_stop

# Hook notices carry their own glyph and style.
sf_tui_reset
sf_tui_activity_start
SF_TUI_STYLE[execution]='fg=#111111'
SF_TUI_STYLE[activity]='fg=#222222'
sf_tui_action execution_update h1 notice $'project · Inspecting\nfiles'
view
assert_equal $'ℹ project · Inspecting\n│ files\n╰ ⠃' "$REPLY"
has_style 'fg=#111111' || fail 'hook notice did not retain its own style'
has_style 'fg=#222222' || fail 'hook activity did not use the agent style'
sf_tui_action execution_end h1 notice $'project · Ready\nresult'
view
assert_equal $'ℹ project · Ready\n╰ result\n\n⠃' "$REPLY"
assert_equal 2 "$SF_TUI_SAFE_ROWS"
unset 'SF_TUI_STYLE[execution]' 'SF_TUI_STYLE[activity]'
sf_tui_activity_stop

# Empty completion retracts only its own running view.
sf_tui_reset
sf_tui_action execution_update h1 notice 'silent · Working'
sf_tui_action execution_end h1 notice ''
message user ready
view
[[ $REPLY == $'─ user '*$' 1 ─\n\nready' ]] ||
  fail "silent hook activity did not retract: $REPLY"
sf_tui_reset
sf_tui_action execution_update call_1 tool 'shell · Working'
sf_tui_action execution_end h1 notice ''
view
assert_tail $'⛭ shell · Working\n╰ ⠃'

# Loaded results append already settled.
sf_tui_reset
sf_tui_action execution_end h1 notice $'prompt\nfirst\nsecond'
view
assert_equal $'ℹ prompt\n│ first\n╰ second' "$REPLY"
assert_equal 3 "$SF_TUI_SAFE_ROWS"

# Context output is clamped to the configured budget.
sf_tui_reset
SF_TUI_PREVIEW=1
sf_tui_action execution_end h1 context $'probe\nfirst\nsecond\nthird'
view
assert_equal $'↪ probe · ~5 tokens\n┆ first' "$REPLY"
sf_tui_reset
SF_TUI_PREVIEW=0
sf_tui_action execution_end h1 context $'prompt\nfirst\nsecond'
view
assert_equal $'↪ prompt · ~4 tokens' "$REPLY"
SF_TUI_PREVIEW=full

# Every class takes that same budget; only a component override lifts it.
sf_tui_reset
SF_TUI_PREVIEW=1
sf_tui_action execution_end h1 notice $'prompt\nfirst\nsecond'
view
assert_equal $'ℹ prompt · ~4 tokens\n┆ first' "$REPLY"
SF_TUI_PREVIEW=full

# Components may select a fixed limit or bypass the context default.
sf_tui_reset
SF_TUI_PREVIEW=2
sf_tui_action execution_end h1 tool $'probe\nfirst\nsecond\nthird' 1
view
assert_tail $'⛭ probe · ~5 tokens\n┆ first'
# A wrapped header keeps the whole budget for the output below it.
sf_tui_reset
width 20
sf_tui_action execution_end h1 tool $'Read /a/long/file/path.txt\nfirst\nsecond\nthird' 1
view 20
assert_tail $'⛭ Read\n│ /a/long/file/path.\n│ txt · ~5 tokens\n┆ first'
width 79
sf_tui_reset
SF_TUI_PREVIEW=0
sf_tui_action execution_end h1 tool $'probe\nfirst\nsecond' full
view
assert_tail $'⛭ probe\n│ first\n╰ second'
SF_TUI_PREVIEW=full

# A hunk header marks output as a diff; its rows fill the width so backgrounds span it.
sf_tui_reset
SF_TUI_STYLE=( execution fg=gray divider rail
  'syntax.added' 'fg=green,bg=darkgreen'
  'syntax.removed' 'fg=red,bg=darkred' )
width 20
sf_tui_action execution_update diff tool 'edit_file path'
sf_tui_action execution_end diff tool $'edit_file path\n@@ -1 +1 @@\n-old\n+new'
view 20
typeset pad=${(l:14:)""}
assert_tail $'⛭ edit_file path\n│ @@ -1 +1 @@\n│ -old'"$pad"$'\n╰ +new'"$pad"
has_style 'fg=red,bg=darkred' || fail 'diff removal was not highlighted'
has_style 'fg=green,bg=darkgreen' || fail 'diff addition was not highlighted'
has_style 'fg=gray' || fail 'execution text lost its base style'
# The rail keeps its own style; the background starts at the line itself.
typeset removed='fg=red,bg=darkred'
integer at
at=${SF_TUI_VIEWPORT_HIGHLIGHTS[(Ie)$removed]}
assert_equal '-' "${SF_TUI_VIEWPORT_TEXT[SF_TUI_VIEWPORT_HIGHLIGHTS[at - 2] + 1]}"
assert_equal rail "$SF_TUI_VIEWPORT_HIGHLIGHTS[at - 6]"

# A paired edit keeps its line background across word spans and wrapped rows.
sf_tui_reset
sf_tui_action execution_end diff tool $'edit_file path\n@@ -1 +1 @@\n-keep old then more end\n+keep new then more end'
view 20
typeset style emphasis word
for word in old new; do
  [[ $word == old ]] && style=$removed || style='fg=green,bg=darkgreen'
  emphasis=$style,bold
  at=${SF_TUI_VIEWPORT_HIGHLIGHTS[(Ie)$emphasis]}
  (( at )) || fail 'changed word was not emphasized'
  integer word_start=$(( SF_TUI_VIEWPORT_HIGHLIGHTS[at - 2] + 1 ))
  integer word_end=${SF_TUI_VIEWPORT_HIGHLIGHTS[at - 1]}
  assert_equal "$word" "${SF_TUI_VIEWPORT_TEXT[word_start,word_end]}"
  assert_equal "$style" "$SF_TUI_VIEWPORT_HIGHLIGHTS[at + 3]"
done
typeset removal='-keep old then' addition='+keep new then' continuation='more end'
assert_tail $'⛭ edit_file path\n│ @@ -1 +1 @@\n│ '"${(r:18:)removal}"$'\n│ '"${(r:18:)continuation}"$'\n│ '"${(r:18:)addition}"$'\n╰ '"${(r:18:)continuation}"

# Clipping past the safe prefix uses viewport-relative word offsets.
sf_tui_transcript 20 3
emphasis='fg=green,bg=darkgreen,bold'
at=${SF_TUI_VIEWPORT_HIGHLIGHTS[(Ie)$emphasis]}
(( at )) || fail 'clipped viewport lost word emphasis'
assert_equal new "${SF_TUI_VIEWPORT_TEXT[SF_TUI_VIEWPORT_HIGHLIGHTS[at - 2] + 1,SF_TUI_VIEWPORT_HIGHLIGHTS[at - 1]]}"

# A wide character and a tab count as cells, not source characters.
sf_tui_reset
sf_tui_action execution_end diff tool $'edit_file path\n@@ -1 +1 @@\n-界\told\n+界\tnew'
view 20
pad=${(l:9:)""}
assert_tail $'│ -界   old'"$pad"$'\n╰ +界   new'"$pad"

# Output that merely resembles a diff stays plain.
sf_tui_reset
sf_tui_action execution_update plain tool 'shell · run'
sf_tui_action execution_end plain tool $'shell · run\n-old\n+new'
view 20
assert_tail $'⛭ shell · run\n│ -old\n╰ +new'
! has_style 'fg=red,bg=darkred' || fail 'plain execution received diff highlighting'
SF_TUI_STYLE=()

# A sandbox bypass badge leads the identity row in its outcome's style.
sf_tui_reset
SF_TUI_STYLE=( permission fg=blue error fg=red )
sf_tui_action execution_update call_1 tool 'shell · pwd' '' 'requested'
view
assert_tail $'⛭ [sandbox access requested] shell · pwd\n╰ ⠃'
has_style 'fg=blue,bold' || fail 'requested bypass badge was not styled'
sf_tui_action execution_end call_1 tool 'shell · pwd' '' '' 'denied'
view
assert_tail $'⛭ [sandbox access denied] shell · pwd'
typeset badge='fg=red,bold'
at=${SF_TUI_VIEWPORT_HIGHLIGHTS[(Ie)$badge]}
(( at )) || fail 'denied bypass badge was not styled'
assert_equal 23 $(( SF_TUI_VIEWPORT_HIGHLIGHTS[at - 1] - SF_TUI_VIEWPORT_HIGHLIGHTS[at - 2] ))
SF_TUI_STYLE=()

# A leading **label** in the header is bold; later asterisks are literal.
styled() {
  integer at=${SF_TUI_VIEWPORT_HIGHLIGHTS[(Ie)$1]}
  (( at )) || fail "missing style: $1"
  REPLY=${SF_TUI_VIEWPORT_TEXT[SF_TUI_VIEWPORT_HIGHLIGHTS[at - 2] + 1,
    SF_TUI_VIEWPORT_HIGHLIGHTS[at - 1]]}
}
sf_tui_reset
width 79
SF_TUI_STYLE=( execution fg=gray divider rail syntax.strong bold error fg=red )
sf_tui_action execution_end call_1 tool $'**Read-only shell** ls **/*.zsh\nok'
view
assert_tail $'⛭ Read-only shell ls **/*.zsh\n╰ ok'
styled fg=gray,bold
assert_equal 'Read-only shell' "$REPLY"
! has_style fg=red,bold || fail 'a successful result marked its glyph as failed'
sf_tui_reset
sf_tui_action execution_end call_1 tool $'**unclosed header\nok'
view
assert_tail $'⛭ **unclosed header\n╰ ok'
! has_style fg=gray,bold || fail 'an unclosed label was bolded'

# A failed result marks its glyph.
sf_tui_reset
sf_tui_action execution_end call_1 tool $'Shell false\nexit 1' '' '' '' 1
view
styled fg=red,bold
assert_equal ⛭ "$REPLY"
SF_TUI_STYLE=()

# Errors settle a pending execution and close the turn.
sf_tui_reset
sf_tui_action execution_update abandoned tool 'shell · run'
sf_tui_action error Failed broken
view
assert_tail $'⛭ shell · run\n\n✕ Failed\n  broken'
sf_tui_reset
sf_tui_action message_start agent 1
sf_tui_action message_delta 0 text partial ''
sf_tui_action error Failed $'detail one\ndetail two'
view
assert_tail $'partial\n\n✕ Failed\n  detail one\n  detail two'
assert_equal 7 "$SF_TUI_SAFE_ROWS"
message user retry 2
view
[[ $REPLY == *$'─ user '*$' 2 ─\n\nretry' ]] || fail "post-error record: $REPLY"

# Every settled block has one blank row before the next, regardless of kind.
sf_tui_reset
width 79
message system $'\n\nsystem\n\n'
message user $'\nuser\n'
sf_tui_action message_start agent 1
sf_tui_action message_delta 0 reasoning thought 3
sf_tui_action message_end
sf_tui_action execution_end hook notice $'hook\nok'
sf_tui_action error Failed detail
view
[[ $REPLY == *$'system\n\n─ user '* ]] || fail "system boundary: $REPLY"
[[ $REPLY == *$'user\n\n─ agent '* ]] || fail "user boundary: $REPLY"
[[ $REPLY == *$'✎ Reasoning\n╰ thought\n\nℹ hook\n╰ ok\n\n✕ Failed\n  detail' ]] ||
  fail "reasoning, notice, or error boundary: $REPLY"

# Settled rows taller than the terminal budget drain in source order.
sf_tui_reset
sf_tui_terminal_reset
width 20
sf_tui_action execution_update tall tool 'shell · one' '' '' 1
sf_tui_action execution_end tall tool $'shell · one\ntwo\nthree\nfour\nfive'
typeset drained=''
integer batch
for batch in 1 2 3; do
  sf_tui_transcript 20 4 || fail 'rendering a tall execution failed'
  (( ! SF_TUI_SAFE_ROWS )) || {
    sf_tui_terminal_commit || fail 'committing a tall execution failed'
    drained+=$PREDISPLAY$'\n'
  }
done
assert_equal $'─ agent ──────── 1 ─\n\n⛭ shell · one\n│ two\n│ three\n│ four\n╰ five' \
  "${drained%$'\n'}"

print -r -- ok
