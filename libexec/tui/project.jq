# Live core events and loaded durable records become one presentation action
# vocabulary. Actions are arrays of strings; the first element is the type.
# $mode is the starting record policy, $window the known context window, and
# stdin starts with the open live message's drawn blocks, then the batch.

def compact_tokens:
  if . < 1000 then tostring
  elif . < 10000 then
    (((. / 100 | round) / 10) | tostring | sub("\\.0$"; "")) + "k"
  elif . < 999500 then ((. / 1000 | round) | tostring) + "k"
  elif . < 10000000 then
    (((. / 100000 | round) / 10) | tostring | sub("\\.0$"; "")) + "m"
  else ((. / 1000000 | round) | tostring) + "m"
  end;

def usage_text($window):
  (.input_tokens | compact_tokens) + " ↑" +
  (if has("cached_tokens") and .input_tokens > 0 then
     " " + ((.cached_tokens * 100 / .input_tokens) | round | tostring) + "% ⦿"
   else "" end) +
  " " + (.output_tokens | compact_tokens) + " ↓" +
  (if $window == null then ""
   else " " + ((.input_tokens * 100 / $window) | round | tostring) +
     "% of " + ($window | compact_tokens) + " ◔"
   end);

def usage_actions($window):
  if has("usage") then
    [["usage", (.usage | usage_text($window)),
      (.usage.reasoning_tokens? // "" | tostring)]]
  else [] end;

# The provider name is its directory name.
def identity:
  ((.model.provider // "?" | split("/") | last) + "/" + (.model.request.model // "?"));

def model_actions:
  [["identity", identity]];
def commands_actions: [["commands"] + (.profile.commands // [])];

# Component names drop their directory prefix. A disabled sandbox has no
# grant counts.
def details_actions:
  def names(kind):
    [.profile[kind][]? | sub("^.*" + kind + "/"; "")] | join(", ");
  [["details", names("tools"), names("commands"), names("hooks")] +
    (.profile |
      if .sandbox != false then
        [.sandbox // "default" | if type == "array" then . else [.] end |
          map(split("/") | last) | join(" or ")] +
        [("read", "write", "domains") as $kind |
          [.config[]? | objects | .sandbox.access[$kind][]?] | length | tostring]
      else ["", "", "", ""] end)];

# A result or draft carries its own preview hint.
def preview: .user_preview_lines // "default" | tostring;
def clip: if length > 300 then .[0:300] + "…" else . end;

# Context and notice select presentation styling.
def hook_class: if has("model_content") then "context" else "notice" end;
# The core marks sandbox requests so that no template can hide them. The
# client draws the badge; an empty template still shows the tool name.
def result_text:
  .user_text // .name // "";
def badge:
  if .sandbox_access == "session" then "approved for session" else .sandbox_access // "" end;
def failed: if .exit_code != 0 then "1" else "" end;
def line: [.record_line // empty | tostring];

def message_actions($role; $text):
  if ($text | test("[^\n]")) then
    [["message_start", $role] + line, ["message_delta", "0", "text", $text, ""],
     ["message_end"]]
  else [] end;

# Deltas join into readable blocks the way the core joins a cancelled response:
# a delta of another kind starts the next block.
def delta_kind: if .type == "_assistant_reasoning_delta" then "reasoning" else "text" end;
def draw($delta):
  ($delta | delta_kind) as $kind |
  if .[-1].type? == $kind then .[-1].text += $delta.text
  else . + [{type:$kind, text:$delta.text}] end;

# A response draws its blocks after whatever its deltas already drew. $drawn is
# null when no live message is open.
def response_actions($drawn):
  . as $response |
  # Final-only empty reasoning does not take a slot when aligning live blocks.
  (reduce (.content | to_entries[] | select(.value.type | IN("text", "reasoning"))) as $block
    ([]; if ($drawn | length) > 0 and $block.value.type == "reasoning" and $block.value.text == "" and
            ($drawn[length] | .type != "reasoning" or .text != "")
         then . else . + [$block.key] end)) as $readable |
  ([.content[] | select(.type == "reasoning" and (.text | test("[^\n]")))] | length) as $thoughts |
  (if $drawn == null then [["message_start", "agent"] + line] else [] end) +
  [.content | to_entries[] | . as $block |
    if (.value.type | IN("text", "reasoning")) then
      ($readable | index($block.key) | select(. != null)) as $n |
      (($drawn // [])[$n].text // "") as $shown |
      (if .value.text | startswith($shown) then .value.text[($shown | length):] else "" end) as $rest |
      # A block its deltas drew completely is already on screen.
      if $n < ($drawn // [] | length) and $rest == "" then empty else
        ["message_delta", ($n | tostring), .value.type, $rest,
         (if .value.type == "reasoning" and $thoughts == 1 and (.value.text | test("[^\n]")) and
             ($response.usage.reasoning_tokens? != null)
          then ($response.usage.reasoning_tokens | tostring) else "" end)]
      end
    else ["message_delta", (.key | tostring), "inert", "", ""]
    end] +
  [["message_end"]];

def record_actions($mode; $window; $drawn; $calls):
  if .type == "assistant" then
    response_actions($drawn) +
    (if .stop == "length" then
       [["execution_end", "length", "notice", "Response incomplete.", "full", "", "", ""] + line]
     else [] end) + usage_actions($window)
  elif .type == "user" then
    .content[0].text as $text |
    message_actions("user"; $text) +
    [["prompt", $text, $mode]]
  elif .type == "error" then
    (.user_text | split("\n")) as $lines |
    [["error", $lines[0], ($lines[1:] | join("\n"))]]
  elif .type == "tool_result" then
    (.user_text // (if has("sandbox_access") then $calls[.id] else null end) // "") as $text |
    [["execution_end", .id, "tool", $text, preview, "agent", badge, failed] + line]
  elif .type == "hook_result" then
    [["execution_end", .id, hook_class, result_text, preview,
      (if .lifecycle == "session_start" then "system" else "" end), "", ""] + line]
  elif .type == "command_context" then
    [["execution_end", "command", "notice", .user_text, "full", "", "", ""] + line]
  elif .type == "session" then
    [.cwd // empty | ["cwd", .]] + commands_actions + details_actions + model_actions +
    if $mode == "load" then message_actions("system"; .profile.system[0].text // "") else [] end
  elif .type == "state_update" then []
  else error("unsupported record: " + (.type | tostring))
  end;

# $drawn already includes this event.
def event_actions($window; $drawn):
  if .type == "_assistant_start" then [["message_start", "agent"] + line]
  elif .type | IN("_assistant_message_delta", "_assistant_reasoning_delta") then
    [["message_delta", ($drawn | length - 1 | tostring), delta_kind, .text, ""]]
  # A tool draft names its tool.
  elif .type == "_execution_start" then
    [["execution_update", .id, (if has("name") then "tool" else "notice" end), result_text,
      preview, badge]]
  # Show everything being granted: the access, or the whole call when unrestricted.
  elif .type == "_tool_permission_request" then
    (.access.unrestricted // false) as $bypass |
    (.tool.input | tojson | if $bypass then . else clip end) as $operation |
    (if $bypass then "Full permissions (this call only)"
     else [.access | to_entries[] | .key as $kind | .value[] | $kind + " " + .] |
       join("\n")
     end) as $preview |
    [["permission", .id, .tool.name,
      ("Operation:\n" + $operation + "\nAccess:\n" + $preview),
      (.reason // ""), (.timeout | tostring), (if $bypass then "bypass" else "listed" end)] +
      if .reviewing then ["checking"] else [] end]
  elif .type == "_tool_permission_review" then
    [["permission_review", .id, .decision, .reason]]
  elif .type == "_tool_permission_update" then
    [["permission_update", .id, .decision, (.timeout | tostring)]]
  elif .type == "_tool_permission_end" then [["permission_end", .id]]
  elif .type == "_session_switch" then [["switch", .path] + [.draft // empty]]
  elif .type == "_notice" then [["notice", .user_text]]
  elif .type == "_session_load" then [["session", .path]]
  else error("unsupported event: " + (.type | tostring))
  end;

def nul_safe: gsub("\u0000"; "�");

(input | fromjson) as $drawn |
[inputs | fromjson] |
reduce .[] as $line (
  {mode: $mode, window: (if $window == "" then null else ($window | tonumber) end),
   drawn: $drawn, line: $line_no, calls: $calls, actions: []};
  ($line.type | startswith("_") | not) as $durable |
  if $durable and .line != null then .line += 1 else . end |
  . as $state |
  # A live message stays open from its start until a record or a load.
  ($line |
    if .type == "_assistant_start" then []
    elif .type | IN("_assistant_message_delta", "_assistant_reasoning_delta") then
      $state.drawn // [] | draw($line)
    elif (.type // "" | startswith("_")) and .type != "_session_load" then $state.drawn
    else null end) as $drawn |
  ($line |
    if $target != null and $state.line != $target then []
    elif .type == "_assistant_start" and $state.line != null then
      .record_line = ($state.line + 1) | event_actions($state.window; $drawn)
    elif $durable | not then event_actions($state.window; $drawn)
    else .record_line = $state.line | record_actions($state.mode; $state.window; $state.drawn; $state.calls) end) as $emitted |
  .actions += $emitted |
  .drawn = $drawn |
  if $line.type == "_session_load" then .mode = "load" | .line = 0 | .calls = {}
  elif $line.type == "assistant" then
    .calls = ([$line.content[] | select(.type == "tool_call") | {key:.id,value:.name}] | from_entries)
  elif $line.type == "_execution_start" and $line.name != null then .calls[$line.id] = $line.name
  elif $line.type == "tool_result" then del(.calls[$line.id])
  elif $line.type == "_session_switch" then .line = null | .drawn = null
  elif $line.type == "session" then
    .window = ($line.model.context_window // null)
  else . end
) |
# The state for the next batch leads, then fields are NUL-joined and each
# action ends with a record separator.
([.mode, (.window // "" | tostring), (.drawn | tojson), (.line | tojson), (.calls | tojson)] | join("\u0000")), "\u001e",
(.actions[] |
  if any(.[]; type != "string") then error("invalid action field")
  else ([.[] | nul_safe] | join("\u0000")), "\u001e" end)
