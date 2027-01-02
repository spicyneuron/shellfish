#!/usr/bin/env zsh

source "${0:A:h:h:h}/_helpers.zsh"
sf_test_source lib/profile.zsh lib/environment.zsh lib/session.zsh

SF_ERROR='earlier failure'
sf_jq_fields -n '"value\u0000ok\u0000"'
assert_equal value "$reply[1]"
assert_equal 'earlier failure' "$SF_ERROR"
if sf_jq_fields -n 'error("projection failed")'; then fail 'invalid projection succeeded'; fi
[[ $SF_ERROR == *'projection failed'* ]] || fail 'projection omitted its diagnostic'
if sf_jq_fields -n '"partial\u0000"'; then fail 'incomplete projection succeeded'; fi
[[ $SF_ERROR == *partial* ]] || fail 'incomplete projection omitted its diagnostic'

typeset profile tool_name
typeset -r fixture_provider="$ROOT/tests/fixtures/provider"
sf_test_tmp profile
sf_test_config
mkdir -p "$tmp/home"
export HOME="${tmp:A}/home"

sf_test_model fixture '{"provider": "'"$fixture_provider"'", "request": {"model": "m"}}'
sf_test_model work '{
  "provider": "@providers/openai_chat",
  "context_window": 128000,
  "request": {"model": "configured", "temperature": 0.2, "reasoning": {"effort": "low"}}
}'
sf_test_model high '{"request": {"reasoning": {"effort": "high"}}}'
sf_test_profile work '{}'

# -m selects the model, and repeated -m items merge left to right.
sf_profile_resolve_args -p work -m work -m high
jq -e --arg provider "$ROOT/share/providers/openai_chat" '
  .model == {provider:$provider, endpoint:"https://api.openai.com/v1/chat/completions",
    context_window:128000,
    request:{model:"configured",temperature:0.2,reasoning:{effort:"high"}}} and
  .profile == {system:[],tools:[],commands:[],hooks:[]} and
  keys == ["model", "profile"]
' <<<"$REPLY" >/dev/null || fail 'model files did not merge in order'
sf_profile_resolve_args -p work -m work -m high -m '{"request":{"temperature":0.7}}' \
  -m '{"request":{"seed":4}}'
jq -e '.model.request == {model:"configured",temperature:0.7,seed:4,reasoning:{effort:"high"}}' \
  <<<"$REPLY" >/dev/null || fail 'model overrides applied in the wrong order'
sf_profile_resolve_args -p work -m fixture
jq -e '.model.request == {model:"m"} and (.model.provider | endswith("/tests/fixtures/provider")) and
  (.model | has("context_window") | not)' <<<"$REPLY" >/dev/null ||
  fail 'a selected model did not stand alone'

# Without -m, models/default is the model.
sf_test_model default '{"provider": "@providers/openai_chat", "request": {"model": "fallback"}}'
sf_profile_resolve_args -p work
jq -e '.model.request.model == "fallback"' <<<"$REPLY" >/dev/null ||
  fail 'models/default was not the default model'
sf_profile_resolve_args -p work -m fixture
jq -e '.model.request.model == "m"' <<<"$REPLY" >/dev/null ||
  fail 'models/default merged under a selected model'
rm "$SF_TEST_CONFIG/models/default.jsonc"

# A model file endpoint overrides the provider manifest; null disables discovery.
sf_test_model local '{"endpoint": "http://127.0.0.1:8080/v1/chat/completions", "context_window": null}'
sf_profile_resolve_args -p work -m work -m local
jq -e '.model.endpoint == "http://127.0.0.1:8080/v1/chat/completions" and
  .model.context_window == null' <<<"$REPLY" >/dev/null || fail 'model endpoint was not applied'

# Nested names select by relative path.
mkdir -p "$SF_TEST_CONFIG/system"
print -r -- 'nested' >"$SF_TEST_CONFIG/system/prompt.md"
print -r -- '#!/bin/sh' | sf_test_hook "$SF_TEST_CONFIG/hooks/stop" '{"on":"stop"}'
sf_test_model openai/sol '{"provider": "openai_chat", "request": {"model": "sol"}}'
sf_test_profile openai/sol '{"system": ["prompt.md"], "hooks": ["stop"]}'
sf_profile_resolve_args -p openai/sol -m openai/sol
jq -e --arg root "${SF_TEST_CONFIG:A}" '
  .model.request.model == "sol" and .profile.tools == [] and
  .profile.system == [{text:"nested"}] and
  .profile.hooks == [$root + "/hooks/stop"]' <<<"$REPLY" >/dev/null

# A path is taken as written, and "@" is the bundled root.
sf_profile_resolve_args -p "$SF_TEST_CONFIG/profiles/openai/sol.jsonc" \
  -m "$SF_TEST_CONFIG/models/openai/sol.jsonc" -m '{"provider": "@providers/openrouter"}'
jq -e '.model.request.model == "sol" and (.model.provider | endswith("/share/providers/openrouter"))' \
  <<<"$REPLY" >/dev/null || fail 'path references did not select their files'

