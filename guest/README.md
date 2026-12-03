# Venus guest

Build in a dedicated Fedora 45 aarch64 Linux VM or machine. The builder uses native GCC, Fedora userspace and the Fedora targeted SELinux policy. Allow at least 12 GiB of free build space for the Linux Git checkout, Kbuild files and image staging. Image assembly needs root access to the local policy store and creates root-owned filesystem contents. It compiles policy in a temporary copy of the store, and writes the kernel, initramfs and disk images to the CMake binary tree.

Install the builder tools and libraries.

```sh
sudo dnf install \
  cmake git-core gcc gcc-c++ make binutils bc bison flex perl \
  openssl openssl-devel elfutils-libelf-devel \
  python3 meson ninja-build pkgconf-pkg-config \
  libepoxy-devel mesa-libgbm-devel libdrm-devel vulkan-loader vulkan-headers \
  libglvnd-egl policycoreutils selinux-policy-targeted e2fsprogs cpio zstd kmod \
  util-linux qemu-img
```

From the repository root, configure and build with a separate output directory.

```sh
cmake -S . -B /var/tmp/venus-guest-build -G Ninja \
  -DVENUS_BUILD_GUEST=ON -DVENUS_GUEST_GPU=none
sudo cmake --build /var/tmp/venus-guest-build --target venus-guest
```

The `venus-guest` target generates `guest/artifacts/Image`, `guest/artifacts/guest.initrd`, `guest/artifacts/venus-root.qcow2` and `guest/artifacts/vram.qcow2`. Use that directory as `VENUS_GUEST_ARTIFACTS_DIR` when packaging on macOS. The host supplies the base device tree from the matching QEMU topology. Run `sha256sum -c SHA256SUMS` in the output directory to check the four boot files and the builder RPM manifest.

## GPU profiles

- `VENUS_GUEST_GPU=none` is the default. It starts an enforcing maintenance guest without a Vulkan renderer or any NVIDIA driver. Its console reports `VENUS MICROVM BOOTED enforcing=1 gpu=none`.
- `VENUS_GUEST_GPU=nvidia` builds and signs the NVIDIA-supplied open kernel
  modules from the pinned source archive and uses the matching proprietary
  user-mode Vulkan driver. Venus imports its leased shared RAM via DMA-BUF
  and uses GPU caching for this coherent pool. A renderer timeline semaphore
  signals GPU completion without polling. This profile also supports
  explicit NVIDIA VRAM save and restore.
