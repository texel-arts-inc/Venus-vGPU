#!/bin/bash
# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
set -euo pipefail
source_dir=$1 build=$2 output=$3 gpu=$4 vram_mib=$5 qemu_img=$6 python=$7
renderer=$8 virgl_lib=$9 virgl_server=${10} pm_bridge=${11} gpu_power=${12}
bootstrap=${13} poweroff=${14} external_nvidia=${15:-OFF} mesa_prefix=${16:-/usr} nvk_prefix=${17:-}
source "$source_dir/cmake/gpu-profiles.sh"
mapfile -t profiles < <(guest_gpu_profiles "$gpu")
(("${#profiles[@]}"))
export LC_ALL=C TZ=UTC
export E2FSPROGS_FAKE_TIME=$SOURCE_DATE_EPOCH
unset LD_LIBRARY_PATH

nvidia=$build/nvidia-installer
umask 022

if [[ $(id -u) != 0 ]]; then
    echo 'Build the guest images as root in the dedicated aarch64 Fedora builder (SELinux policy store and root-owned images).' >&2
    exit 1
fi

work=$(mktemp -d "$build/images.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
runtime=$work/runtime
early=$work/early
policy_root=$work/policy
result=$work/result
mkdir -p "$result" "$runtime" "$early" "$policy_root/etc/selinux" "$policy_root/store"
chmod 0755 "$runtime" "$early"

# Compile the Fedora targeted base plus the two Venus policy modules into a
# temporary store. The builder's SELinux settings and policy remain untouched.
cp -a /etc/selinux/config /etc/selinux/targeted "$policy_root/etc/selinux/"
cp -a /var/lib/selinux/targeted "$policy_root/store/"
semodule -N -p "$policy_root" -S /store -s targeted \
    -i "$source_dir/runtime/venus-pm.cil" "$source_dir/runtime/microvm-selinux.cil"
policy_dir=$policy_root/etc/selinux/targeted
policy=$(find "$policy_dir/policy" -maxdepth 1 -type f -name 'policy.*' -print | sort -V | tail -n 1)
test -f "$policy"

add_file() {
    local source=$1 destination=$2
    install -d "$image_tree$(dirname "$destination")"
    cp -L -- "$source" "$image_tree$destination"
    printf '%s:%s\t%s\n' "${image_tree##*/}" "$destination" "$source" >> "$work/fedora-files.tsv"
}

add_elf() {
    local source=$1 destination=$2 linked dependency
    if [[ $external_nvidia != ON || $source != "$nvidia/"* ]]; then
        add_file "$source" "$destination"
    fi
    if ! linked=$(ldd "$source") || [[ $linked == *'not found'* ]]; then
        printf '%s\n' "$linked" >&2
        return 1
    fi
    while IFS= read -r dependency; do
        case "$dependency" in
            */libvirglrenderer.so.1) continue ;; # Staged above under its guest SONAME.
            "$nvidia/"*)
                # Install the name reported by ldd, including versioned DT_NEEDED entries.
                if [[ $external_nvidia != ON ]]; then
                    add_file "$dependency" "/usr/lib64/${dependency##*/}"
                fi
                continue
                ;;
            */libcuda.so*|*/libnvcuvid.so*|*/libnvidia-*.so*|*/libGLX_nvidia.so*|*/libEGL_nvidia.so*)
                printf 'NVIDIA dependency was resolved outside the pinned archive: %s\n' "$dependency" >&2
                return 1
                ;;
        esac
        if [[ $mesa_prefix != /usr && $dependency == "$mesa_prefix/"* ]]; then
            add_file "$dependency" "/usr/lib64/${dependency##*/}"
        else
            add_file "$dependency" "$dependency"
        fi
    done < <(awk '/=> \// {print $3} /^[[:space:]]*\// {print $1}' <<< "$linked")
}