# "./" and "../" are relative to the file that wrote them, or to the working
# directory for a flag.
typeset kit="$tmp/kit"
mkdir -p "$kit/profiles" "$kit/models" "$kit/system"
print -r -- 'kit' >"$kit/system/kit.md"
cp -R "$ROOT/tests/fixtures/provider" "$tmp/tests-provider"
print -r -- '{"provider": "./../../tests-provider", "request": {"model": "kit"}}' \
  >"$kit/models/kit.jsonc"
print -r -- '{"tools":["shell"], "config":{"shell":{"sandbox":{"access":{"read":["./data", "../system"]}}}},
  "system":["../system/kit.md"]}' \
  >"$kit/profiles/kit.jsonc"
sf_profile_resolve_args -p "$kit/profiles/kit.jsonc" -m "$kit/models/kit.jsonc"
jq -e --arg kit "${kit:A}" --arg provider "${tmp:A}/tests-provider" '
  .model.provider == $provider and .profile.system == [{text:"kit"}] and
  .profile.config.shell.sandbox.access.read == [$kit + "/profiles/data", $kit + "/system"]
' <<<"$REPLY" >/dev/null || fail 'config-relative references did not resolve from their files'
(
  cd "$kit"
  sf_profile_resolve_args -p ./profiles/kit.jsonc -m ./models/kit.jsonc
  jq -e '.model.request.model == "kit"' <<<"$REPLY" >/dev/null
) || fail 'flag-relative references did not resolve from the working directory'

# Config options layer over the profile, keeping each path relative to its source.
(
  cd "$kit"
  sf_profile_resolve_args --config '{
    "shell":{"sandbox":{"access":{"write":["./out"]}}},
    "settings":{"nested":{"keep":true,"items":[1]}}
  }' -p ./profiles/kit.jsonc -m ./models/kit.jsonc \
    --config '{"settings":{"nested":{"items":[],"added":true}}}'
  jq -e --arg kit "${kit:A}" '.profile.config == {
    shell:{sandbox:{access:{read:[$kit + "/profiles/data", $kit + "/system"], write:[$kit + "/out"]}}},
    settings:{nested:{keep:true,items:[],added:true}}
  }' <<<"$REPLY" >/dev/null
) || fail 'config options did not merge in order or preserve sandbox path origins'
for value in '' '{broken' '{} {}' '[]' 'null' 'work'; do
  if sf_profile_resolve_args -p work -m fixture --config "$value"; then
    fail "invalid config option was accepted: $value"
  fi
  assert_equal '--config requires a JSON object' "$SF_ERROR"
done

# Sandbox settings live in the profile, system files freeze into one text,
# and a frozen profile and model resolve to themselves.
sf_test_profile inline '{"tools":["shell"], "system": [{"text": "hello"}, "prompt.md"],
  "config": {"shell":{"sandbox":{"access":{"read":["./data"]}}}, "example": {"paths": ["./data", "~/data", "@data"], "values": [null, false, 2]}}}'
sf_profile_resolve_args -p inline -m '{"provider": "'"$fixture_provider"'", "request": {"model": "inline"},
  "config": {"example": {"paths": ["./data", "~/data", "@data"], "values": [null, false, 2]}}}'
profile=$REPLY
jq -e --arg root "${SF_TEST_CONFIG:A}" '
  .model.request.model == "inline" and .profile.config.shell.sandbox.access.read == [$root + "/profiles/data"] and
  .profile.system == [{text:"hello\n\nnested"}] and
  .profile.config.example == {paths:["./data", "~/data", "@data"], values:[null,false,2]} and
  .model.config.example == .profile.config.example
' <<<"$profile" >/dev/null || fail 'inline profile items did not resolve'
jq '.profile' <<<"$profile" >"$tmp/frozen.jsonc"
jq '.model' <<<"$profile" >"$tmp/frozen-model.jsonc"
sf_profile_resolve_args -p "$tmp/frozen.jsonc" -m "$tmp/frozen-model.jsonc"
[[ $REPLY == "$profile" ]] || fail 'a frozen profile and model did not resolve to themselves'
sf_profile_resolve_args -p "$(jq -c '.profile' <<<"$profile")" -m "$tmp/frozen-model.jsonc"
[[ $REPLY == "$profile" ]] || fail 'an inline frozen profile did not resolve to itself'

# An inline profile resolves relative paths against the working directory.
sf_profile_resolve_args -p '{"config":{"shell":{"sandbox":{"access":{"read":["./data"]}}}}}' -t shell -m fixture
jq -e --arg cwd "${PWD:A}" '.profile.config.shell.sandbox.access.read == [$cwd + "/data"]' <<<"$REPLY" >/dev/null ||
  fail 'inline profile paths did not resolve against the working directory'
if sf_profile_resolve_args -p '{broken' -m fixture; then
  fail 'malformed inline profile was accepted'
fi
[[ $SF_ERROR == '--profile requires a reference or JSON object' ]]

# Supplied configuration freezes without rereading the source profile or model.
"$ROOT/bin/shellfish" run --session-create --session-out "$tmp/config.jsonl" \
  -p inline -m "$tmp/frozen-model.jsonc" >/dev/null
