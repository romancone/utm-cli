# Shared by the macOS builder commands (build, copy, verify). Sourced, never run directly.
MACOS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
. "$MACOS_DIR/../shared/lib.sh"
. "$MACOS_DIR/guest/seed.sh"

UTM_DATA=${UTM_DATA:-$HOME/utm-data}
LOGIN=vmuser
GUEST_LIB=/usr/local/libexec/utm-base
SHIM_DIR=/usr/local/lib/utm-base/metal-shim

# The verbs of stock UTM that exist only for macOS guests; see utm-macos.applescript.
apple_utm() { osascript "$MACOS_DIR/utm-macos.applescript" "$@"; }

need_macos_host() {
  need_utm
  [ "$(sw_vers -productVersion | cut -d . -f 1)" -ge 27 ] || die "macOS guests with Guest Provisioning need macOS 27 or later on this Mac"
}

# The first-boot seed of a copy: five lines of data. The guest reads them and owns every action.
macos_seed() { # <name> <profile> <public key>
  local key
  valid_seed_name "$1" || die "use a hostname of 1-63 lower-case letters, digits or hyphens: $1"
  case "$2" in base|developer|desktop) ;; *) die "unknown profile: $2 (base, developer or desktop)" ;; esac
  key=$(seed_public_key "$3") || die "a copy needs one plain Ed25519 public key"
  printf 'utm-seed-v1\n%s\n%s\n%s\n%s\n' "$(uuidgen | lower)" "$1" "$2" "$key"
}
seed_iso() { # <folder with first-boot.seed> <output.iso>
  rm -f "$2"
  hdiutil makehybrid -quiet -iso -joliet -default-volume-name UTMSEED -o "$2" "$1"
}

# The address UTM reports for a running macOS guest on its shared network.
guest_ip() { apple_utm ip "$1" 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -1 || true; }

# Copies: state in $UTM_DATA/instances/<name>/ (id, key, key.pub, known_hosts, ip, profile, base).
copy_state() { printf '%s\n' "$UTM_DATA/instances/$1"; }
copy_load() { # <name>; sets S and ID
  S=$(copy_state "$1")
  [ -f "$S/id" ] || die "no copy named $1"
  ID=$(cat "$S/id")
}
copy_ssh() { # <name> [command...]
  local s
  s=$(copy_state "$1"); shift
  ssh -i "$s/key" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=5 \
    -o UserKnownHostsFile="$s/known_hosts" -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR \
    -o ServerAliveInterval=5 -o ServerAliveCountMax=6 "$LOGIN@$(cat "$s/ip")" "$@"
}
