#!/bin/bash
# seal.sh: last build step, run as root through sudo by the console account vmuser.
# Phase 1 runs now and prints its checks. Phase 2 runs detached after the SSH session ends: it gives vmuser a random
# password nobody keeps, closes the helper account that holds the secure token, removes the build key, clears build
# state and shuts the guest down. vmuser keeps automatic login; each copy's first boot sets its own password and
# restarts once. If phase 1 fails, nothing has changed.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
# sudo keeps the caller's HOME; root's tools must not write into vmuser's home.
export HOME=/var/root
LIB=/usr/local/libexec/utm-base
STATE=/var/db/utm-base
U=vmuser
H=imagesetup
SEAL_LOG=$STATE/seal.txt
[ "$(id -u)" = 0 ] || { echo 'run as root' >&2; exit 1; }
st() { sysadminctl -secureTokenStatus "$1" 2>&1 | grep -o -E 'ENABLED|DISABLED' | head -1; }
random_password() { # <account>: a random value that is never written down, set through a terminal
  P=$(openssl rand -base64 33 | tr -d '/+=\n' | cut -c 1-32) /usr/bin/expect -f "$LIB/feed.exp" P \
    /usr/bin/dscl . -passwd "/Users/$1" > /dev/null 2>&1
}

phase2() {
  exec > /dev/null 2>&1 < /dev/null
  trap '' HUP
  sleep 8
  # Log the console session out; nothing of it is kept.
  pkill -u "$U" || true
  sleep 3
  pkill -9 -u "$U" || true
  random_password "$U" && echo "${U}_password=random, not stored" >> "$SEAL_LOG" \
    || { echo "seal=failed: the password of $U could not be replaced" >> "$SEAL_LOG"; exit 1; }
  # The helper keeps the secure token (macOS does not delete the last holder): random unknown password, not an
  # administrator, no shell, hidden, disabled, no home.
  random_password "$H" || true
  dseditgroup -o edit -d "$H" -t user admin || true
  dscl . -create "/Users/$H" UserShell /usr/bin/false
  dscl . -create "/Users/$H" IsHidden 1
  pwpolicy -u "$H" -disableuser || true
  rm -rf "/Users/$H"
  for g in com.apple.access_ssh com.apple.access_screensharing; do dseditgroup -o edit -d "$H" -t user "$g" || true; done
  echo "${H}=closed (secure token holder)" >> "$SEAL_LOG"
  launchctl bootout system/com.openssh.sshd || true
  launchctl disable system/com.openssh.sshd
  install -o root -g wheel -m 0644 "$LIB/sshd.conf" /etc/ssh/sshd_config.d/00-utm-base.conf
  rm -f /etc/ssh/ssh_host_* /etc/kcpassword /etc/sudoers.d/utm-vmuser
  rm -rf "/Users/$U/.ssh" "/Users/$U/Library/Keychains" "/Users/$U/.zsh_history" "/Users/$U/.zsh_sessions" \
    "/Users/$U/.bash_history" "/Users/$U/.cache" "/Users/$U/.local"
  rm -rf /private/tmp/utm-build /private/tmp/utm-selftest /private/tmp/utm-seal /private/var/root/.ssh /private/var/root/.*history /private/var/root/.zsh_sessions
  rm -f /var/db/dhcpclient/leases/* "$STATE/instance" "$STATE/authorized_keys" "$STATE/credential" "$STATE/rejected" /var/log/utm-base.log
  scutil --set ComputerName utm-base; scutil --set LocalHostName utm-base; scutil --set HostName utm-base
  log erase --all || true
  echo "sealed=$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$SEAL_LOG"
  chmod 0644 "$SEAL_LOG"
  touch "$STATE/sealed"
  shutdown -h now
}
[ "${1:-}" = phase2 ] && { phase2; exit 0; }

[ "$(st "$U")" = DISABLED ] && [ "$(st "$H")" = ENABLED ] || { echo "seal=failed: the secure token was not moved to $H" >&2; exit 1; }
[ "$(defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser 2>/dev/null)" = "$U" ] \
  || { echo "seal=failed: $U does not log in automatically" >&2; exit 1; }
[ "$(defaults read /Library/Preferences/com.apple.loginwindow autoLoginUserScreenLocked 2>/dev/null)" = 0 ] \
  || { echo 'seal=failed: the screen locks after automatic login' >&2; exit 1; }

# Nothing in vmuser's home may belong to root (Apple's own group container excepted).
ROOT_OWNED=$(find "/Users/$U" -xdev -user root ! -path "*/Library/Group Containers/*" 2>/dev/null | head -5)
[ -z "$ROOT_OWNED" ] || { echo "seal=failed: root-owned files in /Users/$U: $ROOT_OWNED" >&2; exit 1; }
# Windows left open at the build (System Settings for the Screen Sharing step) must not reopen in every copy.
pkill -x "System Settings" || true
rm -rf "/Users/$U/Library/Saved Application State"

# Screen Sharing: the permission granted at the build console stays; the switch is off in every copy until its
# profile asks for it.
"$LIB/utm-base-desktop" disable > /dev/null

# From the next boot SSH reads one root-owned key file for vmuser only. The rule is checked against a copy of the
# guest's configuration here and installed by phase 2, so it never locks out this build session.
TEST=$(mktemp -d)
sed "s|^Include /etc/ssh/sshd_config.d/\*|Include $LIB/sshd.conf /etc/ssh/sshd_config.d/*|" /etc/ssh/sshd_config > "$TEST/sshd_config"
grep -q "^Include $LIB/sshd.conf" "$TEST/sshd_config" || { echo 'seal=failed: sshd_config has no Include line' >&2; exit 1; }
EFFECTIVE=$(/usr/sbin/sshd -T -f "$TEST/sshd_config")
rm -rf "$TEST"
for setting in 'authenticationmethods publickey' 'passwordauthentication no' 'kbdinteractiveauthentication no' \
  "allowusers $U" 'permitrootlogin no' 'authorizedkeysfile /var/db/utm-base/authorized_keys'; do
  grep -Fxqi "$setting" <<< "$EFFECTIVE" || { echo "seal=failed: sshd lacks $setting" >&2; exit 1; }
done

install -d -o root -g wheel -m 0755 "$STATE"
{
  echo "guest=$(sw_vers -productVersion) ($(sw_vers -buildVersion))"
  echo "$("$LIB/utm-base-desktop" status | sed 's/ console_user=[^ ]*//; s/ viewers=[^ ]*//')"
  echo "secure_token: $U=$(st "$U") $H=$(st "$H")"
  echo "locked_after_autologin=$(defaults read /Library/Preferences/com.apple.loginwindow autoLoginUserScreenLocked) sleep=$(pmset -g | awk '$1=="sleep"{print $2}') displaysleep=$(pmset -g | awk '$1=="displaysleep"{print $2}')"
  echo "mise=$(/usr/local/bin/mise --version 2>/dev/null | cut -d ' ' -f 1) uv=$(/usr/local/bin/uv --version | cut -d ' ' -f 2)"
  echo "metal_shim=$(shasum -a 256 /usr/local/lib/utm-base/metal-shim/LumeMetalCapabilities-arm64.dylib | cut -d ' ' -f 1)"
} > "$SEAL_LOG"
cat "$SEAL_LOG"
nohup /bin/bash "$0" phase2 > /dev/null 2>&1 < /dev/null &
echo 'seal=phase1-done; phase 2 closes build access and shuts down'
