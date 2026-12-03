#!/bin/sh
# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
set -eu

app_dir=$(CDPATH= cd -- "$(dirname -- "$0")/../app" && pwd)
output=${1:-"$app_dir/Venus.icns"}
work_dir=$(mktemp -d)
trap 'rm -rf -- "$work_dir"' EXIT

iconset="$work_dir/Venus.iconset"
mkdir "$iconset"
for size in 16 32 128 256 512; do
    doubled=$((size * 2))
    /usr/bin/sips -z "$size" "$size" "$app_dir/Venus.png" \
        --out "$iconset/icon_${size}x${size}.png" >/dev/null
    /usr/bin/sips -z "$doubled" "$doubled" "$app_dir/Venus.png" \
        --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
/usr/bin/iconutil -c icns -o "$output" "$iconset"
