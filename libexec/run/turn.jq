# The turn's reductions of its log. This is a program prelude, not a module:
# each caller appends the body it runs, because jq cannot compile a module
# definition that calls another module's non-leaf definition, and compiles
# only the definitions a body reaches.

include "lib/fields";
include "lib/profile";
include "lib/session";
include "lib/provider";
include "libexec/run/sandbox-defaults";

# The access a call requests, as {access, reason}, {problem}, or null for none.
# Models that fill every schema field send empty requests, so null, false, "",
# and an object listing nothing all mean none, whatever its reason. Domains are
# case-insensitive.
def requested_access:
  if . == null or . == false or . == "" then null
  elif type != "object" then {problem:"request_sandbox_access must be an object"}
  elif (keys - ["read", "write", "domains", "unrestricted", "reason"]) != [] then
    {problem:"request_sandbox_access only takes read, write, domains, unrestricted, and reason"}
  elif any(.read, .write, .domains; . != null and
      (type != "array" or any(.[]; type != "string" or length == 0))) then
    {problem:"request_sandbox_access read, write, and domains must be arrays of nonempty strings"}
  elif (.unrestricted // false | type) != "boolean" then
    {problem:"request_sandbox_access unrestricted must be true or false"}
  else
    ([.read, .write, .domains | .[]?] | length > 0) as $listed |
    if ($listed or .unrestricted) | not then null
    elif (.reason | type == "string" and test("\\S")) | not then
      {problem:"request_sandbox_access requires a reason"}
    elif (.reason | length) > 1000 then
      {problem:"request_sandbox_access reason must be at most 1000 characters"}
    elif .unrestricted then
      if $listed then {problem:"request_sandbox_access unrestricted takes no read, write, or domains"}
      else {access:{unrestricted:true},reason} end
    elif any(.domains[]?; sandbox_domain | not) then
      {problem:"request_sandbox_access domains must be hostnames or *.hostname"}
    else {access:{read:(.read // []),write:(.write // []),
      domains:(.domains // [] | map(ascii_downcase))},reason} end
  end;

def session_grants:
  reduce (.[] | select(.type == "state_update" and (.name | sandbox_state_name))) as $record
    ({}; ($record.name | ltrimstr("sandbox/")) as $tool |
      if $record.value == null then del(.[$tool]) else .[$tool] = $record.value end);

def add_sandbox_grants($grants):
  reduce ($grants // {} | to_entries[]) as {$key, $value} (.;
    if $value == [] then . else .[$key] |= (. // []) + ($value - (. // [])) end);

def sandbox_view($profile; $tools; $grants; $sandbox):
  if $profile.sandbox != false then $sandbox + {grants:$grants, tools:(
    reduce ($tools[] | select(.manifest.sandbox != false)) as $tool ({};
      .[$tool.name] = ($profile.config[$tool.name].sandbox.access // {} |
        add_sandbox_grants($grants[$tool.name]))))}
  else null end;

def selected_tool($tools; $name):
  first($tools[] | select(.name == $name)) // null;

# Everything execution and settlement need for one call.
def tool_plan($profile; $tool; $call; $turn; $max_capture):
  $call.id as $id | $call.name as $name | $call.input as $input |
  ($tool.manifest // {}) as $manifest |
  # Hooks and the tool see the operation without the model's access request.
  ($input | del(.request_sandbox_access)) as $operation |
  ($profile.sandbox != false and $manifest.sandbox != false) as $sandboxable |
  (if $tool == null or ($sandboxable | not) then {status:"none"}
   else $input.request_sandbox_access |
     requested_access |
     if . == null then {status:"none"}
     elif .problem then {status:"invalid",reason:.problem}
     else {status:"pending",reason,access} end
   end) as $permission |
  {id:$id, name:$name,
   request:{turn_id:$turn,tool_name:$name,tool_use_id:$id,tool_input:$operation},
   component:{template:$manifest.user_text, input:$input,
     draft:({type:"_execution_start",id:$id,name:$name,
       user_text:render_template($manifest.user_text; {input:$input})} +
       ($manifest | with_entries(select(.key == "user_preview_lines"))) +
       if $permission.status == "pending" then {sandbox_access:"requested"} else {} end)},
   access_status:$permission.status,
   permission_reason:($permission.reason // ""),
   access:($permission.access // null),
   executable:($tool.command // ""),
   config:$manifest.config,
   environment:(($tool.manifest.environment // []) | join(" ")),
   max_capture:(if $manifest.max_capture_kb then $manifest.max_capture_kb * 1024 else $max_capture end),
   execution_input:$operation,
   # The paths a call names. A "/**" declaration takes a folder's files.
   paths:($manifest.sandbox | objects // {} | .paths // {} | map_values(
     rtrimstr("/**") as $field | {field:$field, tree:endswith("/**"),
       path:(if $operation | has($field) then $operation[$field]
         else $manifest.input_schema.properties[$field].default end)})),
   sandbox:$sandboxable};

def tool_refusal($reason; $exit_code):
  {output:{stdout:$reason,stderr:$reason,exit_code:$exit_code},ran:false};

# Stdout leads any other model content. An unanswered sandbox request keeps
# no badge unless the tool ran, which implies approval.
def tool_result($component; $outcome):
  ($component.draft | del(.name, .user_text)) + {type:"tool_result",
    exit_code:$outcome.output.exit_code,
    user_text:render_template($component.template; $component + $outcome),
    model_content:([$outcome.output.stdout | select(. != "") | text_part] +
      ($outcome.content // []))} |
  if .sandbox_access != "requested" then .
  elif $outcome.ran then .sandbox_access = "approved"
  else del(.sandbox_access) end |
  with_entries(select(.value != "" and .value != [])) |
  if canonical_tool_result then . else error("invalid tool result") end;

# Results for every pending call. The call that was running when the turn
# ended, if ACTIVE, settles as interrupted; later calls settle with REASON,
# and their sandbox requests as cancelled.
def settled_calls($state; $profile; $tools; $turn; $max_capture; $active; $reason):
  $state.calls | to_entries[] |
  tool_plan($profile; selected_tool($tools; .value.name); .value; $turn; $max_capture) as $plan |
  if .key == 0 and $active then
    tool_result($plan.component; tool_refusal("tool call interrupted"; 126) | .ran = true)
  else
    tool_result($plan.component |
      if .draft.sandbox_access == "requested" then .draft.sandbox_access = "cancelled"
      else . end; tool_refusal($reason; 126))
  end;

# The parsed records of a complete session file read as one raw string.
def session_records:
  split("\n") as $lines |
  if $lines[-1] != "" or ($lines | length) < 2 or any($lines[0:-1][]; length == 0) then
    error("incomplete session")
  else $lines[0:-1] | map(fromjson) end |
  if .[0] | canonical_session_header then . else error("invalid session header") end;

def value: if type == "string" then . else tojson end;

# What a run needs from its session before the turn begins.
def opened($records; $share; $home):
  ($records[0] | header_expand($share; $home)) as $header |
  ($records[1:] | session_state) as $state |
  entry("profile"; $header.profile | tojson),
  entry("model"; $header.model | tojson),
  entry("cwd"; $header.cwd),
  entry("turn_id"; [$records[1:][] | select(.type == "user")] | length + 1 | tostring),
  entry("hook_id";
    [$records[1:][] | select(.type == "hook_result") | .id | tonumber] |
    ((max // 0) + 1) | tostring),
  entry("pending"; $state.next != "user" | tostring);

# The plan's paths and rules as lines, for the shell to check against files.
def path_lines:
  def plain: type == "string" and . != "" and (test("[[:cntrl:]]") | not);
  .unrestricted = (.access.unrestricted // false) |
  .path_rules = (.sandbox_rules | {read:(.read + .write), write, deny_read, deny_write} |
    [to_entries[] | .key as $kind | .value[] | $kind, .] | join("\n")) |
  .path_checks = (
    [(.access // {} | {read,write} | to_entries[] | .key as $kind | .value[]? | [$kind, "asked", .]),
     (.paths | to_entries[] | [.key, "named", .value.path])] |
    if all(.[]; .[2] | plain) then add // [] | join("\n") else "invalid" end) |
  .path_trees = ([.paths[] | select(.tree and (.path | plain)) | .field, .path] | join("\n"));

# The log's next effect: request, tool, or user once the latest response called
# nothing.
def step($records; $share; $home; $tools; $max_capture; $turn):
  ($records[0] | header_expand($share; $home)) as $header |
  ($records[1:] | session_state) as $state |
  if $state.next == "tool_result" then
    entry("next"; "tool"),
    entry("call_index"; $state.call_total - ($state.calls | length) + 1 | tostring),
    ($records | session_grants) as $grants |
    $state.calls[0] as $call |
    selected_tool($tools; $call.name) as $tool |
    (tool_plan($header.profile; $tool; $call; $turn; $max_capture) as $plan |
      ($grants[$plan.name] // {read:[],write:[],domains:[]}) as $kept |
      $plan | .grants = $kept |
      .sandbox_rules = (sandbox_defaults + (($tool.manifest.sandbox | objects | .access) // {}) |
        add_sandbox_grants($kept) | add_sandbox_grants({read:[$share + "/lib"]})) |
      path_lines | to_entries[] | entry(.key; .value | value))
  elif $state.next == "assistant" then
    (provider_request($header.model; ($header.profile.system[0].text // "");
      ($state | state_messages); model_tools($header.profile; $tools)) //
      error("cannot prepare provider request")) as $request |
    entry("next"; "request"),
    entry("request"; $request | tojson),
    entry("provider"; $header.model.provider)
  else
    ([$records[] | select(.type == "assistant")] | last) as $response |
    entry("next"; "user"),
    entry("response"; $response | tojson),
    entry("text";
      [$response.content[]? | select(.type == "text") | .text] | join("") | sub("\n+$"; ""))
  end;

# Any partial response and a result for every pending call, then the error.
def settle($log; $share; $home; $tools; $max_capture; $active; $partial; $reason; $message):
  (($partial | provider_delta_response),
   (($log | session_records) as $records |
     settled_calls($records[1:] | session_state;
       $records[0] | header_expand($share; $home) | .profile; $tools;
       [$records[1:][] | select(.type == "user")] | length; $max_capture; $active; $reason)),
   {type:"error",user_text:$message}) | tojson | field;