sf_test_profile inline '{"config":{"example":"changed"}}'
print -r -- '{"config":{"example":"changed"}}' >"$tmp/frozen-model.jsonc"
sf_session_read_config "$tmp/config.jsonl"
jq -e --arg root "${SF_TEST_CONFIG:A}" '
  .profile.config.shell.sandbox.access.read == [$root + "/profiles/data"] and
  .profile.config.example == {paths:["./data", "~/data", "@data"], values:[null,false,2]} and
  .model.config.example == .profile.config.example' <<<"$REPLY" >/dev/null ||
  fail 'session configuration changed with its source files'
for value in null false 1 '"text"' '[]'; do
  sf_test_profile bad "{\"config\":$value}"
  if sf_profile_resolve_args -p bad -m fixture; then
    fail "profile accepted non-object config: $value"
  fi
  [[ $SF_ERROR == 'invalid configuration: profile bad $["config"]: must be an object' ]]
done

for name in '' $'open\nai'; do
  if sf_profile_resolve_args -p "$name"; then
    fail "invalid profile reference was accepted: $name"
  fi
  if sf_profile_resolve_args -p work -m "$name"; then
    fail "invalid model reference was accepted: $name"
  fi
done

# One profile per session.
if sf_profile_resolve_args -p work -p work; then
  fail 'a repeated --profile was accepted'
fi
[[ $SF_ERROR == '--profile may only be specified once' ]]

# Hooks keep their listed order; a run groups them by declared lifecycle.
typeset hooks="$SF_TEST_CONFIG/hooks"
print -r -- '#!/bin/sh' | sf_test_hook "$hooks/first" '{"on":"stop"}'
print -r -- '#!/bin/sh' | sf_test_hook "$hooks/gate" '{"on":"pre_tool_use"}'
print -r -- '#!/bin/sh' | sf_test_hook "$hooks/second" '{"on":"stop"}'
sf_test_profile hooked '{"hooks": ["second", "gate", "first"]}'
sf_profile_resolve_args -p hooked -m fixture
jq -e --arg hooks "${hooks:A}" '
  .profile.hooks == [$hooks + "/second", $hooks + "/gate", $hooks + "/first"]
' <<<"$REPLY" >/dev/null || fail 'hooks did not keep listed order'

# A referenced hook must be runnable, and its manifest, read when a run loads
# components, must name a lifecycle.
mkdir -p "$hooks/dir"
sf_test_profile hooked '{"hooks": ["dir"]}'
sf_profile_resolve_args -p hooked -m fixture
if sf_profile_components "$(jq -c .profile <<<"$REPLY")"; then
  fail 'incomplete hook directory was accepted'
fi
[[ $SF_ERROR == "invalid hooks reference: $hooks/dir" ]]
print -r -- '#!/bin/sh' | sf_test_hook "$hooks/unbound"
sf_test_profile hooked '{"hooks": ["unbound"]}'
sf_profile_resolve_args -p hooked -m fixture
profile=$(jq -c '.profile' <<<"$REPLY")
if sf_profile_components "$profile"; then
  fail 'a hook without a lifecycle was accepted'
fi
[[ $SF_ERROR == *'hook manifest must be valid and declare "on"'* ]]
rm "$hooks/unbound/manifest.json"
if sf_profile_components "$profile"; then
  fail 'a hook without a manifest was accepted'
fi
[[ $SF_ERROR == *'hook manifest must be valid and declare "on"'* ]]

# The template model keeps its defaults and can be customized.
cp "$ROOT/share/template/models/default.jsonc" "$SF_TEST_CONFIG/models/default.jsonc"
sf_profile_resolve_args -p @profiles/default.jsonc
jq -e '.model.request == {max_tokens:16384,reasoning:{effort:"medium"},model:"MODEL"}' \
  <<<"$REPLY" >/dev/null ||
  fail 'the template model lost its placeholder'
rm "$SF_TEST_CONFIG/models/default.jsonc"

# Provider and presentation settings stay outside the profile's own fields.
for field in model provider request env extend max_capture_kb theme_light; do
  sf_test_profile bad "{\"$field\": {}}"
  if sf_profile_resolve_args -p bad -m fixture; then
    fail "profile accepted $field"
  fi
  [[ $SF_ERROR == "invalid configuration: profile bad \$[\"$field\"]: unknown field" ]]
done
for value in '1' '[1]' '[""]'; do
  if sf_profile_resolve_args -p work -m "$value"; then
    fail "model option accepted $value"
  fi
done
sf_test_model bad '{"tools": []}'
if sf_profile_resolve_args -p work -m bad; then
  fail 'model file accepted a profile field'
fi
[[ $SF_ERROR == 'invalid configuration: model bad $["tools"]: unknown field' ]]
for value in '{"endpoint":"ftp://example.invalid"}' '{"context_window":0}' '{"request":[]}' \
    '{"config":null}' '{"config":[]}' '{"config":false}' '{"config":1}' '{"config":"text"}'; do
  sf_test_model bad "$value"
  if sf_profile_resolve_args -p work -m bad; then
    fail "model file accepted $value"
  fi
done
sf_test_model providerless '{"request": {"model": "m"}}'
if sf_profile_resolve_args -p work -m providerless; then
  fail 'a model without a provider was accepted'
fi
[[ $SF_ERROR == *'a model provider is required'* ]]
if sf_profile_resolve_args -p work; then
  fail 'a missing default model was accepted'