- `VENUS_GUEST_GPU=nouveau` selects the Linux Nouveau kernel driver and builds the patched Mesa 26.2.6 NVK Vulkan ICD. Install `nvidia-gpu-firmware` in the builder first. The Ada card uses NVIDIA GSP firmware from Fedora's firmware package. Apple PCIe passthrough, NVK rendering and SELinux behavior on this path are experimental. Venus imports its shared RAM leases into NVK as DMA-BUFs and uses the existing Vulkan fences to synchronize host and GPU access. [Mesa NVK documentation](https://docs.mesa3d.org/drivers/nvk.html)
- `VENUS_GUEST_GPU=amd` builds signed `amdgpu` modules and stages Mesa RADV.
- `VENUS_GUEST_GPU=intel` builds signed `xe` modules and stages Mesa ANV. The
  pinned arm64 kernel uses Xe for Intel GPUs. For devices that Xe still gates
  behind force probing, such as DG2, the launcher supplies the attached card's
  PCI device ID. Cards that require the x86-only i915 driver are outside this
  profile. [Intel Xe documentation](https://docs.kernel.org/gpu/xe/)
- `VENUS_GUEST_GPU=multi` combines NVIDIA, AMD, and Intel in one image. Each
  microVM loads only the modules and Vulkan ICD for its assigned PCI device.
  NVIDIA cards start with Nouveau/NVK. The host provisions the proprietary
  driver only when the user enables it after downloading it.
- `VENUS_GUEST_GPU=multi-open` builds RADV, ANV, and Nouveau/NVK without
  the NVIDIA proprietary installer, download manifest, or NVIDIA kernel
  module build inputs. It still includes firmware from Fedora
  `nvidia-gpu-firmware`, including signed GSP firmware needed by Ada.
- Nova is an experimental Rust GSP kernel driver under development. The guest configuration disables Nova and this project has no verified Nova/NVK or Nova passthrough path. [Linux Nova documentation](https://docs.kernel.org/gpu/nova/index.html)

For NVIDIA, obtain `NVIDIA-Linux-aarch64-620.85.02.run` directly from NVIDIA or let the build download it. Configure with these options in addition to `VENUS_BUILD_GUEST=ON`. [NVIDIA installer and license](https://download.nvidia.com/XFree86/Linux-aarch64/620.85.02/)

```sh
-DVENUS_GUEST_GPU=nvidia -DVENUS_GUEST_NVIDIA_INSTALLER=/absolute/path/NVIDIA-Linux-aarch64-620.85.02.run
```

Use `-DVENUS_GUEST_GPU=multi` with `-DVENUS_GUEST_EXTERNAL_NVIDIA=ON`
for all three vendors with an optional proprietary download. Install
`nvidia-gpu-firmware` in the builder for Nouveau. The patched NVK ICD is
built separately from the configured RADV and ANV Mesa prefix.

For NVK builds, install Fedora's `rust`, `bindgen-cli`, `cbindgen`,
`clang-devel`, `llvm-devel`, `libclc`, `python3-mako`, and
`spirv-tools-devel` and `spirv-llvm-translator-devel` packages. The build
verifies the Mesa release archive before applying the NVK patch. Set
`VENUS_GUEST_NVK_ARCHIVE` to use a local copy of that archive. The patch
uses ordinary aligned stores for CPU clears of memory that can reside in
VRAM. Its GART allocations retain Mesa's normal system-memory clears.

The DMA-BUF property query validates the external buffer and reads its
memory flags without binding it into the GPU's virtual address space.
The real allocation still binds the buffer.

To download that same installer during the build, substitute `-DVENUS_GUEST_DOWNLOAD_NVIDIA=ON` for the local installer path. Run `cmake --build` from an interactive terminal. It prints the verified NVIDIA agreement and asks for your acceptance before it downloads or stages the installer. The build records acceptance for this agreement in its output directory, so subsequent builds in that directory reuse it. Both installer inputs are checked against NVIDIA's published SHA-256. [NVIDIA's published checksum](https://download.nvidia.com/XFree86/Linux-aarch64/620.85.02/NVIDIA-Linux-aarch64-620.85.02.run.sha256sum)

## AMD and Intel userspace and firmware

Install `amd-gpu-firmware`, `intel-gpu-firmware`, and `linux-firmware-whence`
for the selected vendors. Image assembly keeps the firmware bytes supplied by
the packages and stages only GPU firmware directories and the files their
aliases require. The build records the firmware package and source RPM and
exports the license texts and WHENCE table in `guest-gpu-notices`. The host
package installs those notices next to the other third-party licenses.

Fedora's aarch64 Mesa package includes RADV but may omit ANV. Build the pinned
Mesa source in the Fedora builder and set `VENUS_GUEST_MESA_PREFIX` to the
installed `usr` directory in the staging tree.

```bash
common=(--prefix=/usr --libdir=lib64 --buildtype=release -Dplatforms=
  -Dgallium-drivers= -Dglx=disabled -Degl=disabled -Dgles1=disabled
  -Dgles2=disabled -Dopengl=false -Dvideo-codecs= -Dbuild-tests=false -Dstrip=true)
meson setup mesa-radv mesa-26.3.1 "${common[@]}" \
  -Dvulkan-drivers=amd -Damd-use-llvm=false -Dllvm=disabled
meson setup mesa-anv mesa-26.3.1 "${common[@]}" \
  -Dvulkan-drivers=intel -Dintel-rt=enabled
DESTDIR="$PWD/mesa-stage" ninja -C mesa-radv install
DESTDIR="$PWD/mesa-stage" ninja -C mesa-anv install
mkdir -p mesa-stage/usr/share/licenses
cp -a mesa-26.3.1/licenses mesa-stage/usr/share/licenses/mesa
```

Use Fedora's Mesa build dependencies for CLC and shader tools, including
`clang-devel`, `llvm-devel`, `libclc`, `spirv-tools-devel`,
`spirv-llvm-translator-devel`, and `glslang`.
The microVM carries the selected runtime libraries and their ELF dependencies.
Build RADV separately with ACO so it can omit the LLVM runtime. LLVM can
still be needed by the ANV shader tools at build time. AMD and Intel use a
read-only root disk and start without the NVIDIA VRAM scratch disk. The
renderers use the same guest memory leases, DMA mappings, and fence transport
as the NVIDIA guest.
[AMD RADV](https://docs.mesa3d.org/drivers/radv.html) ·
[Intel ANV](https://docs.mesa3d.org/drivers/anv.html)

## Memory reclamation

The ARM64 guest runs on QEMU HVF. Virtio balloon free-page reporting sends
unused ordinary RAM ranges to QEMU. The Nouveau launcher disables reporting
to avoid an HVF shutdown deadlock observed with this profile. The kernel excludes the graphics pool's
NUMA node using the Device Tree pool descriptor. On Apple Silicon, QEMU
releases the HVF backing of reported private RAM and skips ranges still mapped
by DriverKit. The guest retains its configured RAM capacity and can reuse the
reported pages.

## Managed sleep and wake

The host stops accepting new Vulkan work before the guest PM bridge asks the
renderer to drain. The bridge then calls the NVIDIA power helper or the kernel
power endpoint on the Apple DMA companion for AMD, Intel, and Nouveau. The companion
targets the assigned PCI function and keeps its driver's runtime PM reference
through the transition. AMD uses the discrete amdgpu system-sleep path. Intel
Xe prepares VRAM backups and calls its system-sleep code with GuC enabled.
Nouveau uses firmware-assisted suspend and saves stable VRAM page tables in
guest RAM with one DMA copy. Tables modified during checkpoint setup are read
through the PCIe window. The 8 GiB Nouveau guest can also use a dedicated
sparse swap disk during the checkpoint. The guest disables swap after a
successful resume. The Mac controls PCI power for all of these paths.

The host pauses the VM only after the GPU driver has suspended successfully.
On wake it verifies the retained BAR and DMA state, allows the same VM to run,
and waits for the guest driver and renderer to verify recovery before reopening
submission. VRAM preservation runs only during the transition. AMD and Intel
retain their read-only root disk and have the guest's available RAM for VRAM
preservation. An exhausted budget or failed device restore is surfaced as a
power transition failure. Physical AMD and Intel eGPU sleep/wake is pending
validation. For a hardware check, keep a Vulkan workload open with data in
device-local memory, put the Mac to sleep, wake it, and verify that the same
process continues rendering and still reads the expected data.

## Build inputs

- Linux v7.3.7 is fetched from Git at commit `c75c928bb4af01748aa107d9fb254e7ac79c49a9`. A clean Git checkout at that commit can be supplied with `VENUS_GUEST_LINUX_SOURCE`. For the kernel.org `linux-7.3.7.tar.xz`, set `VENUS_GUEST_LINUX_ARCHIVE` to the file. CMake checks the release archive's SHA-256 before extraction. virglrenderer uses the Git revision and patch specified by the top-level CMake project. Set `VENUS_GUEST_VIRGL_REPOSITORY` to a Git checkout or bundle containing that exact commit when building offline. Alternatively, supply the checksum-verified GitHub archive from that commit with `VENUS_GUEST_VIRGL_ARCHIVE`. [Linux 7.3.7 release commit](https://www.kernel.org/pub/linux/kernel/v7.x/ChangeLog-7.3.7)
- Fedora's local packages and targeted policy are build inputs. Keep the builder's RPM snapshot and a clean, unmodified Fedora targeted policy store for repeat builds. The guest records installed package NEVRAs in `builder-rpms.txt`. `VENUS_GUEST_SOURCE_DATE_EPOCH` sets the image and kernel timestamps. Repeat builds should reuse the same key, toolchain, packages, epoch and options. Two image assembly runs with the same inputs on one builder produced matching hashes. Byte-for-byte equivalence across builders has not been verified.
- `VENUS_GUEST_MODULE_KEY` can specify an unencrypted private RSA key and X.509 certificate concatenated in a PEM. With the default setting the build generates and retains a local signing key under the binary tree. Keep the PEM private and reuse it across separate build directories when you need the same module trust root. The corresponding kernel enforces module signatures. The initramfs loads the guest policy and checks enforcing mode before starting the confined renderer.
- `VENUS_GUEST_JOBS` sets kernel build parallelism. `VENUS_GUEST_VRAM_SIZE_MIB` defaults to 24576 MiB of virtual scratch capacity. The installed QCOW2 begins sparse. NVIDIA's suspend mechanism needs scratch capacity for the entire GPU VRAM allocation.
The same setting sizes Nouveau's checkpoint swap image.


## First-launch driver download

For the downloadable-driver installer, add `-DVENUS_GUEST_EXTERNAL_NVIDIA=ON`
to the NVIDIA guest configuration. The release builder uses the exact
NVIDIA runfile to check the user-space dependency list. It builds and signs
the kernel modules from the separate pinned open source archive. Set
`VENUS_GUEST_NVIDIA_OPEN_ARCHIVE` to use a local copy of that archive. The
resulting image contains the signed open
modules and the tools for unpacking an archive, along with the pinned
download manifest and agreement. Proprietary libraries and firmware are
omitted from the image.

Venus attaches the downloaded archive as a read-only VirtIO disk. Early
boot verifies its SHA-256 and stages the required files in a temporary
copy-on-write root disk. The guest then remounts that root read-only and
loads its enforcing SELinux policy. The VM uses no network adapter.

The host stores the downloaded archive and agreement receipt in
`~/Library/Application Support/Venus vGPU`. The Venus uninstaller removes
both files for the signed-in user. For distribution, follow the
[release requirements](../docs/RELEASING.md), including the exact source and
notices for the open kernel modules shipped in the guest.
