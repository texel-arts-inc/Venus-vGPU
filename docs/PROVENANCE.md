# Source provenance

| Component | Revision or source |
| --- | --- |
| Mesa | `mesa-26.3.1`, commit `fec8830e9c94b1d67f3d8469467d5529fb2978cd` from [Mesa Git](https://gitlab.freedesktop.org/mesa/mesa) |
| Guest Mesa NVK | [Mesa 26.2.6 release archive](https://archive.mesa3d.org/mesa-26.2.6.tar.xz) with patches for [mapped VRAM clears](../patches/mesa/nvk-bar1-clears.patch), [DMA-BUF imports](../patches/mesa/nvk-dmabuf-properties.patch), and [host-write visibility on Ada](../patches/mesa/nvk-venus-host-writes.patch). Mesa and the Rust subproject notices are in the guest NVK license directory. |
| Venus protocol | `v1.1.3`, commit `ca19b6358d7cc491bc3e4de76f04c6700876a8fa` from [Venus protocol Git](https://gitlab.freedesktop.org/virgl/venus-protocol) |
| virglrenderer | Commit `dd0652b13e589c4c124ea79123a3adcd85173f4f` from [UTM virglrenderer](https://github.com/utmapp/virglrenderer) |
| QEMU | `v11.1.4`, commit `d82d183997549b1c62836a19621dad1cb48fbaf5` from [QEMU Git](https://github.com/qemu/qemu) |
| Apple VFIO | DriverKit and Apple DMA source derived from [Scott Goldman's QEMU VFIO Apple port](https://github.com/scottjg/qemu-vfio-apple/tree/335a6f24229a5c985b63ea8ab001ae088786e3a4) |
| Linux | `v7.3.7`, commit `c75c928bb4af01748aa107d9fb254e7ac79c49a9` from [Linux stable Git](https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git). The [Linux patch series](../patches/linux) includes Nouveau checkpoint handling and GPU caching scoped to Venus-exported coherent memory on Ada. |
| NVIDIA reference driver | `620.85.02` from [NVIDIA's arm64 release directory](https://download.nvidia.com/XFree86/Linux-aarch64/620.85.02/). The runfile supplies the licensed user-space inputs. The guest kernel modules are built separately from source. |
| NVIDIA open kernel module source | `620.85.02`, commit `f6913565e860631c94879f463d0f3e0a7e7da9e2` from [NVIDIA Git](https://github.com/NVIDIA/open-gpu-kernel-modules/tree/f6913565e860631c94879f463d0f3e0a7e7da9e2), with the [Venus shared-pool cache patch](../patches/nvidia-open/venus-pool-cache.patch) |
| Vulkan loader and headers | Vulkan 1.4.369. [Khronos Vulkan-Loader](https://github.com/KhronosGroup/Vulkan-Loader/tree/bdeb6dc40fe4330a7dda0aa630a5b80c65c5f8f3) at `bdeb6dc40fe4330a7dda0aa630a5b80c65c5f8f3` and [Vulkan-Headers](https://github.com/KhronosGroup/Vulkan-Headers/tree/d277a0a3cda9c682708c93279f0c72cd6b0ae3f3) at `d277a0a3cda9c682708c93279f0c72cd6b0ae3f3` |
| QEMU host libraries | Archive versions, URLs, and hashes in [host/qemu/sources.json](../host/qemu/sources.json) |
| QEMU firmware and option ROMs | The 1.1 local DMG uses EDK2 `edk2-stable202611` at `556dcfb466e9f05affeaff881d738807f8156d3c`. Check the build configuration, submodules and each QEMU option ROM against the exact public payload. [EDK2 source](https://github.com/tianocore/edk2/tree/556dcfb466e9f05affeaff881d738807f8156d3c) |
| Vulkan CTS (optional test patch) | `vulkan-cts-1.4.7.1`, commit `0d18b347943e5e843529a05c95220e27fe30c538` from [Khronos VK-GL-CTS](https://github.com/KhronosGroup/VK-GL-CTS) |
| Ollama | `v0.40.16`, commit `d63b702609c4300a2ca07be2bdb0adb9834725e5` from [Ollama Git](https://github.com/ollama/ollama) |
| llama.cpp for Ollama | `b12177`, commit `6c01da6278ab6c69ed67d9124806b50d2b299ba7` from [llama.cpp Git](https://github.com/ggml-org/llama.cpp) |

Upstream components keep their original licenses and copyright notices. The
patches record the source modifications applied by CMake. A binary release
needs the corresponding source and build scripts for its GPL components
and the notices required by each bundled dependency. Publish source
alongside any binary release and keep local signing keys and credentials
outside the repository.

The public source archive contains source and build instructions. It
does not carry a blanket relicensing of third-party code or the NVIDIA
driver. First-party source files without a license notice need a grant from
their rights holder before public redistribution. The development
installer uses a local signing path. Distribution on normal macOS systems
requires an appropriately provisioned and notarized DriverKit release.

Review the Apple DMA integration and the driver agreement for the intended
Apple Silicon host and NVIDIA GPU configuration.

The Venus app icon depicts a lava flow on the surface of Venus. The selected
artwork was provided to the project as `host/app/Venus.png`. The icon build
resizes it into the macOS icon set and packages it as `Venus.icns`.

## Native Vulkan ICDs

The package stages optional macOS ICDs from the build input documented in
the [host build guide](../host/README.md#native-vulkan-drivers). Keep the
upstream source revisions, binary origin, and license texts in that input's
`licenses` directory. The package installs these records with the other
third-party notices. Record any SDK-supplied binary against its exact SDK
version.

The 1.1 local DMG includes these native driver inputs. The packaged
`OpenSourceLicenses/Native-Vulkan/SOURCES.txt` records their revisions and
archive checksum.

| ICD | Input |
| --- | --- |
| MoltenVK 1.4.1 | Source-built from the UTM MoltenVK fork at `6f2002d1a583c3347827cbce1c1b8a33aeec2077`. |
| KosmicKrisp | LunarG macOS Vulkan SDK 1.4.363.1. LunarG identifies the corresponding Mesa fork tag as `vulkan-sdk-1.4.363.0`. [SDK release notes](https://vulkan.lunarg.com/doc/view/1.4.363.1/mac/release_notes.html) |
| Lavapipe | Mesa 26.3.1 with LLVM 15.0.7 linked statically. [LLVM source](https://github.com/llvm/llvm-project/tree/llvmorg-15.0.7) |

## AMD and Intel guest drivers

RADV and ANV use the pinned Mesa source. The GPU firmware comes from Fedora's
`amd-gpu-firmware` and `intel-gpu-firmware` packages. Attach the matching
`linux-firmware-whence` and vendor license notices and keep the firmware bytes
unmodified. The package's `OpenSourceLicenses/Guest-GPU` lists the exact source
RPM identifiers. The guest build applies the [managed sleep patch](../patches/linux/venus-drm-pm.patch)
to the pinned kernel source before compiling and signing the AMD and Intel modules. Fedora-supplied binaries copied into the microVM and initramfs are recorded
in `OpenSourceLicenses/Guest-Fedora/Components.tsv`, together with their source
RPMs and license texts. When Fedora subpackages share a license, the
collector uses documents from the common source RPM group. Supplemental
copyright and license texts in `guest/licenses/fedora` were extracted from
the exact named Fedora source RPMs. Preserve the source RPM and recheck its
notices when updating one of those packages.
[Fedora AMD firmware](https://packages.fedoraproject.org/pkgs/linux-firmware/amd-gpu-firmware/) ·
[Fedora Intel firmware](https://packages.fedoraproject.org/pkgs/linux-firmware/intel-gpu-firmware/)

## NVIDIA

The first-launch download profile distributes signed NVIDIA open kernel
modules built from the pinned NVIDIA release. Preserve the upstream license
and copyright notices for those modules and record the exact corresponding
source. Users obtain the optional proprietary Vulkan libraries and firmware
directly from NVIDIA under its driver agreement.
[NVIDIA open module license](../LICENSES/NVIDIA-open-gpu-kernel-modules-COPYING.txt)
[NVIDIA driver agreement](https://download.nvidia.com/XFree86/Linux-aarch64/620.85.02/license.txt)

## License scope

| Source path | License scope |
| --- | --- |
| `cmake/`, top-level CMake, and original Cornell demo | Apache-2.0 WITH LLVM-exception for files marked with that SPDX expression |
| `patches/mesa/` | Each affected Mesa file's terms. New files with an existing notice retain it. |
| `patches/virglrenderer/` | The virglrenderer source terms, including the applicable MIT notices. |
| `patches/qemu/`, `host/qemu/pm/` | QEMU's applicable GPL terms and the terms of the respective source files. |
| `patches/vulkan-loader/` | Apache-2.0, as in the affected Khronos Vulkan loader source. |
| `patches/vulkan-cts/` | Apache-2.0, as in the affected Khronos CTS source. |
| `patches/ollama/` | MIT, as in the upstream Ollama source. |
| `patches/linux/` | Each affected Linux source file's license and upstream notices. |
| `guest/kernel/modules/` | The SPDX expression in each source file, including the Linux syscall exception on the UAPI header. |
| `host/app/` and `host/driver/` | Follow the notices in individual files. The pinned fork's GPL fallback describes the QEMU emulator. Confirm the rights for its standalone macOS app and DriverKit files and any other historical additions without a traceable grant. |
| Historical guest renderer, launcher, and policy sources | Existing notices and upstream terms. Historical files without a traceable license grant need ownership and license confirmation. |

The license texts live in [LICENSES](../LICENSES). The
[NOTICE](../NOTICE) lists projects, upstream contributors, and the demo's
scene reference.
