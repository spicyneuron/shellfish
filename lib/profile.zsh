emulate -R zsh
setopt no_aliases no_multios pipe_fail

(( $+functions[sf_jq] )) || source "$SF_ROOT/lib/jq.zsh"
(( $+functions[sf_jsonc_read] )) || source "$SF_ROOT/lib/jsonc.zsh"
(( $+functions[sf_cli_diagnostic] )) || source "$SF_ROOT/lib/cli.zsh"
(( $+functions[sf_environment_dir] )) || source "$SF_ROOT/lib/environment.zsh"
(( $+functions[sf_scratch] )) || source "$SF_ROOT/lib/scratch.zsh"

sf_profile_validation_error() {
  local output=$1 fallback=$2
  sf_cli_diagnostic "$output"
  sf_fail "$fallback${REPLY:+: $REPLY}"
}

# JSONC files keyed by path. One bad file spoils the batch, so name it.
sf_profile_read_files() {
  local label=$1 file detail content
  shift
  content=$(sf_jsonc_read_keyed "$@" 2>&1) || {
    for file; do
      detail=$(sf_jsonc_read "$file" 2>&1) ||
        sf_profile_validation_error "$detail" "$label: $file" || return
    done
    sf_fail "$label"
    return
  }
  REPLY=$content
}

