# Durable record validity and transcript order. Records are read left to right;
# each view projects the state this reduction reaches. lib/profile.jq owns the
# header, which validates the profile nested inside it.
#
# Repeated primitives are deliberate; see AGENTS.md.

def nul_free_string: type == "string" and (index("\u0000") | not);
def identifier: type == "string" and test("^[A-Za-z0-9_-]+$");
def tool_name: type == "string" and test("^[A-Za-z_][A-Za-z0-9_-]*$");
def token_count:
  type == "number" and floor == . and . >= 0 and . <= 9007199254740991;

def token_usage:
  type == "object" and
  ((keys - ["input_tokens", "output_tokens", "cached_tokens", "reasoning_tokens"]) |
    length == 0) and
  (.input_tokens | token_count) and (.output_tokens | token_count) and
  (if has("cached_tokens") then
     (.cached_tokens | token_count) and .cached_tokens <= .input_tokens
   else true end) and
  (if has("reasoning_tokens") then .reasoning_tokens | token_count else true end);

def record_lifecycle:
  IN("session_start", "user_prompt_submit", "permission_request", "pre_tool_use",
    "post_tool_use", "stop");

def canonical_text:
  type == "object" and keys == ["text", "type"] and
  .type == "text" and (.text | type == "string");

# Transcript images are inline data URIs, never references.
def canonical_image:
  type == "object" and keys == ["type", "url"] and .type == "image" and
  (.url | type == "string" and
    test("^data:image/(png|jpeg|gif|webp);base64,[A-Za-z0-9+/]+={0,2}$"));

def canonical_content_part: canonical_text or canonical_image;

def canonical_reasoning:
  type == "object" and
  (keys == ["text", "type"] or keys == ["opaque", "text", "type"]) and
  .type == "reasoning" and (.text | type == "string") and
  ((has("opaque") | not) or (.opaque | type == "object"));

def canonical_tool_call:
  type == "object" and keys == ["id", "input", "name", "type"] and
  .type == "tool_call" and (.id | identifier) and (.name | tool_name) and
  (.input | type == "object");

# The prompt text leads, followed by any attached images.
def canonical_user_message:
  type == "object" and .type == "user" and
  keys == ["content", "type"] and
  (.content | type == "array" and (.[0] | canonical_text) and
    all(.[1:][]; canonical_image)) and
  (.content[0].text | nul_free_string);

# Relative to the prompt, so retained turns keep their boundary after compaction.
def canonical_user_record:
  (del(.submission_records) | canonical_user_message) and
  (if has("submission_records") then
     .submission_records | type == "number" and floor == . and . > 0
   else true end);

def sandbox_domain:
  nul_free_string and (test("[[:cntrl:]]") | not) and
  test("^(\\*\\.)?([A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?\\.)*[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$");

def sandbox_state_name: startswith("sandbox/");
def canonical_sandbox_grants:
  type == "object" and keys == ["domains", "read", "write"] and
  all(.read, .write; type == "array" and all(.[]; nul_free_string and startswith("/") and
    (test("[[:cntrl:]]") | not))) and
  (.domains | type == "array" and all(.[]; sandbox_domain and ascii_downcase == .));

def canonical_state_update:
  type == "object" and .type == "state_update" and keys == ["name", "type", "value"] and
  (.name | type == "string" and length <= 128 and
    test("^[A-Za-z0-9][A-Za-z0-9_.:/-]*\\z")) and
  (if .name | sandbox_state_name then
     (.name | ltrimstr("sandbox/") | tool_name) and
     (.value == null or (.value | canonical_sandbox_grants))
   else true end);

def canonical_error:
  type == "object" and .type == "error" and
  keys == ["type", "user_text"] and
  (.user_text | nul_free_string) and .user_text != "";

def preview_hint:
  . == "full" or (type == "number" and floor == . and . >= 0 and . <= 2147483647);

# A settled result: its REQUIRED fields plus optional content, display text,
# and a preview hint.
def result_fields($required):
  type == "object" and
  ((keys - ($required + ["model_content", "type", "user_preview_lines", "user_text"])) |
    length == 0) and
  (($required - keys) | length == 0) and
  (if has("user_text") then .user_text | type == "string" and length > 0 else true end) and
  (if has("model_content") then .model_content | type == "array" and length > 0 and
    all(.[]; canonical_content_part) else true end) and
  ((has("user_preview_lines") | not) or (.user_preview_lines | preview_hint));

# A settled sandbox access request records whether it was approved, and
# whether for the session.
def canonical_tool_result:
  .type == "tool_result" and (del(.sandbox_access) |
    result_fields(["exit_code", "id"])) and
  ((has("sandbox_access") | not) or
    (.sandbox_access | IN("approved", "session", "denied", "cancelled"))) and
  (.id | identifier) and
  (.exit_code | type == "number" and floor == . and . >= 0 and . <= 255);

def canonical_command_context:
  .type == "command_context" and keys == ["model_content", "type", "user_text"] and
  (.model_content | type == "array" and length > 0 and all(.[]; canonical_content_part)) and
  (.user_text | type == "string");