fi
[[ $SF_ERROR == 'no model selected: run shellfish init, or pass -m' ]]

# Named prompts use configuration, and "@" can reach the bundle directly.
mkdir -p "$SF_TEST_CONFIG/system"
print -r -- 'mine' >"$SF_TEST_CONFIG/system/general.md"
sf_test_profile shadow '{"system": ["general.md", "@system/general.md"]}'
sf_profile_resolve_args -p shadow -m fixture
jq -e --rawfile general "$ROOT/share/system/general.md" '
  .profile.system == [{text:("mine\n\n" + ($general | sub("\n+$"; "")))}]
' <<<"$REPLY" >/dev/null || fail 'configured and bundled prompts did not resolve independently'
rm "$SF_TEST_CONFIG/system/general.md"

# Unknown names fail.
if sf_profile_resolve_args -p absent; then
  fail 'unknown profile was accepted'
fi
[[ $SF_ERROR == 'unknown profile: absent' ]]
if sf_profile_resolve_args -p work -m absent; then
  fail 'unknown model was accepted'
fi
[[ $SF_ERROR == 'unknown model: absent' ]]

# Options append to lists, a repeated reference collapses to the first, and
# references reaching the same tool fail.
sf_test_profile duplicate '{"tools": ["@tools/read_file", "@tools/shell"]}'
sf_profile_resolve_args -p duplicate -m fixture -t @tools/read_file -t edit_file
jq -e '.profile.tools | map(split("/") | last) == ["read_file", "shell", "edit_file"]' \
  <<<"$REPLY" >/dev/null || fail 'tool options did not append without repeats'
if sf_profile_resolve_args -p duplicate -m fixture -t read_file; then
  fail 'two references to one tool were accepted'
fi
for option in '-m {' '--sandbox [1]' '-t {"a":1}' '--system {"text":1}'; do
  if sf_profile_resolve_args -p duplicate -m fixture ${=option}; then
    fail "invalid option value was accepted: $option"
  fi
done

# Malformed files identify their source.
sf_test_profile malformed '{"tools":}'
if sf_profile_resolve_args -p malformed -m fixture; then
  fail 'malformed profile was accepted'
fi
[[ $SF_ERROR == *'invalid profile: '*'malformed.jsonc:'*'parse error:'* ]]
sf_test_model malformed '{"request":}'
if sf_profile_resolve_args -p work -m malformed; then
  fail 'malformed model was accepted'
fi
[[ $SF_ERROR == *'invalid model: '*'malformed.jsonc:'*'parse error:'* ]]

# A provider without a manifest needs an endpoint from a model file.
mkdir -p "$SF_TEST_CONFIG/providers/bare"
print -r -- '#!/bin/sh' >"$SF_TEST_CONFIG/providers/bare/run"
chmod +x "$SF_TEST_CONFIG/providers/bare/run"
sf_test_model bare '{"provider": "bare", "request": {"model": "m"}}'
sf_profile_resolve_args -p work -m bare && fail 'provider without an endpoint was accepted'
sf_test_model bare '{"provider": "bare", "endpoint": "https://example.invalid", "request": {"model": "m"}}'
sf_profile_resolve_args -p work -m bare || fail 'provider without a manifest was rejected'
sf_test_model bare "{\"provider\": \"$tmp/not-a-provider\", \"request\": {\"model\": \"m\"}}"
if sf_profile_resolve_args -p work -m bare; then
  fail 'invalid provider path was accepted'
fi

# Sandbox selection is a reference, a list, or false. A missing sandbox freezes its path and
# refuses sandboxed tools at runtime. The flag takes precedence.
sf_test_profile custom '{"sandbox":"./custom"}'
sf_profile_resolve_args -p custom -m work
jq -e --arg path "$SF_TEST_CONFIG/profiles/custom" '.profile.sandbox == [$path]' \
  <<<"$REPLY" >/dev/null || fail 'profile sandbox component did not resolve relative to its profile'
(cd "$tmp" && sf_profile_resolve_args -p custom -m work --sandbox fence --sandbox ./other &&
  print -r -- "$REPLY") | read -r REPLY
jq -e --arg path "$tmp/other" '.profile.sandbox == [$path]' \
  <<<"$REPLY" >/dev/null || fail 'sandbox option did not override the selected component'
sf_profile_resolve_args -p custom -m work --sandbox '["fence","basic"]'
jq -e --arg share "$SF_SHARE" '.profile.sandbox == [$share + "/sandboxes/fence", $share + "/sandboxes/basic"]' \
  <<<"$REPLY" >/dev/null || fail 'sandbox option did not accept a list'
sf_profile_resolve_args -p custom -m work --sandbox false
jq -e '.profile.sandbox == false' <<<"$REPLY" >/dev/null || fail 'sandbox option did not turn it off'

sf_test_profile boxed '{"tools":["shell"], "config":{"shell":{"sandbox":{"access":{"replace":true}}}}}'
if sf_profile_resolve_args -p boxed -m work; then
  fail 'an invalid sandbox access override was accepted'