make_usrmerge() {
    mkdir -p "$image_tree"/usr/{bin,sbin,lib,lib64}
    for path in bin sbin lib lib64; do
        ln -s "usr/$path" "$image_tree/$path"
    done
}

image_tree=$runtime
make_usrmerge
mkdir -p "$runtime"/{dev,proc,sys,run,etc/vulkan/icd.d,usr/lib/venus/modules,var/lib/venus-vram}
install -d -m 1777 "$runtime/tmp"
for command in bash mount umount insmod rmmod mknod chown mkdir cat setpriv sleep setfiles; do
    path=$(command -v "$command")
    add_elf "$path" "/usr/bin/$command"
done
add_elf "$virgl_lib" /usr/lib64/libvirglrenderer.so.1
export LD_LIBRARY_PATH="$(dirname "$virgl_lib")"
add_elf "$renderer" /usr/lib/venus/rv-renderer
add_elf "$virgl_server" /usr/libexec/virgl_render_server
unset LD_LIBRARY_PATH
add_elf "$pm_bridge" /usr/libexec/venus-pm-bridge
add_elf "$gpu_power" /usr/libexec/venus-gpu-power
add_elf "$poweroff" /usr/lib/venus/poweroff
add_elf /usr/lib64/libvulkan.so.1 /usr/lib64/libvulkan.so.1
add_elf /usr/lib64/libEGL.so.1 /usr/lib64/libEGL.so.1

install -m 0755 "$source_dir/runtime/microvm-init.sh" "$runtime/init"
install -m 0644 "$policy" "$runtime/etc/venus-policy"
printf 'runtime:/etc/venus-policy\trpm:%s\n' selinux-policy selinux-policy-targeted >> "$work/fedora-files.tsv"
install -m 0644 "$source_dir/runtime/microvm-device-contexts" "$runtime/etc/venus-device-contexts"
install -m 0644 "$build/guest-modules/"* "$runtime/usr/lib/venus/modules/"
printf '%s\n' "${profiles[@]}" > "$result/gpu-profiles"
install -m 0644 "$result/gpu-profiles" "$runtime/etc/venus-gpu"
printf 'root:x:0:0:root:/root:/bin/bash\nvenus:x:1000:1000:Venus:/run/venus:/bin/bash\n' > "$runtime/etc/passwd"
printf 'root:x:0:\nvenus:x:1000:\n' > "$runtime/etc/group"

if [[ $gpu == nvidia || $gpu == multi ]]; then
    version=620.85.02
    ln -sfn "libcuda.so.$version" "$nvidia/libcuda.so.1"
    export LD_LIBRARY_PATH=$nvidia
    add_elf "$nvidia/libGLX_nvidia.so.$version" /usr/lib64/libGLX_nvidia.so.0
    add_elf "$nvidia/libEGL_nvidia.so.$version" /usr/lib64/libEGL_nvidia.so.0
    add_elf "$nvidia/libnvidia-ml.so.$version" /usr/lib64/libnvidia-ml.so.1
    for name in cfg eglcore glcore glsi glvkspirv gpucomp rtcore allocator; do
        add_elf "$nvidia/libnvidia-$name.so.$version" "/usr/lib64/libnvidia-$name.so.$version"
    done
    if [[ -f $nvidia/libnvidia-present.so.$version ]]; then
        add_elf "$nvidia/libnvidia-present.so.$version" "/usr/lib64/libnvidia-present.so.$version"
    fi
    unset LD_LIBRARY_PATH
    if [[ $external_nvidia == ON ]]; then
        manifest="$source_dir/runtime/nvidia-driver.json"
        cp "$manifest" "$result/nvidia-driver.json"
        license="$build/NVIDIA-$version-license.txt"
        read -r actual _ <<< "$(sha256sum "$license")"
        test "$actual" = "$("$python" -c 'import json, sys; print(json.load(open(sys.argv[1]))["licenseSHA256"])' "$manifest")"
        cp "$license" "$result/nvidia-driver-license.txt"
        "$python" - "$manifest" > "$runtime/etc/venus-nvidia-data" <<'PYDATA'
