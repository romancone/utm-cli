#!/bin/bash
# prepare.sh <staging folder>: run once as root in the build VM. Standard input: the current password of
# the console account vmuser, one line (sudo has read its own copy first).
#   1. Moves the secure token from vmuser to a helper account, so that root can give each
#      copy's vmuser a fresh password without knowing the old one.
#   2. Installs the copy initialization service, its helpers, the guest firewall, the two pinned tools and the
#      Metal capability shim, which the builder compiled on the Mac.
#   3. Applies the desktop settings (automatic login without lock, no sleep, no Setup Assistant).
# Leaves SSH and Screen Sharing as they are until the seal.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
# sudo keeps the caller's HOME; root's tools must not write into vmuser's home.
export HOME=/var/root
umask 022
S=${1:?usage: prepare.sh <staging folder>}
LIB=/usr/local/libexec/utm-base
U=vmuser
H=imagesetup
[ "$(id -u)" = 0 ] || { echo 'run as root' >&2; exit 1; }
# Loading the firewall at the end cuts the SSH session this runs in. The work goes on to its last line regardless;
# the builder reads the result from the file it names, not from the session.
trap '' HUP
[ -f "$S/pins.json" ] || { echo "no pins.json in $S" >&2; exit 1; }
id "$U" >/dev/null 2>&1 || { echo "no account $U: provision the build VM with it" >&2; exit 1; }

install -d -o root -g wheel -m 0755 "$LIB" /usr/local/bin
for f in firstboot boot session app-select app-start utm-base-desktop utm-metal-shim utm-workspace; do
  install -o root -g wheel -m 0755 "$S/macos/$f" "$LIB/$f"
done
for f in seed.sh feed.exp guard.pf.conf sshd.conf; do
  install -o root -g wheel -m 0644 "$S/macos/$f" "$LIB/$f"
done
pfctl -n -f "$LIB/guard.pf.conf" || { echo 'the guest firewall rules do not parse' >&2; exit 1; }
for f in org.utm.base.firstboot.plist org.utm.base.boot.plist; do
  install -o root -g wheel -m 0644 "$S/macos/$f" "/Library/LaunchDaemons/$f"
  plutil -lint "/Library/LaunchDaemons/$f" >/dev/null
done
# The application LaunchAgent is system-wide and registered now, in the build's own session, so macOS shows its
# "background activity" notice here once and never in a copy. It does nothing until a recipe is selected.
install -o root -g wheel -m 0644 "$S/macos/org.utm.base.app.plist" /Library/LaunchAgents/org.utm.base.app.plist
plutil -lint /Library/LaunchAgents/org.utm.base.app.plist >/dev/null
GUI_UID=$(id -u "$U")
launchctl print "gui/$GUI_UID/org.utm.base.app" >/dev/null 2>&1 \
  || launchctl bootstrap "gui/$GUI_UID" /Library/LaunchAgents/org.utm.base.app.plist || true
# The one thing a copy's account may do as root without its password: switch Screen Sharing with the helper, with
# these exact arguments. The helper is root's own file and takes nothing from its caller. Everything else an
# administrator does through sudo asks for the copy's password.
SUDO_RULE=/etc/sudoers.d/utm-base-screen-sharing
printf '%s ALL=(root) NOPASSWD: %s enable, %s disable, %s status\n' "$U" "$LIB/utm-base-desktop" "$LIB/utm-base-desktop" "$LIB/utm-base-desktop" > "$SUDO_RULE.pending"
chmod 0440 "$SUDO_RULE.pending"
visudo -cqf "$SUDO_RULE.pending" || { echo 'the Screen Sharing sudo rule does not parse' >&2; exit 1; }
mv "$SUDO_RULE.pending" "$SUDO_RULE"
ln -sf "$LIB/app-select" /usr/local/bin/utm-app-select
ln -sf "$LIB/app-start" /usr/local/bin/utm-app-start
ln -sf "$LIB/utm-metal-shim" /usr/local/bin/utm-metal-shim
ln -sf "$LIB/utm-workspace" /usr/local/bin/utm-workspace
# The workspace LaunchAgent is in every base and disabled for the account: a copy's owner enables it. The switch
# is kept by launchd in its own file, which the seal reads again.
# macOS loads a new agent into the running session as soon as its file is there, so it is disabled first and
# unloaded after.
launchctl disable "gui/$GUI_UID/org.utm.base.workspace"
install -o root -g wheel -m 0644 "$S/macos/org.utm.base.workspace.plist" /Library/LaunchAgents/org.utm.base.workspace.plist
plutil -lint /Library/LaunchAgents/org.utm.base.workspace.plist >/dev/null
launchctl bootout "gui/$GUI_UID/org.utm.base.workspace" 2>/dev/null || true

