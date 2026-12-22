#!/bin/sh
# Prints facts about the build machine as key=value lines; the builder stores them in the manifest.
. /etc/os-release
echo "os=$PRETTY_NAME"
echo "kernel=$(uname -r)"
echo "architecture=$(uname -m)"
echo "cloud_image_serial=$(awk '/^serial:/ {print $2}' /etc/cloud/build.info 2>/dev/null)"
echo "openssh_server=$(dpkg-query -W -f '${Version}' openssh-server 2>/dev/null)"
echo "docker=$(docker version --format '{{.Server.Version}}' 2>/dev/null)"
echo "compose=$(docker compose version --short 2>/dev/null)"
echo "vulkan_device=$(vulkaninfo --summary 2>/dev/null | awk -F'= ' '/deviceName/ {print $2; exit}')"
echo "vulkan_device_type=$(vulkaninfo --summary 2>/dev/null | awk -F'= ' '/deviceType/ {print $2; exit}')"
echo "render_node=$(ls /dev/dri/renderD* 2>/dev/null | head -1)"
echo "docker_images=$(docker image ls -q 2>/dev/null | wc -l | tr -d ' ')"