fi
[[ $SF_ERROR == 'invalid configuration: profile boxed $["config"]["shell"]["sandbox"]["access"]: invalid sandbox access rules' ]]
for access in null '[]' '{"write":"/x"}' '{"read":null}' '{"domains":"example.com"}' \
    '{"domains":[3]}' '{"domains":["example.com\n"]}' '{"local_ports":[0,65536]}' \
    '{"local_ports":[443.5]}' '{"local_bind":"yes"}' '{"extra":[]}'; do
  sf_test_profile boxed "{\"tools\":[\"shell\"],\"config\":{\"shell\":{\"sandbox\":{\"access\":$access}}}}"
  if sf_profile_resolve_args -p boxed -m work; then
    fail "profile accepted invalid sandbox access: $access"
  fi
done
for sandbox in null true 1 '{}' '[]'; do
  sf_test_profile boxed "{\"sandbox\":$sandbox}"
  if sf_profile_resolve_args -p boxed -m work; then
    fail "profile accepted invalid sandbox selection: $sandbox"
  fi
done
sf_test_profile boxed '{"config":{"missing":{"sandbox":{"access":{"read":["/reference"]}}}}}'
if sf_profile_resolve_args -p boxed -m work; then
  fail 'sandbox grants for an unselected tool were accepted'
fi
[[ $SF_ERROR == *'sandbox grants name an unselected tool: missing'* ]]
sf_test_profile boxed '{"tools":["shell"], "config":{"shell":{"sandbox":{"access":{"read":["~/reference"]}}}}}'
(
  unset HOME
  if sf_profile_resolve_args -p boxed -m work; then
    fail 'home-relative sandbox path resolved without HOME'
  fi
  [[ $SF_ERROR == *'cannot expand ~ without HOME'* ]]
)

# init copies the bundled defaults and template, keeping existing files.
(
  export SHELLFISH_DIR="$tmp/initialized"
  mkdir -p "$SHELLFISH_DIR"
  print -r -- 'mine' >"$SHELLFISH_DIR/.env"
  "$ROOT/bin/shellfish" init >"$tmp/init.out"
  grep -Fqx "kept  ${SHELLFISH_DIR:a}/.env" "$tmp/init.out"
  [[ $(<"$SHELLFISH_DIR/.env") == mine ]]
  cmp "$ROOT/share/profiles/default.jsonc" "$SHELLFISH_DIR/profiles/default.jsonc"
  [[ ! -e $SHELLFISH_DIR/system ]]
  mkdir -p "$SHELLFISH_DIR/tools/read_file"
  sf_profile_resolve_args -t read_file
  jq -e --arg local "$SHELLFISH_DIR/tools/read_file" '
    .model.request.model == "MODEL" and
    (.profile.tools | map(select(endswith("/read_file")))) == [$local]
  ' <<<"$REPLY" >/dev/null || fail 'copied default lost named component lookup or deduplication'
  sf_profile_resolve_args -p shell -t shell
  jq -e '(.profile.tools | map(split("/") | last)) == ["shell","read_file","skill"]' \
    <<<"$REPLY" >/dev/null || fail 'shell tool option did not deduplicate'
  print -r -- '{"system":[{"text":"mine"}],"tools":["read_file"],
    "config":{"read_file":{"sandbox":{"access":{"read":["~/reference"]}}}}}' \
    >"$SHELLFISH_DIR/profiles/default.jsonc"
  "$ROOT/bin/shellfish" init >"$tmp/init.out"
  grep -Fqx "kept  ${SHELLFISH_DIR:a}/profiles/default.jsonc" "$tmp/init.out"
  sf_profile_resolve_args
  jq -e --arg home "${HOME:A}" '.profile.system == [{text:"mine"}] and
    (.profile.tools | map(split("/") | last)) == ["read_file"] and
    .profile.config.read_file.sandbox.access.read == [$home + "/reference"]' <<<"$REPLY" >/dev/null
  sf_profile_resolve_args -p @profiles/default.jsonc
  jq -e '.profile.system[0].text | contains("# Local file tasks") and contains("<hook name=")' \
    <<<"$REPLY" >/dev/null
)