import json
import sys
with open(sys.argv[1]) as source:
    data = json.load(source)
print(data["version"], data["archiveSize"], data["archiveOffset"], data["archiveSHA256"])
PYDATA
        # The early boot path runs before SELinux loads its policy. Create and
        # label destinations in the base image so provisioning only writes bytes.
        mkdir -p "$runtime/usr/share/glvnd/egl_vendor.d" "$runtime/usr/share/licenses/nvidia-driver"
        for name in libGLX_nvidia libEGL_nvidia libnvidia-ml libnvidia-cfg libnvidia-eglcore \
                    libnvidia-glcore libnvidia-glsi libnvidia-glvkspirv libnvidia-gpucomp \
                    libnvidia-rtcore libnvidia-allocator libnvidia-tls libnvidia-rmapi-tegra libnvidia-present libcuda; do
            source="$name.so.$version"
            case "$name" in
                libGLX_nvidia|libEGL_nvidia) destination="$name.so.0" ;;
                libnvidia-ml|libcuda) destination="$name.so.1" ;;
                *) destination="$source" ;;
            esac
            install -m 0644 /dev/null "$runtime/usr/lib64/$destination"
            printf '%s %s\n' "$source" "usr/lib64/$destination"
        done > "$runtime/etc/venus-nvidia-files"
        for entry in 'LICENSE usr/share/licenses/nvidia-driver/LICENSE' \
                     'nvidia_icd.json etc/vulkan/icd.d/nvidia_icd.json' \
                     '10_nvidia.json usr/share/glvnd/egl_vendor.d/10_nvidia.json'; do
            read -r source destination <<< "$entry"
            install -m 0644 /dev/null "$runtime/$destination"
            printf '%s %s\n' "$source" "$destination"
        done >> "$runtime/etc/venus-nvidia-files"
        while IFS= read -r firmware; do
            [[ -n $firmware ]] || continue
            install -D -m 0644 /dev/null "$runtime/usr/lib/firmware/$firmware"
            printf '%s %s\n' "firmware/${firmware##*/}" "usr/lib/firmware/$firmware"
        done < <(modinfo -F firmware "$build/guest-modules/nvidia.ko" | sort -u) >> "$runtime/etc/venus-nvidia-files"
    else
        # Check the staged root in isolation so the builder cannot supply missing libraries.
        for library in libGLX_nvidia.so.0 libEGL_nvidia.so.0 libnvidia-ml.so.1; do
            if ! chroot "$runtime" /lib/ld-linux-aarch64.so.1 --list "/usr/lib64/$library"; then
                printf 'NVIDIA dependency check failed in the guest image: %s\n' "$library" >&2
                exit 1
            fi
        done
        add_file "$nvidia/nvidia_icd.json" /etc/vulkan/icd.d/nvidia_icd.json
        add_file "$nvidia/10_nvidia.json" /usr/share/glvnd/egl_vendor.d/10_nvidia.json
        add_file "$nvidia/LICENSE" /usr/share/licenses/nvidia-driver/LICENSE
        while IFS= read -r firmware; do
            [[ -n $firmware ]] || continue
            source="$nvidia/firmware/$firmware"
            if [[ ! -f $source ]]; then
                source="$nvidia/firmware/${firmware##*/}"
            fi
            add_file "$source" "/usr/lib/firmware/$firmware"
        done < <(modinfo -F firmware "$build/guest-modules/nvidia.ko")
    fi
