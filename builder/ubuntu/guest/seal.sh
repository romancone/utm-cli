#!/bin/sh
# Runs once as root inside the build machine, detached from the build session, and powers it off.
# Removes the build account and key, everything a copy must create for itself, and build-time state.
# cloud-init stays enabled, so the first-boot data of each copy is applied as a new instance.
set -u
exec >/var/tmp/seal.log 2>&1
sleep 2
systemctl stop docker.socket docker.service containerd.service unattended-upgrades.service 2>/dev/null
pkill -KILL -u builder 2>/dev/null
userdel -r builder
rm -f /etc/sudoers.d/90-cloud-init-users

# Container engine state: no images or layers, and a new engine identity per copy.
rm -rf /var/lib/docker /var/lib/containerd

# Package caches.
apt-get clean
rm -rf /var/lib/apt/lists/*

# cloud-init: forget the build instance, its seed and logs, so that a copy's seed counts as a new instance.
cloud-init clean --logs --seed --machine-id
rm -rf /var/lib/cloud/instances /var/lib/cloud/instance /var/lib/cloud/data /var/lib/cloud/sem
rm -f /etc/netplan/50-cloud-init.yaml /etc/cloud/cloud.cfg.d/99-installer.cfg

# Identities: machine ID, SSH host keys, random seeds, leases.
printf 'uninitialized\n' > /etc/machine-id
rm -f /var/lib/dbus/machine-id
rm -f /etc/ssh/ssh_host_*
rm -f /var/lib/systemd/random-seed /var/lib/systemd/credential.secret
rm -f /var/lib/dhcp/* /run/systemd/netif/leases/* 2>/dev/null
printf 'ubuntu\n' > /etc/hostname

# Logs, histories and temporary files.
journalctl --rotate; journalctl --vacuum-time=1s
rm -rf /var/log/journal/* /var/log/*.gz /var/log/*.1 /var/log/apt/* /var/log/unattended-upgrades/* /var/log/installer
find /var/log -type f -exec truncate -s 0 {} +
rm -f /root/.bash_history /root/.lesshst /root/.viminfo /root/.wget-hsts
rm -rf /root/.ssh /root/.cache /tmp/* /var/tmp/*.tmp

fstrim -av
sync
rm -f /var/tmp/seal.log
sync
systemctl poweroff