# Without init, all three bundled profiles work with an explicit model.
(
  export SHELLFISH_DIR="$tmp/empty-config"
  if sf_profile_resolve_args; then
    fail 'an empty selection was accepted'
  fi
  [[ $SF_ERROR == *'no model selected: run shellfish init, or pass -m'* ]]
  sf_profile_resolve_args -p '{}' \
    -m '{"provider":"openrouter","request":{"model":"test-model"}}' -t shell
  jq -e '(.profile.tools | length) == 1 and .profile.system == []' <<<"$REPLY" >/dev/null ||
    fail 'inline profile did not replace the bundled default'
  mkdir "$tmp/project"
  cd "$tmp/project"
  print -r -- 'project-only marker' >AGENTS.md
  today=$(date '+%Y-%m-%d')
  weekday=$(date '+%A')
  for name in default shell web_search; do
    args=()
    [[ $name == default ]] || args=(-p "$name")
    case $name in
      default)
        expected='["read_file","edit_file","write_file","list_files","grep_files","skill","git"]'
        prompt='# Local file tasks' ;;
      shell)
        expected='["shell","read_file","skill"]'
        prompt='# Shell tasks' ;;
      web_search)
        expected='["search_web","fetch_url"]'
        prompt="Today is $weekday, $today." ;;
    esac
    SF_TEST_PROVIDER_REQUEST="$tmp/request.json" \
      "$ROOT/bin/shellfish" run --json --session-out "$tmp/$name.jsonl" "${args[@]}" \
      -m '{"provider":"'"$fixture_provider"'","request":{"model":"test-model"}}' hello >/dev/null
    assert_canonical_session "$tmp/$name.jsonl" end
    jq -e --argjson expected "$expected" --arg prompt "$prompt" --arg name "$name" --arg today "$today" --arg weekday "$weekday" '
      (.tools | map(.name)) == $expected and (.system | contains($prompt)) and
      all(.tools[]; .name as $tool | (.input_schema.properties | has("request_sandbox_access")) ==
        ($tool | IN("skill","git","search_web","fetch_url") | not)) and
      (.messages | tostring |
        (contains("project-only marker") == ($name != "web_search")) and
        (test("Date: \($today) \($weekday) [0-9]{2}:[0-9]{2} [^ ]+ \\([+-][0-9]{4}\\)") == ($name != "web_search")))
    ' "$tmp/request.json" >/dev/null || fail "$name sent the wrong tools, prompt, or project context"
    jq -es --arg name "$name" '
      .[0].profile as $profile |
      ($profile | has("sandbox") | not) and
      (any($profile.commands[]; endswith("/user_shell")) == ($name != "web_search")) and
      (any($profile.commands[]; endswith("/user_skill")) == ($name != "web_search")) and
      ($profile.hooks | any(endswith("/autocompact"))) and
      ($name != "default" or ($profile.hooks | all(contains("/git/") | not))) and
      ($name != "web_search" or ($profile.hooks | length == 1)) and
      .[-1].content == [{type:"text",text:"hello\n"}]
    ' "$tmp/$name.jsonl" >/dev/null || fail "$name was not usable without init"
  done
  [[ ! -e $SHELLFISH_DIR/profiles && ! -e $SHELLFISH_DIR/sandbox && ! -e $SHELLFISH_DIR/system ]]
  "$ROOT/bin/shellfish" command "$tmp/default.jsonl" shell 'print -r -- user-shell-marker' >/dev/null
  jq -es '.[-1] | .type == "command_context" and
    (.model_content[0].text | endswith("\nuser-shell-marker"))' \
    "$tmp/default.jsonl" >/dev/null || fail 'default did not stage user shell output'

  # Web components use the same named lookup and deduplication as other profiles.
  mkdir -p "$SHELLFISH_DIR"/{system,tools/search_web,commands/help}
  cp "$SF_SHARE/tools/search_web/"{manifest.json,run} "$SHELLFISH_DIR/tools/search_web/"
  cp "$SF_SHARE/commands/help/"{manifest.json,run} "$SHELLFISH_DIR/commands/help/"
  print -r -- 'local prompt' >"$SHELLFISH_DIR/system/web_search"
  sf_profile_resolve_args -p web_search -t search_web \
    -m '{"provider":"'"$fixture_provider"'","request":{"model":"test-model"}}'
  jq -e --arg local "$SHELLFISH_DIR" '
    .profile | (.commands | index($local + "/commands/help")) != null and
      (.tools | length == 2 and .[0] == ($local + "/tools/search_web")) and
      .system == [{text:"local prompt"}]
  ' <<<"$REPLY" >/dev/null || fail 'web profile did not honor local components'
)

# Manifests reject unknown fields, malformed templates, and bad preview hints.
sf_jq -en '
  include "lib/profile";
  {description:"test",input_schema:{type:"object"}} as $manifest |
  ($manifest | tool_manifest) and ($manifest + {unknown:""} | tool_manifest | not) and
  (["${name}","${output.exit_code}","${input}\u0000"] | all(.[]; component_template([]) | not)) and
  (["full",0,12] | all(.[]; component_preview_hint)) and
  ([null,-1,1.5,"3"] | all(.[]; component_preview_hint | not))
' >/dev/null || fail 'manifest validation accepted an invalid value'
sf_jq -en '
  include "lib/profile";
  ({user_text:"${input.custom}"} | component_manifest([]; ["input.custom"])) and
  ({input_schema:{properties:{custom:{}}},user_text:"${input.custom}"} |
    component_manifest(["input_schema"]; []) | not)
' >/dev/null || fail 'shared manifest validation inferred caller template fields'
sf_jq -en '
  include "lib/profile";
  render_template("${input.a.b}|${input.a}|${output.stdout}";
    {input:{"a.b":"dotted",a:"text"},output:{stdout:"out"}}) == "dotted|text|out"
' >/dev/null || fail 'template placeholders did not resolve literal keys'
sf_jq -en '
  include "lib/profile";
  ({match:{pattern:"^/help\\z"}} | hook_manifest) and
  ({on:"stop"} | hook_manifest) and ({on:"session_end"} | hook_manifest | not) and
  ([{match:{pattern:"["}},{match:{pattern:1}},{match:{}},
    {match:{pattern:"x",other:true}}] | all(.[]; hook_manifest | not)) and
  ({match:{pattern:"x"},description:"tool",input_schema:{type:"object"}} |
    tool_manifest | not)