# 1. Secure token. No password is ever an argument: feed.exp answers the prompts from the environment.
st() { sysadminctl -secureTokenStatus "$1" 2>&1 | grep -o -E 'ENABLED|DISABLED' | head -1; }
feed() { /usr/bin/expect -f "$LIB/feed.exp" P "$@" > /dev/null 2>&1; }
if [ "$(st "$U")" = ENABLED ]; then
  IFS= read -r P || true
  [ ${#P} -ge 8 ] || { echo "token=failed: no password of $U on standard input" >&2; exit 1; }
  export P
  # The helper has the same password for the few minutes until the seal replaces it with one nobody keeps.
  id "$H" >/dev/null 2>&1 || feed sysadminctl -addUser "$H" -fullName 'Image setup (disabled)' -admin -password -
  [ "$(st "$H")" = ENABLED ] || feed sysadminctl -secureTokenOn "$H" -password - -adminUser "$U" -adminPassword -
  [ "$(st "$H")" = ENABLED ] || { echo "token=failed: $H has no secure token" >&2; exit 1; }
  feed sysadminctl -secureTokenOff "$U" -password - -adminUser "$H" -adminPassword - || true
  [ "$(st "$U")" = DISABLED ] || { echo "token=failed: $U still has a secure token" >&2; exit 1; }
  # Proof: root sets the password of vmuser (to the value it has) without the old one.
  feed dscl . -passwd "/Users/$U" || { echo "token=failed: root cannot set the password of $U" >&2; exit 1; }
  feed dscl . -authonly "$U" || { echo "token=failed: the password of $U does not verify" >&2; exit 1; }
  unset P
  dscl . -create "/Users/$H" IsHidden 1
fi
echo "secure_token: $U=$(st "$U") $H=$(st "$H")"

# 2. The two tools, each from its pinned archive, verified here again before only the named member is installed.
for tool in mise uv; do
  archive="$S/$tool.tar.gz"
  [ "$(shasum -a 256 "$archive" | cut -d ' ' -f 1)" = "$(jq -er ".tools.$tool.sha256" "$S/pins.json")" ] \
    || { echo "$tool archive digest mismatch" >&2; exit 1; }
  member=$(jq -er ".tools.$tool.archive_binary" "$S/pins.json")
  t=$(mktemp -d)
  tar -xzf "$archive" -C "$t" "$member"
  install -o root -g wheel -m 0755 "$t/$member" "/usr/local/bin/$tool"
  rm -rf "$t"
done

# JupyterLab in an environment of its own, with its own Python, both at the pinned versions. Nothing of it is in
# the account's home or in any application's environment.
WS=/usr/local/lib/utm-base/workspace
if [ ! -x "$WS/tools/jupyterlab/bin/jupyter-lab" ]; then
  install -d -o root -g wheel -m 0755 /usr/local/lib/utm-base "$WS"
  UVC=$(mktemp -d)
  UV_TOOL_DIR="$WS/tools" UV_TOOL_BIN_DIR="$WS/bin" UV_PYTHON_INSTALL_DIR="$WS/python" UV_CACHE_DIR="$UVC" UV_NO_PROGRESS=1 \
    /usr/local/bin/uv tool install -q --python "$(jq -er .workspace.python "$S/pins.json")" "jupyterlab==$(jq -er .workspace.jupyterlab "$S/pins.json")" \
    || { echo 'JupyterLab could not be installed' >&2; exit 1; }
  rm -rf "$UVC"
fi
[ "$("$WS/tools/jupyterlab/bin/jupyter-lab" --version)" = "$(jq -er .workspace.jupyterlab "$S/pins.json")" ] || { echo 'JupyterLab is not the pinned version' >&2; exit 1; }
[ "$(/usr/libexec/PlistBuddy -c 'Print :org.utm.base.workspace' "/var/db/com.apple.xpc.launchd/disabled.$GUI_UID.plist" 2>/dev/null)" = true ] \
  || { echo 'the workspace LaunchAgent is not disabled' >&2; exit 1; }
launchctl bootout "gui/$GUI_UID/org.utm.base.workspace" 2>/dev/null || true
for _ in 1 2 3 4 5 6 7 8 9 10; do launchctl print "gui/$GUI_UID/org.utm.base.workspace" >/dev/null 2>&1 || break; sleep 1; done
! launchctl print "gui/$GUI_UID/org.utm.base.workspace" >/dev/null 2>&1 || { echo 'the workspace LaunchAgent is loaded in the build session' >&2; exit 1; }
! pgrep -f 'jupyter-lab' >/dev/null || { echo 'JupyterLab runs in the build machine' >&2; exit 1; }

# The Metal capability shim: library, capability probe and notices in one folder, as built and listed by the builder.
SHIM=/usr/local/lib/utm-base/metal-shim
(cd "$S/metal-shim" && shasum -a 256 -c SHA256SUMS >/dev/null) || { echo 'the Metal capability shim does not match its SHA256SUMS' >&2; exit 1; }
install -d -o root -g wheel -m 0755 /usr/local/lib/utm-base "$SHIM"
for f in LumeMetalCapabilities-arm64.dylib LumeMetalCapabilities-arm64e.dylib metal-capabilities; do
  install -o root -g wheel -m 0755 "$S/metal-shim/$f" "$SHIM/$f"
done
for f in SHA256SUMS LICENSE SOURCE; do install -o root -g wheel -m 0644 "$S/metal-shim/$f" "$SHIM/$f"; done
codesign --verify --strict "$SHIM/LumeMetalCapabilities-arm64.dylib"

# 3. Desktop settings, then the recurring startup (firewall) takes effect now as well.
"$LIB/session"
"$LIB/boot"
install -d -o root -g wheel -m 0755 /var/db/utm-base
echo "prepared: $(sw_vers -productVersion) ($(sw_vers -buildVersion))"
echo "mise: $(/usr/local/bin/mise --version 2>/dev/null | head -1) [$(file -b /usr/local/bin/mise | sed 's/.*executable //')]"
echo "uv: $(/usr/local/bin/uv --version) [$(file -b /usr/local/bin/uv | sed 's/.*executable //')]"
echo "firewall rules: $(pfctl -s rules 2>/dev/null | wc -l | tr -d ' ')"
echo "autologin: $(defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser 2>/dev/null || echo off)"
echo "workspace: jupyterlab=$("$WS/tools/jupyterlab/bin/jupyter-lab" --version) python=$("$WS/tools/jupyterlab/bin/python" --version | cut -d ' ' -f 2) disk_kib=$(du -sk "$WS" | cut -f 1) agent=disabled"
echo "metal_shim: $(shasum -a 256 "$SHIM/LumeMetalCapabilities-arm64.dylib" | cut -d ' ' -f 1)"
# The last line: the builder reads the report only once it is whole.
echo "prepare=complete"