sf_profile_manifest() {
  local directory=$1
  local -a files=( "$directory"/manifest.(json|jsonc)(N) )
  (( ${#files} <= 1 )) || sf_fail "multiple component manifests: $directory" || return
  REPLY=${files[1]-}
  [[ -z $REPLY || ( -f $REPLY && -r $REPLY ) ]] ||
    sf_fail "cannot read component manifest: $directory"
}

# The parsed manifest of a component folder.
sf_profile_read_manifest() {
  local file
  sf_profile_manifest "$1" || return
  file=$REPLY
  [[ -n $file ]] || { REPLY='{}'; return 0; }
  REPLY=$(sf_jsonc_read "$file" 2>&1) ||
    sf_profile_validation_error "$REPLY" "invalid component manifest: $file"
}

# A reference starting with "/", "~/", "./", "../", or "@" is a path, and
# anything else is a name under DIR in the Shellfish directory, then the bundled
# one. Relative paths in config files and list options are made absolute before
# lookup, so one here is from -p and resolves against PWD. SUFFIX completes a
# name, not a path. REPLY is the canonical candidate, even if missing.
sf_profile_lookup() {
  REPLY=''
  local config_dir=$1 dir=$2 reference=$3 suffix=${4-} candidate
  if [[ $reference == (/|'~/'|./|../|@)* ]]; then
    sf_cli_path "$reference" || return
    candidate=$REPLY
  else
    candidate=$config_dir/$dir/$reference$suffix
    [[ -e $candidate || -L $candidate ]] || candidate=$SF_SHARE/$dir/$reference$suffix
  fi
  REPLY=${candidate:A}
  [[ -e $candidate || -L $candidate ]]
}

# A model list with each reference replaced by its file, read,
# validated, and made relative to its own directory. NAMES are the references
# in ITEMS, which already holds any inline values validated.
sf_profile_model_files() {
  local config_dir=$1 items=$2 name contents detail
  shift 2
  local -a names=( "$@" ) files=()
  (( ${#names} )) || { REPLY=$items; return 0; }
  for name in "${names[@]}"; do
    sf_profile_lookup "$config_dir" models "$name" .jsonc ||
      sf_fail "unknown model: $name" || return
    files+=( "$REPLY" )
  done
  sf_profile_read_files 'invalid model' "${(u)files[@]}" || return
  contents=$REPLY
  detail=$(sf_jq -cn --argjson items "$items" --argjson contents "$contents" '
    include "lib/profile";
    ($ARGS.positional | [range(0; length; 2) as $at | {key:.[$at + 1], value:.[$at]}] |
      from_entries) as $files |
    [$items[] | if type == "string" then
      $files[.] as $file | ["model \(.)"] as $path | $contents[$file] |
      config_model($path) | config_relative("model"; $file | sub("/[^/]*$"; ""))
    else . end]
  ' --args "${files[@]:^names}" 2>&1) ||
    sf_profile_validation_error "$detail" 'invalid configuration' || return
  REPLY=$detail
}

# Resolve validated model items independently of a profile, for a provider with
# executable ENTRY.
sf_profile_model() {
  local config_dir=$1 items=$2 entry=$3 names model provider resolved final
  names=$(jq -r '.[] | strings' <<<"$items") ||
    sf_fail 'cannot read model references' || return
  sf_profile_model_files "$config_dir" "$items" ${(f)names} || return
  model=$(sf_jq -cn --argjson models "$REPLY" '
    include "lib/profile";
    model_merge($models)
  ' 2>&1) || sf_profile_validation_error "$model" 'invalid model' || return
  provider=$(jq -r '.provider' <<<"$model") ||
    sf_fail 'cannot read model provider' || return
  sf_profile_lookup "$config_dir" providers "$provider" ||
    sf_fail "cannot resolve providers reference: $provider" || return
  resolved=$REPLY
  [[ -d $resolved ]] ||
    sf_fail "invalid providers reference: $provider" || return
  [[ -f $resolved/$entry && -x $resolved/$entry ]] ||
    sf_fail "provider has no $entry entrypoint: $provider" || return
  sf_profile_read_manifest "$resolved" || return
  final=$(sf_jq -nce --argjson model "$model" --arg provider "$resolved" \
      --argjson manifest "$REPLY" '
    include "lib/profile";
    ($manifest | select(type == "object" and (keys - ["endpoint"]) == [] and
      ((has("endpoint") | not) or (.endpoint | endpoint))) //
      error("invalid provider manifest")) as $manifest |
    $model | .provider = $provider | .endpoint //= $manifest.endpoint |
    if .endpoint == null then error("provider endpoint is required") else . end |
    if canonical_model then . else error("invalid resolved model") end
  ' 2>&1) || sf_profile_validation_error "$final" 'cannot resolve model' || return
  REPLY=$final
}

# Resolve model references or inline JSON objects, merged left to right, for an
# provider with executable ENTRY. Relative paths resolve against PWD. Returns 2
# for malformed items.
sf_profile_model_refs() {
  local entry=$1 config_dir items
  shift
  sf_environment_dir || return
  config_dir=$REPLY
  items=$(sf_jq -cn --arg cwd "${PWD:A}" '
    include "lib/profile";
    {model:[$ARGS.positional[] | if startswith("{") then fromjson else . end]} |
    config_profile(["options"]; ["model"]) | config_relative("profile"; $cwd) | .model
  ' --args -- "$@" 2>&1) || {
    sf_cli_diagnostic "$items"
    sf_fail "$REPLY"
    return 2
  }
  sf_profile_model "$config_dir" "$items" "$entry"
}

# The tools, commands, and hooks of an expanded profile, read in one manifest batch.
sf_profile_components() {
  local profile=$1 kind directory projection
  local -a entries files=()
  projection=$(jq -r '
    ("tools", "commands", "hooks") as $kind | .[$kind][] | $kind, .
  ' <<<"$profile") || sf_fail 'cannot read profile components' || return
  entries=( ${(f)projection} )
  for kind directory in "${entries[@]}"; do
    [[ -d $directory && -x $directory/run ]] ||
      sf_fail "invalid $kind reference: $directory" || return
    sf_profile_manifest "$directory" || return
    [[ -z $REPLY ]] || files+=( "$REPLY" )
  done
  REPLY='{}'
  (( ! ${#files} )) || sf_profile_read_files 'invalid component manifest' "${(u)files[@]}" || return
  projection=$(sf_jq -c --argjson manifests "$REPLY" \
    --argjson sandboxes "$(<"$SF_SHARE/sandboxes/default.json")" \
    --arg share "$SF_SHARE" --arg home "${HOME:+${HOME:A}}" '
    include "lib/profile";
    # A profile without a selection uses the bundled one.
    if has("sandbox") then . else .sandbox = ($sandboxes | map(expand_path($share; $home))) end |
    def config_name($kind):
      if $kind == "hooks" and contains("/hooks/") then sub(".*/hooks/"; "")
      else split("/") | last end;
    . as $profile |
    [$profile | ("tools", "commands", "hooks", "sandbox") as $kind |
      .[$kind] | if $kind == "sandbox" then arrays | .[] else .[] end |
      config_name($kind)] as $keys |
    ($keys | group_by(.) | map(select(length > 1))[0][0]) as $duplicate |
    if $duplicate == null then . else error("duplicate component config key: " + $duplicate) end |
    ($manifests | with_entries(.key |= sub("/[^/]*$"; ""))) as $manifests |
    reduce ("tools", "commands", "hooks") as $kind ({};
      .[$kind] = [$profile[$kind][] as $directory |
        (($manifests[$directory] // {}) |
          if $kind == "tools" then select(tool_manifest) //
            error("invalid tool manifest: " + $directory)
          elif $kind == "commands" then select(command_manifest) //
            error("invalid command manifest: " + $directory)
          else select(hook_manifest and has("on")) //
            error("hook manifest must be valid and declare \"on\": " + $directory) end
        ) as $manifest |
        ($directory | config_name($kind)) as $key |
        ($profile.config // {} | if has($key) then .[$key] else {} end) as $override |
        if ($override | type) != "object" then error("config." + $key + " must be an object")
        elif ($override | has("sandbox")) and
            ($kind != "tools" or $manifest.sandbox == false) then
          error("sandbox access overrides require a sandboxable tool: " + $key)
        else
          {name:($manifest.name // $key), command:($directory + "/run"),
           manifest:($manifest |
             .config = ((.config // {}) * ($override | del(.sandbox))) |
             if $kind == "tools" and .sandbox != false then
               .sandbox.access = (((.sandbox.access // {}) * ($override.sandbox.access // {})) |
                 sandbox_paths(expand_path($share; $home)))
             else . end)}
        end]) |
    ([.commands[] | .name, .manifest.aliases[]?] |
      group_by(.) | map(select(length > 1))[0][0]) as $name |
    if $name == null then . else error("duplicate command name: /" + $name) end |
    .sandbox = ($profile.sandbox | if . == false then [] else . end) |
    .shared_config = ($profile.config // {} | delpaths($keys | map([.])))
  ' <<<"$profile" 2>&1) || {
    sf_profile_validation_error "$projection" 'cannot read components'
    return
  }
  REPLY=$projection
}

# Load the sandbox separately so an unavailable component refuses tool calls
# without preventing the rest of the turn from running.
sf_profile_sandbox() {
  local directory=$1 config=$2 entry
  local -A manifest
  [[ -f $directory/run && -x $directory/run ]] ||
    { sf_fail "sandbox component has no executable run: $directory"; return; }
  for entry in start end; do
    [[ ! -e $directory/$entry && ! -L $directory/$entry ||
      -f $directory/$entry && -x $directory/$entry ]] ||
      { sf_fail "sandbox component has no executable $entry: $directory"; return; }
  done
  sf_profile_read_manifest "$directory" || return
  sf_jq_fields -r --argjson config "$config" --arg name "${directory:t}" '
    include "lib/fields";
    include "lib/profile";
    select(sandbox_manifest) |
    ($config | if has($name) then .[$name] else {} end | objects) as $override |
    entry("sandbox_capabilities"; .capabilities | tojson),
    entry("sandbox_config"; (.config // {}) * $override | tojson),
    entry("sandbox_requires"; .requires // ""),
    ("ok" | field)
  ' <<<"$REPLY" || { sf_fail "invalid sandbox manifest or config: $directory"; return; }
  manifest=( "${reply[@]}" )
  [[ -z $manifest[sandbox_requires] ]] || whence -p -- "$manifest[sandbox_requires]" >/dev/null ||
    sf_fail "the ${directory:t} sandbox requires $manifest[sandbox_requires] on PATH"
}

# Resolve profile REFERENCE with the lists of options EXTRA appended to its own,
# EXTRA's relative paths resolving against PWD. EXTRA's model list selects the
# model, or models/default without one. REPLY is {profile, model}, frozen with
# absolute paths.
sf_profile_resolve() {
  local name=${1:-default} extra=${2:-'{}'}
  local config_dir file base='' profile model reference kind resolved final
  local scratch='' prompt_file
  local -a references resolutions=() system_files=()
  local -A decoded

  REPLY=''
  sf_environment_dir || return
  config_dir=$REPLY
  # Without -p, profiles/default.jsonc is the base, user-owned or bundled. An inline
  # profile resolves relative paths against PWD, like other inline items.
  if [[ $name == '{'* ]]; then
    profile=$(jq -ce 'objects' <<<"$name" 2>/dev/null) ||
      sf_fail '--profile requires a reference or JSON object' || return
    name=inline base=${PWD:A}
  elif sf_profile_lookup "$config_dir" profiles "$name" .jsonc; then
    file=$REPLY base=${file:h}
    profile=$(sf_jsonc_read "$file" 2>&1) ||
      sf_profile_validation_error "$profile" "invalid profile: $file" || return
  else
    sf_fail "unknown profile: $name"
    return 1
  fi
  print -rn -- "$profile" | sf_jq_fields -r --slurpfile extra <(print -rn -- "$extra") \
    --arg name "$name" --arg dir "$base" --arg cwd "${PWD:A}" '
    include "lib/fields";
    include "lib/profile";
    $extra[0] as $options |
    ($options | del(.config) | config_profile(["options"]; profile_fields + ["model"]) |
      config_relative("profile"; $cwd)) as $extra |
    config_profile(["profile " + $name]) | config_relative("profile"; $dir) |
    . + ($extra | {sandbox} | select(.sandbox != null) // {}) |
    reduce $options.config[]? as $config (.;
      ({config:$config} | config_profile(["options"]; []) |
        config_relative("profile"; $cwd) | .config) as $override |
      .config = ((.config // {}) * $override)) |
    reduce profile_fields[] as $field (.;
      .[$field] = reduce (.[$field][], $extra[$field][]) as $item
        ([]; if index([$item]) then . else . + [$item] end)) |
    entry("profile"; tojson),
    entry("models"; (if $extra.model == [] then ["default"] else $extra.model end) | tojson),
    entry("references"; [(("tools", "commands", "hooks", "system") as $kind |
      .[$kind][] | strings | $kind + " " + .),
      (.sandbox | arrays | .[] | "sandboxes " + .)] | join("\n")),
    ("ok" | field)
  ' || { sf_profile_validation_error "$SF_ERROR" 'invalid configuration'; return; }
  decoded=( "${reply[@]}" )
  profile=$decoded[profile]
  if [[ $decoded[models] == '["default"]' ]] &&
      ! sf_profile_lookup "$config_dir" models default .jsonc; then
    sf_fail 'no model selected: run shellfish init, or pass -m'
    return
  fi
  sf_profile_model "$config_dir" "$decoded[models]" run || return
  model=$REPLY
  references=( ${(f)decoded[references]} )

  {
    for reference in "${references[@]}"; do
      kind=${reference%% *}
      # A sandbox freezes its path even when it is not installed.
      sf_profile_lookup "$config_dir" "$kind" "${reference#* }" ||
        [[ $kind == sandboxes && -n $REPLY ]] ||
        sf_fail "cannot resolve $kind reference: ${reference#* }" || return
      resolved=$REPLY
      if [[ $kind == system ]]; then
        [[ -f $resolved && -r $resolved ]] ||
          sf_fail "invalid system reference: ${reference#* }" || return
        prompt_file=$resolved
        if [[ -x $resolved ]]; then
          if [[ -z $scratch ]]; then
            sf_scratch -d system || sf_fail 'cannot prepare system prompt output' || return
            scratch=$REPLY
          fi
          prompt_file=$scratch/${#system_files}
          "$resolved" </dev/null >"$prompt_file" ||
            sf_fail "system prompt failed with status $?: $resolved" || return
        fi
        system_files+=( --rawfile "$reference" "$prompt_file" )
      else
        resolutions+=( "$reference" "$resolved" )
      fi
    done

    # System sources are frozen as one text.
    final=$(print -rn -- "$profile" | sf_jq -ce --argjson model "$model" \
      --arg share "$SF_SHARE" --arg home "${HOME:+${HOME:A}}" "${system_files[@]}" '
        include "lib/profile";
        ($ARGS.positional | [range(0; length; 2) as $at | {key:.[$at], value:.[$at + 1]}] |
          from_entries) as $paths |
        {profile:., model:$model} |
        .profile.system |= ([.[] | if type == "string" then
            $ARGS.named["system " + .] as $text |
            if $text | index("\u0000") then error("system source produced NUL bytes: " + .)
            else $text end
          else .text end | sub("\n+$"; "") | select(. != "")] | join("\n\n") |
          if . == "" then [] else [{text:.}] end) |
        .profile.tools |= map($paths["tools " + .]) |
        .profile.commands |= map($paths["commands " + .]) |
        .profile.hooks |= map($paths["hooks " + .]) |
        (if .profile | has("sandbox") then
          .profile.sandbox |= sandbox_references($paths["sandboxes " + .]) else . end) |
        ([.profile | access_overrides.key] - [.profile.tools[] | split("/") | last]) as $unknown |
        if $unknown != [] then error("sandbox grants name an unselected tool: " + $unknown[0])
        else . end |
        header_expand($share; $home) |
        if (.profile | canonical_profile) and (.model | canonical_model) then .
        else error("invalid resolved profile") end
      ' --args "${resolutions[@]}" 2>&1) || {
      sf_profile_validation_error "$final" 'cannot resolve profile'
      return
    }
  } always {
    [[ -z $scratch ]] || rm -rf -- "$scratch"
  }
  REPLY=$final
}

# Parse profile and model options, then resolve them. List options append.
# Callers that own their own flags pass only the ones listed in lib/options.zsh.
sf_profile_resolve_args() {
  local name='' extra
  local -a items=()
  local -A fields=( -m model --model model --system system --sandbox sandbox
    -t tools --tool tools --command commands --hook hooks )

  while (( $# )); do
    case $1 in
      --config)
        (( $# >= 2 )) || sf_fail '--config requires a JSON object' || return 2
        items+=( "$1" config "$2" )
        ;;
      -p|--profile|-m|--model|--system|-t|--tool|--command|--hook|--sandbox)
        [[ -n $2 && ( $2 == '{'* || $2 != *[[:cntrl:]]* ) ]] ||
          sf_fail "$1 requires a reference or JSON object" || return 2
        if [[ $1 == (-p|--profile) ]]; then
          [[ -z $name ]] || sf_fail '--profile may only be specified once' || return 2
          name=$2
        else
          items+=( "$1" "$fields[$1]" "$2" )
        fi
        ;;
      *)
        sf_fail "unknown argument: $1"
        return 2
        ;;
    esac
    shift 2
  done

  (( ${#items} )) || { sf_profile_resolve "$name"; return; }
  extra=$(print -rN -- "${items[@]}" | sf_jq -cRs '
    reduce (split("\u0000")[:-1] | range(0; length; 3) as $at | .[$at:$at + 3]) as
      [$flag, $field, $value] ({};
        (if $field == "config" then
          ($value | try fromjson catch null | objects) // error($flag + " requires a JSON object")
        elif $field == "sandbox" and ($value == "false" or ($value | startswith("["))) then
          $value | try fromjson catch error($flag + " requires a reference, a list, or false")
        elif $field == "sandbox" and ($value | startswith("{")) then
          error($flag + " requires a reference, a list, or false")
        elif $value | startswith("{") then ($value | try fromjson catch null | objects) //
          error($flag + " requires a reference or JSON object")
        else $value end) as $item |
        if $field == "sandbox" then .sandbox = $item
        else .[$field] += [$item] end)
  ' 2>&1) || {
    sf_cli_diagnostic "$extra"
    sf_fail "$REPLY"
    return 2
  }
  sf_profile_resolve "$name" "$extra"
}