' >/dev/null || fail 'hook match validation failed'
sf_jq -en '
  include "lib/profile";
  ({name:"copy",description:"Copy",arguments:"[N]",aliases:["c"],user_text:"${output.stderr}"} |
    command_manifest) and
  ({description:"Shell",arguments:"COMMAND",requires_arguments:true} | command_manifest) and
  ([{}, {description:""}, {description:"x",arguments:""}, {description:"x",aliases:["c","c"]},
    {description:"x",aliases:["/c"]}, {description:"x",name:"/x"},
    {description:"x",name:"x\n"}, {description:"x",name:null}, {description:"x",on:"stop"},
    {description:"x",requires_arguments:true},
    {description:"x",arguments:"X",requires_arguments:"true"}] |
    all(.[]; command_manifest | not))
' >/dev/null || fail 'command manifest validation failed'
typeset hook_name
for hook_name in "$ROOT"/share/commands/*(/); do
  sf_jq -en --slurpfile manifest "$hook_name/manifest.json" '
    include "lib/profile";
    $manifest[0] | command_manifest
  ' >/dev/null || fail "bundled command manifest is invalid: ${hook_name:t}"
done

# Tool references preserve configured order.
typeset tools="$SF_TEST_CONFIG/tools"
for tool_name in alpha beta gamma delta epsilon; do
  mkdir -p "$tools/$tool_name"
  print -r -- '#!/bin/sh' >"$tools/$tool_name/run"
  chmod +x "$tools/$tool_name/run"
  jq -n --rawfile description <(print -rn -- "$tool_name tool") \
    '{description:$description,input_schema:{type:"object"}}' \
    >"$tools/$tool_name/manifest.json"
done
mv "$tools/beta/manifest.json" "$tools/beta/manifest.jsonc"
sf_test_profile tooled '{"tools": ["beta", "alpha", "gamma", "delta", "epsilon"]}'
sf_profile_resolve_args -p tooled -m fixture
REPLY=$(jq -c '.profile' <<<"$REPLY")
jq -e --arg base "${tools:A}" '
  .tools == [($base + "/beta"), ($base + "/alpha"), ($base + "/gamma"), ($base + "/delta"),
    ($base + "/epsilon")]
' <<<"$REPLY" >/dev/null
sf_profile_components "$REPLY"
jq -e --arg base "${tools:A}" '
  .tools | map(.name) == ["beta", "alpha", "gamma", "delta", "epsilon"] and
  .[0] == {name:"beta",command:($base + "/beta/run"),
    manifest:{description:"beta tool",input_schema:{type:"object"},config:{},sandbox:{access:{}}}}
' <<<"$REPLY" >/dev/null
cp "$tools/beta/manifest.jsonc" "$tools/beta/manifest.json"
sf_profile_resolve_args -p tooled -m fixture
profile=$(jq -c '.profile' <<<"$REPLY")
if sf_profile_components "$profile"; then
  fail 'component with ambiguous manifests was accepted'
fi
[[ $SF_ERROR == "multiple component manifests: ${tools:A}/beta" ]]
rm "$tools/beta/manifest.json"

mv "$tools/gamma/manifest.json" "$tmp/gamma.json"
sf_profile_components "$profile" && fail 'tool without a manifest was accepted'
mv "$tmp/gamma.json" "$tools/gamma/manifest.json"

# A catalog batches all kinds without changing order, values, or path spelling.
typeset catalog="$tmp/catalog \"quoted\" \\root" kind name manifest saved
for name in tools/alpha tools/beta commands/go commands/back hooks/start hooks/stop; do
  mkdir -p "$catalog/$name"
  print -r -- '#!/bin/sh' >"$catalog/$name/run"
  chmod +x "$catalog/$name/run"
done
for name in alpha beta; do
  print -r -- '{/* tool */ "description":"literal \"text\"\nnext",
    "input_schema":{"type":"object"},}' \
    >"$catalog/tools/$name/manifest.jsonc"
