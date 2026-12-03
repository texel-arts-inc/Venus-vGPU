#!/bin/bash
set -eu

export PATH=/usr/bin:/usr/sbin
export LD_LIBRARY_PATH=/usr/lib64:/usr/lib
export HOME=/run/venus
export XDG_CACHE_HOME=/run/venus/cache

vram=/var/lib/venus-vram
mapfile -t profiles </etc/venus-gpu
gpu=${VENUS_GPU_PROFILE:-${profiles[0]}}
supported=
for profile in "${profiles[@]}"; do
    [[ $profile != "$gpu" ]] || supported=1
done
if [[ ! $supported ]]; then
    echo "Guest GPU profile is unavailable: $gpu"
    exec /usr/lib/venus/poweroff
fi

shutdown() {
    trap - ERR
    trap '' TERM INT
    for pid in "${console_reader:-}" "${bridge:-}" "${renderer:-}"; do
        [[ -n $pid ]] || continue
        kill -TERM "$pid" 2>/dev/null || true
    done
    for pid in "${console_reader:-}" "${bridge:-}" "${renderer:-}"; do
        [[ -n $pid ]] || continue
        wait "$pid" 2>/dev/null || true
    done
    case "$gpu" in
        nvidia) rmmod nvidia_drm nvidia_modeset nvidia 2>/dev/null || true ;;
        amd|intel|nouveau) rmmod "${target:-$gpu}" 2>/dev/null || true ;;
    esac
    if [[ ${vram_mounted:-} ]]; then
        umount "$vram" || echo "Failed to unmount Venus VRAM scratch"
    fi
    exec /usr/lib/venus/poweroff
}

startup_failed() {
    echo "Venus microVM runtime startup failed."
    shutdown
}

trap startup_failed ERR
trap shutdown TERM INT

setfiles /etc/venus-device-contexts /dev/console /dev/null /dev/random /dev/urandom 0<&- 1>&- 2>&-
exec </dev/console >/dev/console 2>&1
read -r -N 1 enforcing </sys/fs/selinux/enforce
test "$enforcing" = 1
mount -t tmpfs -o mode=0755,rootcontext=system_u:object_r:var_run_t:s0 tmpfs /run
mkdir -p -m 0700 "$HOME" "$vram"
mkdir -m 0700 "$XDG_CACHE_HOME"
chown -R 1000:1000 "$HOME"
setfiles /etc/venus-device-contexts "$HOME"


# Linux uses the key compiled into the matching kernel Image.
test "$(cat /sys/module/module/parameters/sig_enforce)" = Y

if [[ $gpu != amd && $gpu != intel && $gpu != nouveau ]]; then
    for ((attempt = 0; attempt < 100; attempt++)); do
        [[ -b /dev/vda ]] && break
        sleep 0.1
    done
    mount -t ext4 -o nosuid,nodev,noexec /dev/vda "$vram"
    vram_mounted=1
    echo "Venus microVM mounted VRAM scratch"
fi

if [[ $gpu == nouveau ]]; then
    for disk in /sys/class/block/vd*; do
        [[ -r $disk/serial ]] || continue
        serial=$(cat "$disk/serial" 2>/dev/null) || continue
        [[ $serial == venus-nvk-swap ]] || continue
        IFS=: read -r major minor < "$disk/dev"
        mknod -m 0600 /dev/venus-nvk-swap b "$major" "$minor"
        setfiles /etc/venus-device-contexts /dev/venus-nvk-swap
        break
    done
    if [[ ! -b /dev/venus-nvk-swap ]]; then
        echo 'Nouveau checkpoint swap device unavailable.'
        exit 1
    fi
fi

if [[ $gpu == none ]]; then
    echo 'VENUS MICROVM BOOTED enforcing=1 gpu=none'
    echo 'Type poweroff on the console to stop the VM.'
    while IFS= read -r line; do
        [[ $line != poweroff ]] || shutdown
    done
    shutdown
fi

pm_port=
for ((attempt = 0; attempt < 100; attempt++)); do
    for name in /sys/class/virtio-ports/vport*/name; do
        [[ -r $name ]] || continue
        [[ $(cat "$name") == com.texel-arts.venus-vgpu.pm ]] || continue
        device=${name%/name}
        pm_port=/dev/${device##*/}
        break
    done
    [[ -c $pm_port ]] && break
    sleep 0.1
done
test -c "$pm_port"
setfiles /etc/venus-device-contexts "$pm_port"
echo "Venus microVM found PM port $pm_port"

# Enable the existing AMD BAR zeroing workaround only for AMD passthrough.
# Retain the qualified NVIDIA DMA configuration and the common direct path.
quirks=0
[[ $gpu != amd ]] || quirks=1
insmod /usr/lib/venus/modules/apple_dma.ko enable_quirks="$quirks"
shopt -s nullglob
dma_bindings=(/sys/bus/pci/drivers/apple_dma/????:??:??.?)
shopt -u nullglob
if [[ ${#dma_bindings[@]} != 1 ]]; then
    echo "The Apple DMA companion did not bind. Refusing to start a GPU without its DMA mapping."
    startup_failed
fi
insmod /usr/lib/venus/modules/venus_ivshmem.ko
insmod /usr/lib/venus/modules/rv_guest_pool.ko
case "$gpu" in
    nvidia) target=nvidia_drm; icd=nvidia ;;
    amd) target=amdgpu; icd=radeon ;;
    intel) target=xe; icd=intel ;;
    nouveau) target=nouveau; icd=nouveau ;;
