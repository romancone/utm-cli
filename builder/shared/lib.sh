# Shared shell functions of the image builders. Sourced, never run directly.
# Needs only tools that ship with macOS (bash, osascript, hdiutil, ssh, shasum, plutil, zip, unzip, zipinfo, jq).
set -euo pipefail

SHARED_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
BUILDER_ROOT="$(dirname "$SHARED_DIR")"
BUILDER_VERSION="$(tr -d ' \n' < "$SHARED_DIR/VERSION")"

say() { printf '%s\n' "$*" >&2; }
die() { say "error: $*"; exit 1; }
now() { date +%s; }
lower() { tr 'A-F' 'a-f'; }
# Progress line with the seconds since T0, also appended to the log file LOG.
step() { say "[$(( $(now) - T0 ))s] $*"; echo "[$(( $(now) - T0 ))s] $*" >> "$LOG"; }
# fact <file> <key>: the value of one key=value line.
fact() { awk -F= -v k="$2" '$1 == k {sub(/^[^=]*=/, ""); print}' "$1"; }

# Stock UTM through its AppleScript interface. One verb per call; see utm.applescript.
utm() { osascript "$SHARED_DIR/utm.applescript" "$@"; }

need() { # <tool>...
  local t
  for t in "$@"; do command -v "$t" >/dev/null || die "missing tool: $t"; done
}

need_utm() {
  [ -d /Applications/UTM.app ] || die "UTM is not installed in /Applications (https://mac.getutm.app)"
  [ "$(uname -m)" = arm64 ] || die "an Apple Silicon Mac is required"
}

sha256_of() { shasum -a 256 "$1" | awk '{print $1}'; }
bytes_of() { stat -f %z "$1"; }

is_sha256() { [[ "$1" =~ ^[0-9a-f]{64}$ ]]; }

# A free loopback port for the SSH forward of one machine.
free_port() {
  local p
  for p in $(seq 42300 42399); do
    nc -z 127.0.0.1 "$p" >/dev/null 2>&1 || { echo "$p"; return; }
  done
  die "no free loopback port between 42300 and 42399"
}

# A locally administered unicast MAC address.
new_mac() {
  local h; h=$(uuidgen | tr -d - | lower)
  printf '52:54:%s:%s:%s:%s\n' "${h:0:2}" "${h:2:2}" "${h:4:2}" "${h:6:2}" | tr 'a-f' 'A-F'
}

# identity_gate <vm uuid> <its MACs> <taken uuids> <taken MACs>
# Hardware identity of a new VM before its first start. Lists are separated by commas or spaces; the
# comparison ignores case and dashes. Prints "ok" or the first reason to refuse, and fails on refusal.
identity_gate() {
  local norm u m t
  norm() { printf '%s\n' "$1" | tr ', ' '\n\n' | tr 'A-F' 'a-f' | tr -d '-' | grep -v '^$' || true; }
  u=$(norm "$1")
  [ -n "$u" ] && [ "$(printf '%s\n' "$u" | wc -l | tr -d ' ')" = 1 ] || { echo "refused: no single VM UUID"; return 1; }
  [ -n "$(norm "$2")" ] || { echo "refused: no MAC address"; return 1; }
  for t in $(norm "$3"); do [ "$t" != "$u" ] || { echo "refused: reused VM UUID"; return 1; }; done
  m=$(norm "$2")
  [ "$(printf '%s\n' "$m" | sort | uniq -d)" = "" ] || { echo "refused: the same MAC on two adapters"; return 1; }
  for t in $(norm "$4"); do printf '%s\n' "$m" | grep -qx "$t" && { echo "refused: reused MAC address"; return 1; }; done
  echo ok
}

wait_status() { # <vm id> <status> <seconds>
  local i
  for i in $(seq "$3"); do
    [ "$(utm status "$1" 2>/dev/null)" = "$2" ] && return 0
    sleep 1
  done
  return 1
}

# NoCloud seed disk (volume label cidata) from a folder holding user-data and meta-data; DHCP on the first adapter.
make_seed() { # <folder> <output.iso>
  printf 'version: 2\nethernets:\n  primary:\n    match:\n      name: "en*"\n    dhcp4: true\n' > "$1/network-config"
  rm -f "$2"
  hdiutil makehybrid -quiet -iso -joliet -default-volume-name cidata -o "$2" "$1"
}

# One digest for a whole bundle: SHA-256 over the sorted `shasum -a 256` lines of its files.
tree_listing() { (cd "$1" && find . -type f | LC_ALL=C sort | while IFS= read -r f; do shasum -a 256 "$f"; done); }
tree_digest() { tree_listing "$1" | shasum -a 256 | awk '{print $1}'; }

guest_ssh() { # <key> <port> <known_hosts> <user> [command...]
  local key=$1 port=$2 kh=$3 user=$4; shift 4
  ssh -i "$key" -p "$port" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=5 \
    -o UserKnownHostsFile="$kh" -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR \
    -o ServerAliveInterval=5 -o ServerAliveCountMax=3 "$user@127.0.0.1" "$@"
}

wait_ssh() { # <seconds> <ssh function name>
  local i
  for i in $(seq "$1"); do "$2" true </dev/null 2>/dev/null && return 0; sleep 1; done
  return 1
}

tool_versions_json() {
  jq -n \
    --arg builder "$BUILDER_VERSION" \
    --arg macos "$(sw_vers -productVersion) ($(sw_vers -buildVersion))" \
    --arg utm "$(utm version)" \
    --arg qemu_img "$(command -v qemu-img >/dev/null && qemu-img --version | head -1 || echo none)" \
    --arg jq "$(jq --version)" \
    --arg zip "$(zip -v | sed -n 2p | sed 's/^This is //')" \
    '{builder: $builder, macos: $macos, utm: $utm, qemu_img: $qemu_img, jq: $jq, zip: $zip}'
}
