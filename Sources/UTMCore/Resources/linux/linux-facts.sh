#!/bin/sh
# Prints facts about the build machine as key=value lines; the builder stores them in its report.
. /etc/os-release
echo "os=$PRETTY_NAME"
echo "os_id=$ID"
echo "os_version=$VERSION_ID"
echo "kernel=$(uname -r)"
echo "kernel_newest_installed=$(ls /boot/vmlinuz-* 2>/dev/null | sed 's|.*/vmlinuz-||' | sort -V | tail -1)"
# The package of the running kernel: named after it on both distributions, or found by its file.
kpkg="linux-image-$(uname -r)"; dpkg-query -W "$kpkg" >/dev/null 2>&1 || kpkg=$(dpkg-query -S "/boot/vmlinuz-$(uname -r)" 2>/dev/null | cut -d: -f1)
echo "kernel_package=$kpkg"
echo "kernel_package_version=$(dpkg-query -W -f '${Version}' "$kpkg" 2>/dev/null)"
echo "kernel_archive=$(apt-cache policy "$kpkg" 2>/dev/null | awk '/^ \*\*\*/ {getline; print $3; exit}')"
echo "architecture=$(uname -m)"
echo "cloud_image_serial=$(awk '/^serial:/ {print $2}' /etc/cloud/build.info 2>/dev/null)$(. /etc/cloud-release 2>/dev/null; echo "${IMAGE_VERSION:-}")"
echo "openssh_server=$(dpkg-query -W -f '${Version}' openssh-server 2>/dev/null)"
echo "docker=$(docker version --format '{{.Server.Version}}' 2>/dev/null)"
echo "compose=$(docker compose version --short 2>/dev/null)"
echo "vulkan_device=$(vulkaninfo --summary 2>/dev/null | awk -F'= ' '/deviceName/ {print $2; exit}')"
echo "vulkan_device_type=$(vulkaninfo --summary 2>/dev/null | awk -F'= ' '/deviceType/ {print $2; exit}')"
echo "mesa=$(dpkg-query -W -f '${Version}' mesa-vulkan-drivers 2>/dev/null)"
echo "render_node=$(ls /dev/dri/renderD* 2>/dev/null | head -1)"
echo "docker_images=$(docker image ls -q 2>/dev/null | wc -l | tr -d ' ')"
# A firewall of the distribution may be installed, as Ubuntu's ufw is; what counts is that none is in effect.
echo "firewall_active=$( (ufw status 2>/dev/null | grep -q '^Status: active' && echo ufw; systemctl is-active --quiet firewalld 2>/dev/null && echo firewalld; systemctl is-active --quiet nftables 2>/dev/null && echo nftables) | tr '\n' ' ' | sed 's/ $//')"
# Docker keeps its own tables for the networks of its containers; any other table with a rule would be a firewall of the base.
echo "firewall_tables=$(nft list tables 2>/dev/null | while read -r _ family name; do t=$(nft list table "$family" "$name" 2>/dev/null); printf '%s' "$t" | grep -q -E 'DOCKER|docker0|br-[0-9a-f]' && continue; printf '%s\n' "$t" | grep -v -E '^[[:space:]]*(table|chain|type|policy|\}|$)' | grep -q . && echo "$family/$name"; done | tr '\n' ' ' | sed 's/ $//')"
echo "jupyterlab=$(/opt/jupyterlab/bin/jupyter-lab --version 2>/dev/null)"
echo "workspace_python=$(/opt/jupyterlab/bin/python --version 2>/dev/null | cut -d' ' -f2)"
echo "workspace_disk_kib=$(du -sk /opt/jupyterlab 2>/dev/null | cut -f1)"
echo "workspace_service_enabled=$(systemctl list-unit-files 'utm-workspace@*' --state=enabled --no-legend 2>/dev/null | wc -l | tr -d ' ')"
echo "workspace_service_active=$(systemctl list-units 'utm-workspace@*' --state=active --no-legend 2>/dev/null | wc -l | tr -d ' ')"
echo "workspace_helper=$(sha256sum /usr/local/bin/utm-workspace 2>/dev/null | cut -d' ' -f1)"
