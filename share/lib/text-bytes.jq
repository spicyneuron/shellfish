# Bytes of model-visible text in one record. Images and tool definitions are not counted.
def text_bytes:
  (if .type == "user" or .type == "assistant" then
     [.content[] | if .type == "tool_call" then (.input | tojson)
       else .text // empty end]
   elif .type | IN("tool_result", "hook_result", "command_context") then
     [.model_content[]? | .text // empty]
   elif .type == "session" then [.profile.system[].text]
   else [] end) | map(utf8bytelength) | add // 0;
