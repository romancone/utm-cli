#!/bin/bash
# seal.sh: last build step, run as root through sudo by the console account vmuser.
# Standard input: the build password, one line (sudo has read its own copy first).
# Phase 1 runs now and prints its checks. Phase 2 runs detached after the SSH session ends: it gives vmuser a random
# password nobody keeps, closes the helper account that holds the secure token, removes the build key, clears build
# state and shuts the guest down, recording each completed step in /var/db/utm-base/seal.txt. vmuser keeps automatic login; each copy's first boot sets its own password and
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
opens() { # <variable> <account>: whether the password in that environment variable opens the account
  /usr/bin/expect -f "$LIB/feed.exp" "$1" /usr/bin/dscl . -authonly "$2" > /dev/null 2>&1
}
random_password() { # <account>: a random value that is never written down, set through a terminal
  P=$(openssl rand -base64 33 | tr -d '/+=\n' | cut -c 1-32) /usr/bin/expect -f "$LIB/feed.exp" P \
    /usr/bin/dscl . -passwd "/Users/$1" > /dev/null 2>&1
}

# Phase 2 appends one "sealed <item>" line to the record after each step that succeeded, and "seal=complete" after
# the last. The first step that fails ends it with "seal=failed". The guest shuts down either way; the builder reads
# the record from the exported disk and accepts only a complete one.
SEAL_ITEMS="account-password helper-password helper-closed ssh-closed build-access autologin-password build-state workspace identity logs"
did() { echo "sealed $1" >> "$SEAL_LOG"; }
fail() { echo "seal=failed: $1" >> "$SEAL_LOG"; chmod 0644 "$SEAL_LOG"; shutdown -h now; exit 1; }
phase2() {
  exec > /dev/null 2>&1 < /dev/null
  trap '' HUP
  sleep 8
  # Log the console session out; nothing of it is kept.
  pkill -u "$U" || true
  sleep 3
  pkill -9 -u "$U" || true
  random_password "$U" || fail "the password of $U could not be replaced"
  did account-password
  # The helper keeps the secure token (macOS does not delete the last holder). It had the build password until now:
  # a random unknown one, then not an administrator, no shell, hidden, disabled, no home.
  # macOS lets nobody, root included, set the password of a secure-token holder without its old one. The old one
  # is the build password, handed over by phase 1 in this process's environment only. The step counts only when
  # the new password opens the account and the build password no longer does.
  NEW=$(openssl rand -base64 33 | tr -d '/+=\n' | cut -c 1-32)
  export NEW OLD
  /usr/bin/expect -f "$LIB/feed.exp" NEW,OLD /usr/bin/dscl . -passwd "/Users/$H" || true
  opens NEW "$H" || /usr/bin/expect -f "$LIB/feed.exp" OLD,NEW /usr/bin/dscl . -passwd "/Users/$H" || true
  opens NEW "$H" || fail "the password of $H could not be replaced"
  ! opens OLD "$H" || fail "the build password still opens $H"
  unset NEW OLD
  did helper-password
  dseditgroup -o edit -d "$H" -t user admin || true
  for g in com.apple.access_ssh com.apple.access_screensharing; do dseditgroup -o edit -d "$H" -t user "$g" || true; done
  dscl . -create "/Users/$H" UserShell /usr/bin/false && dscl . -create "/Users/$H" IsHidden 1 \
    && pwpolicy -u "$H" -disableuser && rm -rf "/Users/$H" || fail "the account $H could not be closed"
  ! id -Gn "$H" | tr ' ' '\n' | grep -Fxq admin || fail "$H is still an administrator"
  did helper-closed
  launchctl bootout system/com.openssh.sshd || true
  launchctl disable system/com.openssh.sshd \
    && install -o root -g wheel -m 0644 "$LIB/sshd.conf" /etc/ssh/sshd_config.d/00-utm-base.conf || fail "SSH could not be closed"
  did ssh-closed
  rm -rf "/Users/$U/.ssh" /private/var/root/.ssh && rm -f /etc/ssh/ssh_host_* /etc/sudoers.d/utm-vmuser || fail "the build key, host keys or sudo rule could not be removed"
  did build-access
  rm -f /etc/kcpassword || fail "the stored login password could not be removed"
  did autologin-password
  rm -rf "/Users/$U/Library/Keychains" "/Users/$U/.zsh_history" "/Users/$U/.zsh_sessions" "/Users/$U/.bash_history" \
    "/Users/$U/.cache" "/Users/$U/.local" /private/tmp/utm-build /private/tmp/utm-selftest /private/tmp/utm-seal \
    /private/var/root/.*history /private/var/root/.zsh_sessions \
    && rm -f "$STATE/instance" "$STATE/authorized_keys" "$STATE/credential" "$STATE/rejected" "$STATE/screen-sharing" \
    || fail "build state could not be removed"
  did build-state
  # The workspace: JupyterLab and its LaunchAgent stay, disabled. Nothing of a session may be in the base: no token,
  # cookie secret, connection file, trust key, history, notebook, checkpoint or log.
  rm -rf "/Users/$U/.config/utm-workspace" "/Users/$U/Library/Jupyter" "/Users/$U/.jupyter" "/Users/$U/.ipython" "/Users/$U/workspace" \
    "/Users/$U/Library/Logs/utm-workspace.log" "/Users/$U/.python_history" \
    && [ -x /usr/local/lib/utm-base/workspace/tools/jupyterlab/bin/jupyter-lab ] \
    && [ "$(/usr/libexec/PlistBuddy -c 'Print :org.utm.base.workspace' "/var/db/com.apple.xpc.launchd/disabled.$(id -u "$U").plist" 2>/dev/null)" = true ] \
    && [ -z "$(find "/Users/$U" -xdev \( -name '*.ipynb' -o -name .ipynb_checkpoints -o -name jupyter_cookie_secret -o -name notebook_secret \) -print -quit 2>/dev/null)" ] \
    || fail "the workspace is enabled or has session state"
  did workspace
  rm -f /var/db/dhcpclient/leases/*
  scutil --set ComputerName utm-base && scutil --set LocalHostName utm-base && scutil --set HostName utm-base || fail "the host name could not be reset"
  did identity
  rm -f /var/log/utm-base.log
  log erase --all || fail "the system log could not be erased"
  did logs
  touch "$STATE/sealed" || fail "the base could not be marked as sealed"
  echo "seal=complete $(echo $SEAL_ITEMS | wc -w | tr -d ' ') $(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$SEAL_LOG"
  chmod 0644 "$SEAL_LOG"
  shutdown -h now
}
[ "${1:-}" = phase2 ] && { phase2; exit 0; }

# Standard input, after sudo's own line: the build password, which the helper account still has.
IFS= read -r OLD || true
export OLD
opens OLD "$H" || { echo "seal=failed: no build password for $H on standard input, or it does not open the account" >&2; exit 1; }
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

# The workspace is off before the session ends, and stays disabled in every copy.
launchctl bootout "gui/$(id -u "$U")/org.utm.base.workspace" 2>/dev/null || true
launchctl disable "gui/$(id -u "$U")/org.utm.base.workspace" || { echo 'seal=failed: the workspace LaunchAgent could not be disabled' >&2; exit 1; }

# Screen Sharing: the permission granted at the build console stays; the switch is off in every copy until its
# owner switches it on.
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
  echo "workspace: jupyterlab=$(/usr/local/lib/utm-base/workspace/tools/jupyterlab/bin/jupyter-lab --version) agent=$(/usr/libexec/PlistBuddy -c 'Print :org.utm.base.workspace' "/var/db/com.apple.xpc.launchd/disabled.$(id -u "$U").plist" 2>/dev/null | sed 's/true/disabled/')"
  echo "metal_shim=$(shasum -a 256 /usr/local/lib/utm-base/metal-shim/LumeMetalCapabilities-arm64.dylib | cut -d ' ' -f 1)"
} > "$SEAL_LOG"
cat "$SEAL_LOG"
nohup /bin/bash "$0" phase2 > /dev/null 2>&1 < /dev/null &
echo "seal=phase1-done; phase 2 closes build access and shuts down; items: $SEAL_ITEMS"
