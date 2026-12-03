#!/bin/bash
# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
set -euo pipefail

root=$1
drive=/dev/vdc
config=$root/etc/venus-nvidia-data
read -r version size offset checksum < "$config"
for ((attempt = 0; attempt < 100; attempt++)); do
    [[ -b $drive ]] && break
    sleep 0.1
done
[[ -b $drive ]]
read -r actual _ <<< "$(head -c "$size" "$drive" | sha256sum)"
[[ $actual == "$checksum" ]]

work=$root/tmp/venus-driver
mkdir -m 0700 "$work"
trap 'rm -rf -- "$work"' EXIT
driver_files=()
while read -r source destination; do
    [[ -n $source && -n $destination ]]
    driver_files+=("$source")
done < "$root/etc/venus-nvidia-files"
head -c "$size" "$drive" | tail -c "+$((offset + 1))" |
    tar --zstd --extract --file=- --directory="$work" --no-same-owner --no-same-permissions -- "${driver_files[@]}"

while read -r source destination; do
    target="$root/$destination"
    [[ -f $target && ! -L $target && ! -s $target ]]
    # Keep the existing, SELinux-labeled inode.
    cat "$work/$source" > "$target"
done < "$root/etc/venus-nvidia-files"

for name in libGLX_nvidia.so.0 libEGL_nvidia.so.0 libnvidia-ml.so.1; do
    chroot "$root" /lib/ld-linux-aarch64.so.1 --list "/usr/lib64/$name" >/dev/null
done
echo "Verified NVIDIA $version guest libraries"
