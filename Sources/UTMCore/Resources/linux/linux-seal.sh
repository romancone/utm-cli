#!/bin/sh
# image-seal <body of the build public key>
#
# Runs once as root in the build machine through the QEMU guest agent, after the builder's SSH session has
# ended. Every cleanup step below is critical: the first one that fails stops the seal with a non-zero exit
# status and the builder packages nothing. After the cleanup it looks wider than the cleanup did, for
# example for the build key anywhere on the disk, and prints one "sealed <item>" line per check, then
# "SEAL COMPLETE <count>". It does not power the machine off; the builder does that after it has read
# this result.
# cloud-init stays enabled, so each copy applies its own first-boot data as a new instance.
set -eu
KEY=${1:-}
SELF=$0
fail() { echo "SEAL FAILED: $*"; exit 1; }
step() { echo "step  $*"; }
[ -n "$KEY" ] || fail "no build key given"

step "stop services that keep state"
for u in $(systemctl list-units 'utm-workspace@*' --all --no-legend --plain | awk '{print $1}'); do systemctl disable -q --now "$u"; done
for u in docker.socket docker.service containerd.service unattended-upgrades.service; do
  if systemctl cat "$u" >/dev/null 2>&1; then systemctl stop "$u"; fi
done

step "build account"
pkill -KILL -u builder 2>/dev/null || true
sleep 1
if getent passwd builder >/dev/null; then userdel -r builder; fi
rm -f /etc/sudoers.d/90-cloud-init-users

step "workspace state"
# The base carries JupyterLab and its helper, off. Nothing of a session may be in it: no token, cookie secret,
# connection file, trust key, history, notebook or checkpoint, in any home.
for h in /root /home/*; do
  [ -d "$h" ] || continue
  rm -rf "$h/.config/utm-workspace" "$h/.local/share/utm-workspace" "$h/.local/share/jupyter" "$h/.jupyter" "$h/.ipython" "$h/workspace" "$h/.cache/pip" "$h/.python_history"
done
rm -rf /root/.cache/pip

step "container engine state"
rm -rf /var/lib/docker /var/lib/containerd

step "package lists"
apt-get clean
rm -rf /var/lib/apt/lists/*

step "cloud-init instance, seed and logs"
cloud-init clean --logs --seed --machine-id
rm -rf /var/lib/cloud/instances /var/lib/cloud/instance /var/lib/cloud/data /var/lib/cloud/sem
rm -f /etc/netplan/50-cloud-init.yaml /etc/cloud/cloud.cfg.d/99-installer.cfg

step "identities"
printf 'uninitialized\n' > /etc/machine-id
rm -f /var/lib/dbus/machine-id
rm -f /etc/ssh/ssh_host_*
rm -f /var/lib/systemd/random-seed /var/lib/systemd/credential.secret
rm -f /var/lib/dhcp/*.leases /run/systemd/netif/leases/*
. /etc/os-release
printf '%s\n' "$ID" > /etc/hostname

step "logs and histories"
# From here until power-off journald writes to /run only, so nothing of the build's last minutes,
# shutdown included, reaches the persistent journal.
journalctl --relinquish-var
rm -rf /var/log/journal/*
rm -rf /var/log/*.gz /var/log/*.1 /var/log/apt/* /var/log/unattended-upgrades/* /var/log/installer
find /var/log -type f -exec truncate -s 0 {} +
rm -f /root/.bash_history /root/.lesshst /root/.viminfo /root/.wget-hsts
rm -rf /root/.ssh /root/.cache
find /tmp /var/tmp -mindepth 1 -delete 2>/dev/null || true
rm -f "$SELF"

# Checks that look wider than the commands above, which already stop the seal when they fail.
n=0
ok() { echo "sealed $1"; n=$((n + 1)); }
{ ! getent passwd builder >/dev/null && ! grep -qs '^builder:' /etc/shadow /etc/group /etc/gshadow && [ ! -e /home/builder ]; } \
  && ok build-account || fail "build account still present"
! grep -rqs builder /etc/sudoers /etc/sudoers.d && ok build-sudo || fail "sudo rule of the build account still present"
! grep -rqsF -- "$KEY" /etc /home /root /var /opt /srv /tmp /usr/local && ok build-key || fail "build key still present"
[ -z "$(find / -xdev \( -name authorized_keys -o -name authorized_keys2 \) -print -quit)" ] && ok authorized-keys || fail "an authorized_keys file is present"
{ [ ! -e /var/lib/cloud/instances ] && [ ! -e /var/lib/cloud/instance ] && [ -z "$(ls -A /var/lib/cloud/seed 2>/dev/null)" ] \
  && ! grep -rqs BUILDER-PART-BOUNDARY /etc /var; } && ok build-seed || fail "build seed or instance data still present"
[ ! -e /etc/cloud/cloud-init.disabled ] && ok cloud-init-enabled || fail "cloud-init is disabled"
[ -z "$(find /var/log/journal -type f -print -quit 2>/dev/null)" ] && ok journal || fail "journal files still present"
{ [ -x /opt/jupyterlab/bin/jupyter-lab ] && [ -x /usr/local/bin/utm-workspace ] \
  && [ -z "$(systemctl list-unit-files 'utm-workspace@*' --state=enabled --no-legend)" ] && [ -z "$(systemctl list-units 'utm-workspace@*' --state=active --no-legend)" ] \
  && [ -z "$(find / -xdev \( -path '*/.config/utm-workspace' -o -path '*/share/jupyter/runtime' -o -path '*/.jupyter' -o -path '*/.ipython' -o -name .ipynb_checkpoints -o -name jupyter_cookie_secret -o -name notebook_secret -o -name '*.ipynb' ! -path '/opt/jupyterlab/*' \) -print -quit 2>/dev/null)" ]; } \
  && ok workspace || fail "the workspace is enabled, running or has session state"

fstrim -a >/dev/null 2>&1 || true
sync
echo "SEAL COMPLETE $n"
