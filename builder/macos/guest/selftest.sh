#!/bin/bash
# selftest.sh <staging folder>: build VM only, as root, before the seal. The VM is never marked as sealed here, so
# launchd's own runs of firstboot keep doing nothing while this runs. Runs the real firstboot with SELFTEST=1
# against a test seed (Screen Sharing on or off, as the seed says) with the copies' SSH rule in place: the password, keychain,
# administrator state and restart of the console account are left alone. Logs in as vmuser through the real sshd
# with the test key, then removes everything it created. The staging folder holds seed.iso and the test key pair.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
S=${1:?usage: selftest.sh <staging folder>}
LIB=/usr/local/libexec/utm-base
STATE=/var/db/utm-base
DROPIN=/etc/ssh/sshd_config.d/00-utm-base.conf
[ "$(id -u)" = 0 ] || exit 1
[ ! -e "$STATE/sealed" ] && [ ! -e "$STATE/instance" ] && id vmuser >/dev/null 2>&1 || { echo 'selftest=refused: not a prepared build VM' >&2; exit 1; }
HOST=$(scutil --get LocalHostName)
SSH_MEMBERS=$(dscl . -read /Groups/com.apple.access_ssh GroupMembership 2>/dev/null | cut -d : -f 2 || true)
SS_MEMBERS=$(dscl . -read /Groups/com.apple.access_screensharing GroupMembership 2>/dev/null | cut -d : -f 2 || true)
DEV=""
cleanup() {
  set +e
  grep -q '^screen_sharing=on' "$STATE/instance" 2>/dev/null && "$LIB/utm-base-desktop" disable >/dev/null 2>&1
  rm -f "$DROPIN" "$STATE/instance" "$STATE/authorized_keys" "$STATE/credential" "$STATE/rejected" "$STATE/screen-sharing"
  [ -n "$DEV" ] && diskutil eject "$DEV" >/dev/null 2>&1
  for g in com.apple.access_ssh com.apple.access_screensharing; do
    for m in $(dscl . -read "/Groups/$g" GroupMembership 2>/dev/null | cut -d : -f 2); do dseditgroup -o edit -d "$m" -t user "$g"; done
  done
  for m in $SSH_MEMBERS; do dseditgroup -o edit -a "$m" -t user com.apple.access_ssh; done
  for m in $SS_MEMBERS; do dseditgroup -o edit -a "$m" -t user com.apple.access_screensharing; done
  scutil --set ComputerName "$HOST"; scutil --set LocalHostName "$HOST"; scutil --set HostName "$HOST"
  : > /var/log/utm-base.log
  rm -rf "$S"
}
trap cleanup EXIT
install -o root -g wheel -m 0644 "$LIB/sshd.conf" "$DROPIN"
DEV=$(diskutil image attach --readOnly --noMount "$S/seed.iso" 2>/dev/null | awk 'NR == 1 {print $1}')
SELFTEST=1 "$LIB/firstboot"
cat "$STATE/instance"
tail -3 /var/log/utm-base.log
echo "vmuser groups: $(id -Gn vmuser | tr ' ' '\n' | grep -E '^(admin|com.apple.access_ssh)$' | xargs)"
install -m 0600 "$S/key" /private/var/root/selftest-key
OUT=$(ssh -i /private/var/root/selftest-key -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=no \
  -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR vmuser@127.0.0.1 'id -un; test -r /var/db/utm-base/credential && echo credential-readable' 2>&1 || true)
rm -f /private/var/root/selftest-key
echo "key login: $OUT"
PW=$(ssh -o PubkeyAuthentication=no -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  -o LogLevel=ERROR vmuser@127.0.0.1 true 2>&1 || true)
echo "password login: ${PW:-allowed}"
[ "$(head -1 <<< "$OUT")" = vmuser ] && grep -q 'Permission denied' <<< "$PW" && echo 'selftest=passed' || { echo 'selftest=failed'; exit 1; }