done
print -r -- '{"name":"forward","description":"Go","aliases":["g"]}' >"$catalog/commands/go/manifest.json"
print -r -- '{"description":"Back"}' >"$catalog/commands/back/manifest.json"
print -r -- '{"on":"session_start"}' >"$catalog/hooks/start/manifest.json"
print -r -- '{"on":"stop"}' >"$catalog/hooks/stop/manifest.json"
profile=$(jq -cn --arg root "$catalog" '
  {tools:["beta","alpha"],commands:["back","go"],hooks:["stop","start"]} |
  with_entries(.key as $kind | .value |= map($root + "/" + $kind + "/" + .)) |
  . + {sandbox:[$root + "/fence"], config:{go:{value:true}, start:{value:true},
    fence:{value:true}, skills:["code-review"]}}
')
sf_profile_components "$profile"
jq -e --arg root "$catalog" '
  keys == ["commands","hooks","sandbox","shared_config","tools"] and
  .sandbox == [$root + "/fence"] and
  .shared_config == {skills:["code-review"]} and
  (.tools | map(.name)) == ["beta","alpha"] and
  (.commands | map(.name)) == ["back","forward"] and
  .commands[1].command == $root + "/commands/go/run" and
  (.hooks | map(.name)) == ["stop","start"] and
  .tools[0].command == $root + "/tools/beta/run" and
  .tools[0].manifest == {description:"literal \"text\"\nnext",
    input_schema:{type:"object"},sandbox:{access:{}},config:{}} and
  .commands[1].manifest.config == {value:true} and .commands[0].manifest.config == {} and
  .hooks[1].manifest.config == {value:true} and .hooks[0].manifest.config == {}
' <<<"$REPLY" >/dev/null || fail 'mixed catalog changed a manifest or its order'
for kind name in tools alpha commands go hooks start; do
  manifest="$catalog/$kind/$name/manifest.json"
  [[ $kind != tools ]] || manifest+=c
  saved=$(<"$manifest")
  print -r -- '{}' >"$manifest"
  sf_profile_components "$profile" && fail "invalid $kind manifest was accepted"
  [[ $SF_ERROR == *"$catalog/$kind/$name"* ]] ||
    fail "invalid $kind manifest lost its path"
  print -r -- '{"broken":}' >"$manifest"
  sf_profile_components "$profile" && fail "malformed $kind manifest was accepted"
  [[ $SF_ERROR == *"$manifest"*'parse error:'* ]] ||
    fail "malformed $kind manifest lost its file or diagnostic"
  print -r -- "$saved" >"$manifest"
done
print -r -- '{"name":"g","description":"Back"}' >"$catalog/commands/back/manifest.json"
sf_profile_components "$profile" && fail 'command name collided with an alias'
[[ $SF_ERROR == *'duplicate command name: /g'* ]]
print -r -- '{"description":"Back"}' >"$catalog/commands/back/manifest.json"
collision=$(jq -c --arg shell "$ROOT/share/tools/shell" '
  .tools=[$shell] | .config.shell.sandbox.access.read=["."]' <<<"$profile")
mkdir "$catalog/commands/shell"
cp "$catalog/commands/back/"{run,manifest.json} "$catalog/commands/shell/"
collision=$(jq -c --arg command "$catalog/commands/shell" '.commands=[$command]' <<<"$collision")
sf_profile_components "$collision" && fail 'component config key collision was accepted'
[[ $SF_ERROR == *'duplicate component config key: shell'* ]]

print -r -- '{"description":"probe","input_schema":{"type":"object"},
  "sandbox":{"access":{"read":["@system","~/cache",".","**/notes"]}}}' >"$catalog/tools/alpha/manifest.jsonc"
sf_profile_components "$profile"
jq -e --arg share "$SF_SHARE" --arg home "${HOME:A}" '
  .tools[] | select(.name == "alpha") |
  .manifest.sandbox.access.read == [$share + "/system",$home + "/cache",".","**/notes"]
' <<<"$REPLY" >/dev/null || fail 'manifest access paths were not expanded as baseline access'

chmod -x "$catalog/commands/go/run"
sf_profile_components "$profile" && fail 'catalog accepted a nonexecutable command'
[[ $SF_ERROR == "invalid commands reference: $catalog/commands/go" ]]
sf_profile_components '{"tools":[],"commands":[],"hooks":[]}'
jq -e '. == {tools:[],commands:[],hooks:[],shared_config:{},
  sandbox:["fence","basic" | $share + "/sandboxes/" + .]}' --arg share "$SF_SHARE" <<<"$REPLY" >/dev/null ||
  fail 'empty component lists left catalog entries'

# Environment values load from the config directory's .env: selected names, or
# every entry.
typeset environment_file="$SF_TEST_CONFIG/.env"
cat >"$environment_file" <<'ENV'
export OPENAI_API_KEY = "from-file"
ANTHROPIC_API_KEY=other-file
ENV
sf_environment_load OPENAI_API_KEY
[[ ${(j: :)SF_ENVIRONMENT_VALUES} == 'OPENAI_API_KEY=from-file' && $REPLY == ${SF_TEST_CONFIG:a} ]]
sf_environment_load
[[ ${(oj: :)SF_ENVIRONMENT_VALUES} == 'ANTHROPIC_API_KEY=other-file OPENAI_API_KEY=from-file' ]]
sf_environment_load ''
[[ ${#SF_ENVIRONMENT_VALUES} == 0 && $REPLY == ${SF_TEST_CONFIG:a} ]] ||
  fail 'an empty environment selection loaded credentials'
sf_environment_settings 'OPENAI_API_KEY MISSING'
[[ ${(kj: :)SF_ENVIRONMENT_SETTINGS} == OPENAI_API_KEY &&
   $SF_ENVIRONMENT_SETTINGS[OPENAI_API_KEY] == from-file ]]

# Exported values win: selected names carry them, and a full load leaves them
# to inheritance.
export OPENAI_API_KEY=''
sf_environment_load OPENAI_API_KEY
[[ ${(j: :)SF_ENVIRONMENT_VALUES} == 'OPENAI_API_KEY=' ]]
sf_environment_load
[[ ${(oj: :)SF_ENVIRONMENT_VALUES} == 'ANTHROPIC_API_KEY=other-file' ]]
unset OPENAI_API_KEY

print -r -- 'invalid line' >>"$environment_file"
if sf_environment_load OPENAI_API_KEY; then
  fail 'invalid env file tail was accepted'
fi
