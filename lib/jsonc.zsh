emulate -R zsh
setopt no_aliases no_multios pipe_fail

# JSON with comments and trailing commas, as accepted for profiles and manifests.

sf_jsonc_read() {
  awk -f "$SF_ROOT/share/lib/jsonc.awk" "$1" | jq -c .
}

# Later files shadow earlier ones under the same name.
sf_jsonc_read_keyed() {
  awk -v keyed=1 -f "$SF_ROOT/share/lib/jsonc.awk" "$@" | jq -c .
}
