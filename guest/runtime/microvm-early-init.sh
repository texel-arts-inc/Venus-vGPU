#!/bin/bash
set -eu
export PATH=/usr/bin:/usr/sbin
export LD_LIBRARY_PATH=/usr/lib64:/usr/lib
mount -t devtmpfs devtmpfs /dev
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t selinuxfs selinuxfs /sys/fs/selinux
read -r signature </sys/module/module/parameters/sig_enforce
test "$signature" = Y
mkdir /newroot
read -ra cmdline </proc/cmdline
for arg in "${cmdline[@]}"; do
    case "$arg" in
        venus.gpu=*) export VENUS_GPU_PROFILE=${arg#venus.gpu=} ;;
        venus.intel-device=*) export VENUS_INTEL_DEVICE=${arg#venus.intel-device=} ;;
    esac
done
root_drive=/dev/vdb
case "${VENUS_GPU_PROFILE:-}" in
    amd|intel|nouveau) root_drive=/dev/vda ;;
esac
for ((attempt = 0; attempt < 100; attempt++)); do
    [[ -b $root_drive ]] && break
    sleep 0.1
done
if [[ -x /provision-nvidia && ${VENUS_GPU_PROFILE:-nvidia} == nvidia ]]; then
    mount -t ext4 -o rw "$root_drive" /newroot
    if ! /provision-nvidia /newroot; then
        echo 'NVIDIA driver provisioning failed.'
        exit 1
    fi
    mount -o remount,ro /newroot
else
    mount -t ext4 -o ro "$root_drive" /newroot
fi
mount --move /dev /newroot/dev
mount --move /proc /newroot/proc
mount --move /sys /newroot/sys
exec /bootstrap-policy
