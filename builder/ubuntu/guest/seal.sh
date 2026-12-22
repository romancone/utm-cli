#!/bin/sh
# image-seal <body of the build public key>
#
# Runs once as root in the build machine through the QEMU guest agent, after the builder's SSH session has
# ended. Every cleanup step below is critical: the first one that fails stops the seal with a non-zero exit
# status and the builder packages nothing. After the cleanup it checks that each item is really gone and
# prints one "sealed <item>" line per check, then "SEAL COMPLETE <count>". It does not power the machine
# off; the builder does that after it has read this result.
# cloud-init stays enabled, so each copy applies its own first-boot data as a new instance.
set -eu
KEY=${1:-}
FILES=/root/image-files
SELF=$0
fail() { echo "SEAL FAILED: $*"; exit 1; }
step() { echo "step  $*"; }
[ -n "$KEY" ] || fail "no build key given"
[ -d "$FILES" ] || fail "no image files in $FILES"

step "first-boot machine ID unit"
install -m 0755 "$FILES/utm-image-machine-id" /usr/local/sbin/utm-image-machine-id
install -m 0644 "$FILES/utm-image-machine-id.service" /etc/systemd/system/utm-image-machine-id.service
systemctl daemon-reload
systemctl enable --quiet utm-image-machine-id.service
rm -rf "$FILES"

step "stop services that keep state"
for u in docker.socket docker.service containerd.service unattended-upgrades.service; do
  if systemctl cat "$u" >/dev/null 2>&1; then systemctl stop "$u"; fi
done

step "build account"
pkill -KILL -u builder 2>/dev/null || true
sleep 1
if getent passwd builder >/dev/null; then userdel -r builder; fi
rm -f /etc/sudoers.d/90-cloud-init-users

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
printf 'ubuntu\n' > /etc/hostname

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

# Positive checks: each item must be gone, or the seal fails.
n=0
ok() { echo "sealed $1"; n=$((n + 1)); }
{ ! getent passwd builder >/dev/null && ! grep -qs '^builder:' /etc/shadow /etc/group /etc/gshadow && [ ! -e /home/builder ]; } \
  && ok build-account || fail "build account still present"
! grep -rqs builder /etc/sudoers /etc/sudoers.d && ok build-sudo || fail "sudo rule of the build account still present"
! grep -rqsF -- "$KEY" /etc /home /root /var /opt /srv /tmp /usr/local && ok build-key || fail "build key still present"
[ -z "$(find / -xdev \( -name authorized_keys -o -name authorized_keys2 \) -print -quit)" ] && ok authorized-keys || fail "an authorized_keys file is present"
[ -z "$(ls /etc/ssh/ssh_host_* 2>/dev/null)" ] && ok ssh-host-keys || fail "SSH host keys still present"
{ [ ! -e /var/lib/cloud/instances ] && [ ! -e /var/lib/cloud/instance ] && [ -z "$(ls -A /var/lib/cloud/seed 2>/dev/null)" ] \
  && ! grep -rqs BUILDER-PART-BOUNDARY /etc /var; } && ok build-seed || fail "build seed or instance data still present"
{ [ ! -s /var/log/cloud-init.log ] && [ ! -s /var/log/cloud-init-output.log ]; } && ok cloud-init-logs || fail "cloud-init logs still present"
[ "$(cat /etc/machine-id)" = uninitialized ] && ok machine-id || fail "machine ID is not uninitialized"
[ "$(systemctl is-enabled utm-image-machine-id.service)" = enabled ] && ok machine-id-unit || fail "first-boot machine ID unit not enabled"
[ ! -e /etc/cloud/cloud-init.disabled ] && ok cloud-init-enabled || fail "cloud-init is disabled"
{ [ ! -e /var/lib/docker ] && [ ! -e /var/lib/containerd ]; } && ok container-state || fail "container engine state still present"
[ -z "$(find /var/log/journal -type f -print -quit 2>/dev/null)" ] && ok journal || fail "journal files still present"
[ ! -e "$SELF" ] && ok seal-script || fail "seal script still present"

fstrim -a >/dev/null 2>&1 || true
sync
echo "SEAL COMPLETE $n"