esac
export VK_DRIVER_FILES="/etc/vulkan/icd.d/${icd}_icd.json"
test -s "$VK_DRIVER_FILES"
while IFS= read -r module; do
    case "$module" in
        nvidia.ko)
            insmod "/usr/lib/venus/modules/$module" \
                NVreg_PreserveVideoMemoryAllocations=1 NVreg_UseKernelSuspendNotifiers=0 \
                NVreg_TemporaryFilePath="$vram"
            ;;
        xe.ko)
            # Xe still gates some discrete PCI IDs, including DG2, behind
            # force_probe. Enable only the Intel device assigned to this VM.
            [[ ${VENUS_INTEL_DEVICE:-} =~ ^[[:xdigit:]]{4}$ ]]
            insmod "/usr/lib/venus/modules/$module" force_probe="$VENUS_INTEL_DEVICE"
            ;;
        nvidia-drm.ko)
            insmod "/usr/lib/venus/modules/$module" modeset=1
            ;;
        *)
            insmod "/usr/lib/venus/modules/$module"
            ;;
    esac
done <"/usr/lib/venus/modules/gpu-load-list.$target"

gpu_nodes=()
case "$gpu" in
    nvidia)
        test -e /dev/nvidia0 || mknod -m 0660 /dev/nvidia0 c 195 0
        test -e /dev/nvidiactl || mknod -m 0660 /dev/nvidiactl c 195 255
        test -e /dev/nvidia-modeset || mknod -m 0660 /dev/nvidia-modeset c 195 254
        gpu_nodes=(/dev/nvidia0 /dev/nvidiactl /dev/nvidia-modeset)
        ;;
    amd|intel|nouveau)
        shopt -s nullglob
        render_nodes=(/dev/dri/renderD*)
        if [[ ${#render_nodes[@]} == 0 ]]; then
            echo "Linux $target did not create a DRM render node. Check the PCI and firmware messages above."
            startup_failed
        fi
        shopt -u nullglob
        ;;
    *)
        echo "Unknown guest GPU profile: $gpu"
        startup_failed
        ;;
esac
chown 1000:1000 /dev/venus-ivshmem /dev/rv-guest-pool "${gpu_nodes[@]}"
setfiles /etc/venus-device-contexts /dev/venus-ivshmem /dev/rv-guest-pool "${gpu_nodes[@]}"
for node in /dev/dri/card* /dev/dri/renderD*; do
    if [[ -c $node ]]; then
        chown 1000:1000 "$node"
        setfiles /etc/venus-device-contexts "$node"
    fi
done
if [[ $gpu == nvidia ]] && ! : <>/dev/nvidia0; then
    echo "NVIDIA driver could not open the GPU. See the NVRM messages above."
    startup_failed
fi

VENUS_GPU_PROFILE="$gpu" VENUS_RENDERER_PM=1 RENDER_SERVER_EXEC_PATH=/usr/libexec/virgl_render_server \
setpriv --reuid 1000 --regid 1000 --clear-groups \
    /usr/lib/venus/rv-renderer /dev/venus-ivshmem &
renderer=$!

for ((attempt = 0; attempt < 200; attempt++)); do
    kill -0 "$renderer"
    [[ -S $HOME/renderer-pm.sock ]] && break
    sleep 0.1
done
test -S "$HOME/renderer-pm.sock"

/usr/libexec/venus-pm-bridge --microvm "$pm_port" "$gpu" &
bridge=$!
bridge_open=
for ((attempt = 0; attempt < 100; attempt++)); do
    kill -0 "$bridge"
    for fd in /proc/"$bridge"/fd/*; do
        if [[ $fd -ef $pm_port ]]; then
            bridge_open=1
            break
        fi
    done
    [[ $bridge_open ]] && break
    sleep 0.1
done
test -n "$bridge_open"
kill -0 "$renderer" "$bridge"

(
    while IFS= read -r line; do
        if [[ $line == poweroff ]]; then
            kill -TERM 1
            break
        fi
    done
) </dev/console &
console_reader=$!

printf '%s\n' "VENUS MICROVM READY enforcing=1 gpu=$gpu" 'Type poweroff on the console to stop the VM.'
wait -n "$renderer" "$bridge" || true
echo "Venus microVM renderer or PM bridge exited."
shutdown