fi
if [[ $gpu == nouveau || $gpu == multi || $gpu == multi-open ]]; then
    declare -A firmware_destinations
    while IFS= read -r firmware; do
        [[ $firmware == nvidia/* ]] || continue
        for suffix in '' .xz .zst; do
            source="/usr/lib/firmware/$firmware$suffix"
            [[ -f $source ]] || continue
            destination="/usr/lib/firmware/$firmware$suffix"
            target=$(readlink -f "$source")
            if [[ ${firmware_destinations[$target]+present} ]]; then
                mkdir -p "$runtime$(dirname "$destination")"
                ln "$runtime${firmware_destinations[$target]}" "$runtime$destination"
            else
                add_file "$source" "$destination"
                firmware_destinations[$target]=$destination
            fi
            break
        done
    done < <(modinfo -F firmware "$build/guest-modules/nouveau.ko" | sort -u)
    if [[ ! -d $runtime/usr/lib/firmware/nvidia/ad102/gsp ]]; then
        echo 'Install Fedora nvidia-gpu-firmware with the Linux kernel version’s required Ada GSP firmware.' >&2
        exit 1
    fi
fi

stage_mesa_icd() {
    local name=$1 prefix=$2 manifest library suffix
    local -a icds=("$prefix/share/vulkan/icd.d/"${name}_icd*.json)
    if [[ ${#icds[@]} != 1 || ! -f ${icds[0]} ]]; then
        printf 'Missing %s ICD under %s/share/vulkan/icd.d\n' "$name" "$prefix" >&2
        return 1
    fi
    manifest=${icds[0]}
    library=$("$python" -c 'import json, sys; print(json.load(open(sys.argv[1]))["ICD"]["library_path"])' "$manifest")
    case $library in
        /usr/*) library="$prefix/${library#/usr/}" ;;
        /*) ;;
        */*) library="$(dirname "$manifest")/$library" ;;
        *) library="$prefix/lib64/$library" ;;
    esac
    suffix=${library##*/}
    add_elf "$library" "/usr/lib64/$suffix"
    "$python" - "$manifest" "$suffix" > "$runtime/etc/vulkan/icd.d/${name}_icd.json" <<'PYICD'
import json, sys
with open(sys.argv[1]) as source:
    manifest = json.load(source)
manifest["ICD"]["library_path"] = "/usr/lib64/" + sys.argv[2]
json.dump(manifest, sys.stdout, indent=2)
PYICD
    chroot "$runtime" /lib/ld-linux-aarch64.so.1 --list "/usr/lib64/$suffix"
}

stage_firmware_directory() {
    local domain=$1
    install -d "$runtime/usr/lib/firmware"
    # Preserve Fedora's original compressed blobs and same-directory aliases.
    cp -a "/usr/lib/firmware/$domain" "$runtime/usr/lib/firmware/"
}

stage_firmware_notices() {
    local package=$1 notice
    shift
    local destination="$result/guest-gpu-notices/$package"
    install -d "$destination"
    for notice in "$@"; do
        install -m 0644 "/usr/share/licenses/$package/$notice" "$destination/"
    done
    rpm -q --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}\n%{SOURCERPM}\n' "$package" > "$destination/source-rpm.txt"
}

if [[ $gpu == nouveau || $gpu == multi || $gpu == multi-open ]]; then
    stage_mesa_icd nouveau "${nvk_prefix:?Missing the patched NVK build prefix}"
    add_file "$nvk_prefix/share/drirc.d/00-nvk-defaults.conf" /usr/share/drirc.d/00-nvk-defaults.conf
    stage_firmware_notices nvidia-gpu-firmware LICENCE.nvidia
    cp -a "$nvk_prefix/share/licenses/mesa" "$result/guest-gpu-notices/NVK"
fi

if [[ $gpu == amd || $gpu == multi || $gpu == multi-open ]]; then
    stage_mesa_icd radeon "$mesa_prefix"
    for config in "$mesa_prefix/share/drirc.d/"*radv*.conf; do
        [[ ! -f $config ]] || add_file "$config" "/usr/share/drirc.d/${config##*/}"
    done
    # amdgpu synthesizes some firmware names from IP versions at runtime.
    stage_firmware_directory amdgpu
    stage_firmware_notices amd-gpu-firmware LICENSE.amdgpu
