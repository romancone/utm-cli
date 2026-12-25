# Shared by the preview check and the guest LaunchDaemon. Reads data only.
valid_seed_name() {
  [[ "$1" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]
}

seed_public_key() {
  local key=$1
  if [[ "$key" =~ ^(ssh-ed25519\ [A-Za-z0-9+/]{68})(\ [[:print:]]*)?$ ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  else
    return 1
  fi
}

read_seed() { # <file>; sets SEED_ID, SEED_HOSTNAME, SEED_SCREEN_SHARING (on or off), SEED_KEY
  local LC_ALL=C version option extra
  [ -f "$1" ] && [ ! -L "$1" ] && [ "$(wc -c < "$1")" -le 512 ] || return 1
  tr -d '\000' < "$1" | cmp -s "$1" - || return 1
  {
    IFS= read -r version && [ "$version" = utm-seed-v1 ] || return 1
    IFS= read -r SEED_ID && [[ "$SEED_ID" =~ ^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$ ]] || return 1
    IFS= read -r SEED_HOSTNAME && valid_seed_name "$SEED_HOSTNAME" || return 1
    IFS= read -r option || return 1
    case "$option" in screen-sharing=on) SEED_SCREEN_SHARING=on ;; screen-sharing=off) SEED_SCREEN_SHARING=off ;; *) return 1 ;; esac
    IFS= read -r SEED_KEY || return 1
    [ "$(seed_public_key "$SEED_KEY")" = "$SEED_KEY" ] || return 1
    if IFS= read -r extra || [ -n "$extra" ]; then return 1; fi
  } < "$1"
}