def canonical_hook_result:
  .type == "hook_result" and
  (del(.action, .reason) | result_fields(["id", "lifecycle"])) and
  (.lifecycle | record_lifecycle) and
  (.id | test("^[1-9][0-9]*$")) and
  (if has("action") then .action == "deny" and
    (.lifecycle | IN("user_prompt_submit", "permission_request", "pre_tool_use", "stop")) and
    ((has("reason") | not) or (.reason | type == "string"))
   else has("reason") | not end);

def response_calls: [.content[] | select(.type == "tool_call")];

# One complete provider response. Only a tool-calling stop carries calls.
def canonical_response:
  type == "object" and .type == "assistant" and
  ((keys - ["content", "stop", "type", "usage"]) | length == 0) and
  ((["content", "stop", "type"] - keys) | length == 0) and
  (.stop | IN("end", "tool_calls", "length", "cancelled")) and
  ((has("usage") | not) or (.usage | token_usage)) and
  (.content | type == "array" and
    all(.[]; canonical_text or canonical_reasoning or canonical_tool_call)) and
  (response_calls as $calls |
    if .stop == "tool_calls" then
      ($calls | length) > 0 and (([$calls[].id] | unique | length) == ($calls | length))
    else ($calls | length) == 0 end);

def text_part: {type:"text",text:.};

def merge_text:
  reduce .[] as $part ([];
    if $part.type == "text" and .[-1].type? == "text" then .[-1].text += $part.text
    else . + [$part] end);

# Hook results from one lifecycle share a group.
def render_context:
  [("<hook name=\"\(.lifecycle | @html)\">\n" | text_part),
    (.contents[] | .[],
      (if .[-1].type == "text" and (.[-1].text | endswith("\n")) then empty
       else "\n" | text_part end)),
    ("</hook>" | text_part)] | merge_text;

def add_hook_context($record):
  ([to_entries[] | select(.value.lifecycle? == $record.lifecycle) | .key] | first) as $index |
  if $index == null then . + [{lifecycle:$record.lifecycle,contents:[$record.model_content]}]
  else .[$index].contents += [$record.model_content] end;

def join_context($context; $content):
  [($context[] | render_context), ($content | select(length > 0))] |
  [to_entries[] | (if .key > 0 then "\n\n" | text_part else empty end), .value[]] | merge_text;

def context_message($context; $request):
  {type:"user", content:join_context($context; [$request | select(. != "") | text_part])} |
  if .content == [] then .content = ["" | text_part] else . end;

def session_state:
  reduce .[] as $record
    ({next:"user", calls:[], context:[], command_context:[], hooks:{}, messages:[], response:null,
      call_total:0};
      if ($record | canonical_state_update) then .
      elif ($record | canonical_command_context) then
        # A fork can end mid-batch. Recovery results must not consume command context.
        .command_context |= add_hook_context($record + {lifecycle:"command"})
      elif ($record | canonical_hook_result) then
        if .hooks[$record.id] then
          error("repeated hook id: " + $record.id)
        else
          .hooks[$record.id] = true |
          (if $record.lifecycle == "stop" and $record.action? == "deny" then
             .next = "assistant"
           else . end) |
          if ($record | has("model_content") | not) then .
          # Post-tool context annotates the result it follows.
          elif $record.lifecycle == "post_tool_use" and (.context | length) == 0 and
              .messages[-1].type? == "tool_result" then
            .messages[-1].parts |= add_hook_context($record)
          else .context |= add_hook_context($record) end
        end
      elif ($record | canonical_error) then
        .next = "user" | .calls = [] | .response = null
      elif ($record | canonical_user_record) then
        if (.calls | length) != 0 then error("user request before tool results settled") else . end |
        .messages += [context_message(.command_context + .context; $record.content[0].text) |
          .content += $record.content[1:]] |
        .context = [] | .command_context = [] | .next = "assistant"
      elif ($record | canonical_response) then
        if .next == "assistant" then .
        else error("response outside a turn") end |
        (if (.context | length) == 0 then .
         else .messages += [context_message(.context; "")] | .context = [] end) |
        ($record | response_calls) as $calls |
        .call_total = ($calls | length) |
        if ($calls | length) == 0 then
          .messages += [$record | del(.usage)] | .next = "user"
        else .calls = $calls | .response = $record | .next = "tool_result" end
      elif ($record | canonical_tool_result) then
        (if (.calls | length) == 0 then error("tool result without a call")
         else .calls[0] end) as $call |
        if $call.id != $record.id then
          error("tool result does not settle its call: " + $record.id)
        else . end |
        (if .response == null then .
         else
           .messages += [.response | del(.usage) |
             .content = [.content[] | select(.type != "tool_call")]] |
           .response = null
         end) |
        .messages += [{type:"tool_call", id:$call.id, name:$call.name, input:$call.input},
          {type:"tool_result", call_id:$call.id, name:$call.name,
           exit_code:$record.exit_code, parts:.context,
           result:($record.model_content // [])}] |
        .context = [] |
        .calls = .calls[1:] |
        .next = (if (.calls | length) == 0 then "assistant" else "tool_result" end)
      else error("unrecognized session record") end);

# A response awaiting results reaches no request, and trailing context waits
# here for the request that carries it. Context leads the result parts.
def state_messages:
  [.messages[] |
    if .type == "tool_result" then
      .content = join_context(.parts; .result) |
      del(.parts, .result)
    else . end] +
  if (.context | length) == 0 then [] else [context_message(.context; "")] end;

def session_messages: session_state | state_messages;