fi
if [[ $gpu == intel || $gpu == multi || $gpu == multi-open ]]; then
    stage_mesa_icd intel "$mesa_prefix"
    for config in "$mesa_prefix/share/drirc.d/"*anv*.conf; do
        [[ ! -f $config ]] || add_file "$config" "/usr/share/drirc.d/${config##*/}"
    done
    stage_firmware_directory xe
    # Xe shares display firmware with i915. Retain the names requested by Xe,
    # including DMC compatibility names and symlinks in Fedora's firmware.
    while IFS= read -r firmware; do
        [[ $firmware == i915/* ]] || continue
        for suffix in '' .zst .xz; do
            source="/usr/lib/firmware/$firmware$suffix"
            if [[ -f $source ]]; then
                add_file "$source" "/usr/lib/firmware/$firmware$suffix"
                break
            fi
        done
    done < <(modinfo -F firmware "$build/guest-modules/xe.ko" | sort -u)
    stage_firmware_notices intel-gpu-firmware LICENSE.xe LICENSE.i915
fi
if [[ -d $result/guest-gpu-notices ]]; then
    mesa_defaults="$mesa_prefix/share/drirc.d/00-mesa-defaults.conf"
    if [[ -f $mesa_defaults ]]; then
        add_file "$mesa_defaults" /usr/share/drirc.d/00-mesa-defaults.conf
    fi
    # Resolve firmware aliases within the staged image, including those
    # that cross from Xe to the i915 display firmware directory.
    "$python" - "$runtime/usr/lib/firmware" <<'PYFIRMWARE'
import shutil
import sys
from pathlib import Path

stage = Path(sys.argv[1])
system = Path("/usr/lib/firmware").resolve()
for alias in sorted(stage.rglob("*")):
    if not alias.is_symlink():
        continue
    source = system / alias.relative_to(stage)
    target = source.resolve(strict=True)
    relative = target.relative_to(system)
    destination = stage / relative
    if not destination.exists():
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(target, destination)
    alias.unlink()
    alias.symlink_to(Path("../" * (len(alias.relative_to(stage).parts) - 1)) / relative)
PYFIRMWARE
    stage_firmware_notices linux-firmware-whence LICENSE WHENCE
    if [[ $gpu != nouveau ]]; then
        mesa_notices="$mesa_prefix/share/licenses/mesa"
        if [[ $mesa_prefix == /usr && ! -d $mesa_notices ]]; then
            mesa_notices=/usr/share/licenses/mesa-vulkan-drivers
        fi
        cp -a "$mesa_notices" "$result/guest-gpu-notices/Mesa"
    fi
fi

image_tree=$early
make_usrmerge
mkdir -p "$early"/{dev,proc,sys}
for command in bash mount mkdir sleep; do
    path=$(command -v "$command")
    add_elf "$path" "/usr/bin/$command"
done
install -m 0755 "$source_dir/runtime/microvm-early-init.sh" "$early/init"
add_elf "$bootstrap" /bootstrap-policy
if [[ $external_nvidia == ON ]]; then
    for command in head tail sha256sum tar zstd cat rm chroot; do
        add_elf "$(command -v "$command")" "/usr/bin/$command"
    done
    install -m 0755 "$source_dir/runtime/provision-nvidia.sh" "$early/provision-nvidia"
fi

find "$runtime" "$early" -print0 | xargs -0 touch -h -d "@$SOURCE_DATE_EPOCH"
(
    cd "$early"
    find . -print0 | sort -z | cpio --null -o --format=newc --reproducible --owner=0:0 --quiet
) | zstd -q -T1 -3 -o "$result/guest.initrd"
zstd -t "$result/guest.initrd"

root_uuid=fbefbfbb-46f3-4041-a4cf-00e17d5f4132
vram_uuid=6077afdf-362b-4173-a162-a72b20486076
root_size_mib=$(du -sm "$runtime" | cut -f1)
root_size_mib=$((root_size_mib + 256))
if [[ $external_nvidia == ON ]]; then
    root_size_mib=$((root_size_mib + 1024))
fi
truncate -s "${root_size_mib}M" "$work/venus-root.ext4"
mke2fs -q -t ext4 -m 0 -U "$root_uuid" -L venus-runtime \
    -E "root_owner=0:0,no_copy_xattrs,hash_seed=$root_uuid,lazy_itable_init=0,lazy_journal_init=0" \
    -d "$runtime" "$work/venus-root.ext4"
"$python" "$source_dir/cmake/label-ext4.py" "$work/venus-root.ext4" \
    --root "$runtime" --contexts "$policy_dir/contexts/files/file_contexts"
e2fsck -fn "$work/venus-root.ext4"

truncate -s "${vram_mib}M" "$work/venus-vram.ext4"
mke2fs -q -t ext4 -m 0 -U "$vram_uuid" -L venus-vram \
    -E "root_owner=0:0,hash_seed=$vram_uuid,lazy_itable_init=0,lazy_journal_init=0" "$work/venus-vram.ext4"
"$python" "$source_dir/cmake/label-ext4.py" "$work/venus-vram.ext4"
e2fsck -fn "$work/venus-vram.ext4"

"$qemu_img" convert -f raw -O qcow2 "$work/venus-root.ext4" "$result/venus-root.qcow2"
"$qemu_img" convert -f raw -O qcow2 "$work/venus-vram.ext4" "$result/vram.qcow2"
"$qemu_img" check "$result/venus-root.qcow2"
"$qemu_img" check "$result/vram.qcow2"
if [[ " ${profiles[*]} " == *" nouveau "* ]]; then
    truncate -s "${vram_mib}M" "$work/venus-nouveau-swap.raw"
    mkswap --pagesize 4096 --label venus-nvk-swap \
        --uuid 7bf15a2f-4cc7-4eb4-9b28-4c1d11e44bde "$work/venus-nouveau-swap.raw"
    "$qemu_img" convert -f raw -O qcow2 "$work/venus-nouveau-swap.raw" "$result/nouveau-swap.qcow2"
    "$qemu_img" check "$result/nouveau-swap.qcow2"
fi
install -m 0644 "$build/kbuild/arch/arm64/boot/Image" "$result/Image"
"$python" "$source_dir/cmake/fedora-notices.py" "$work/fedora-files.tsv" \
    "$source_dir/licenses/fedora" "$result/guest-fedora-notices"
rpm -qa --qf '%{NAME}-%{EPOCHNUM}:%{VERSION}-%{RELEASE}.%{ARCH}\n' | sort > "$result/builder-rpms.txt"
(
    cd "$result"
    files=(Image guest.initrd venus-root.qcow2 vram.qcow2 gpu-profiles builder-rpms.txt)
    if [[ -f nouveau-swap.qcow2 ]]; then
        files+=(nouveau-swap.qcow2)
    fi
    if [[ $external_nvidia == ON ]]; then
        files+=(nvidia-driver.json nvidia-driver-license.txt)
    fi
    if [[ -d guest-gpu-notices ]]; then
        while IFS= read -r notice; do files+=("$notice"); done < <(find guest-gpu-notices -type f | sort)
    fi
    while IFS= read -r notice; do files+=("$notice"); done < <(find guest-fedora-notices -type f | sort)
    sha256sum "${files[@]}" > SHA256SUMS
)
mkdir -p "$output"
if [[ ! -e $result/nouveau-swap.qcow2 ]]; then
    rm -f -- "$output/nouveau-swap.qcow2"
fi
if [[ $external_nvidia != ON ]]; then
    rm -f -- "$output/nvidia-driver.json" "$output/nvidia-driver-license.txt"
fi
rm -rf -- "$output/guest-gpu-notices" "$output/guest-fedora-notices"
mv -f -- "$result/"* "$output/"
