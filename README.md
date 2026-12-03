# Venus vGPU

Run macOS Vulkan applications on a Thunderbolt eGPU, the Apple GPU, or the
CPU. **Venus vGPU Settings** starts the Linux microVMs for eGPUs and lets you
choose which Vulkan device appears first to applications.

## Choose where to render

| Device | What it runs on | Needs a Venus microVM? |
| --- | --- | --- |
| **Venus eGPU** | A supported NVIDIA, AMD, or Intel Thunderbolt GPU using its Linux Vulkan driver | One per GPU |
| **KosmicKrisp** | The Apple GPU through Mesa's Metal-backed Vulkan driver | No |
| **MoltenVK** | The Apple GPU through Khronos's Vulkan portability driver | No |
| **Lavapipe** | The Mac's CPU through Mesa's software Vulkan driver | No |

KosmicKrisp and MoltenVK can both list the Apple GPU. Choose the driver you
want in Settings. MoltenVK appears in applications that opt in to Vulkan
portability enumeration. [Khronos overview](https://www.khronos.org/blog/from-portability-to-conformance-a-new-chapter-for-layered-vulkan-on-apple)

## Get started

1. Open **Venus vGPU.dmg** and run **Venus vGPU.pkg**. Open **Venus vGPU Settings**
   in Applications. The ad hoc development installer requires a Mac configured
   for local DriverKit testing with SIP disabled. The 1.1 test DMG requires
   macOS 27.2 or later because of its bundled runtime.
2. For an eGPU, activate the DriverKit extension and approve it in System
   Settings. NVIDIA cards use Mesa NVK by default. Activation does not prompt
   for an NVIDIA agreement or start a download. To opt in, click **Review
   Agreement**, accept the terms, and turn on **Use proprietary NVIDIA driver**
   after the download finishes.
3. Check **External GPUs** and click **Start Venus**. Settings starts one
   microVM per available, supported eGPU, up to four. Devices appear in Vulkan
   after their individual renderers are ready.
4. In **Default Vulkan device**, choose your preferred device or **Automatic**.
   Reopen any Vulkan application that already created an instance.

The preference moves one device to the front of the physical-device list returned by
`vkEnumeratePhysicalDevices` in the bundled Vulkan loader. All other devices stay available. An application can
still choose its own device. Identical eGPUs have distinct identities based on
their Thunderbolt PCIe paths. Settings displays each card's PCI address.
Moving an enclosure to a different port can require selecting the device
again. If the preferred device is unavailable, the loader prefers hardware
in Automatic mode.

Before unplugging an enclosure, click **Disconnect GPU** and wait for the release
confirmation. This stops the active eGPU sessions. Each session has its own
guest, memory pool, and power-management channel.

The multi-vendor guest selects one graphics stack per eGPU. The optional
NVIDIA driver download is independent of activation and NVK startup.

| Vendor | Guest Vulkan driver | Linux kernel driver |
| --- | --- | --- |
| NVIDIA | Mesa NVK by default or optional NVIDIA Vulkan | Nouveau or NVIDIA open GPU kernel modules |
| AMD | Mesa RADV | `amdgpu` |
| Intel Arc and other Xe-supported cards | Mesa ANV | `xe` |

Settings also lists Thunderbolt display controllers for which the installed
guest lacks a driver.

### MicroVM memory

Each eGPU runs in an ARM64 microVM accelerated by Hypervisor.framework.
Each guest has a 1.5 GiB shared graphics pool. NVIDIA proprietary, RADV, and
ANV guests have 1.5 GiB of ordinary RAM. The NVK guest has 6.5 GiB of
ordinary RAM for larger sleep checkpoints. Linux can report unused ordinary
pages to QEMU so it can release their HVF backing. The NVK profile disables
free-page reporting because it could stall GPU shutdown.

NVK and the optional NVIDIA driver import the shared pool through DMA-BUF.
The Mac and GPU access the same pages. The NVIDIA open kernel module enables
GPU caching for these shared RAM imports, and the renderer uses a Vulkan
timeline semaphore to signal completion without polling. On Ada, Nouveau
also caches Venus-owned coherent DMA-BUFs. NVK makes CPU writes visible to
the GPU in the same submission as the application commands, without copying
the shared buffers.

### Sleep and wake with an eGPU

Managed sleep pauses Vulkan work, asks the guest driver to preserve video
memory, and reopens the same renderer and Vulkan contexts after the Mac wakes.
NVIDIA uses its VRAM scratch disk. AMD Radeon and Intel Xe use their native
Linux suspend paths and save live allocations in guest memory during the
transition. Rendering uses the existing memory and fence transport.

Nouveau/NVK saves GPU page tables to guest RAM with a single DMA copy during
suspend. The guest reads tables changed by the copy setup through the existing
PCIe path and restores the saved state before Vulkan work resumes. A sparse
swap disk backs the checkpoint and becomes inactive after resume. On an
RTX 4000 SFF Ada, the same Toxigen process continued rendering after real
macOS sleep and wake.

AMD and Intel sleep and wake are experimental until validated on physical
eGPUs. A workload whose live allocations cannot fit in available guest memory
can fail to suspend. See [guest driver options](guest/README.md#managed-sleep-and-wake).

### Run multiple apps on one eGPU

Venus accepts Vulkan processes as resources permit. Each eGPU microVM sizes
its shared PCI aperture at startup using host memory, available backing
storage, and the guest PCI window. Each app gets its own 32 MiB address range,
and Venus initializes the renderer state when the app connects. Once the VM
runs out of ranges, new apps receive a resource error and can retry after an
app exits. Host file descriptors and the GPU driver can also limit capacity.

## Check the Vulkan device list

Use Vulkan SDK's `vulkaninfo` and point it at the installed loader. This is
also how to check the order set by **Default Vulkan device**.

```sh
unset VK_DRIVER_FILES VK_ICD_FILENAMES VK_ADD_DRIVER_FILES
DYLD_LIBRARY_PATH='/Applications/Venus vGPU Settings.app/Contents/Frameworks' \
  vulkaninfo --summary
```

For an application that uses its own Vulkan loader, add the installed ICD
directory to the application's environment. A loader that is built into an
application may restrict discovery to its own bundle.

```sh
export VK_ADD_DRIVER_FILES=/Library/Frameworks/Venus.framework/Resources/icd.d
vulkaninfo --summary
```

To diagnose the first eGPU by itself, use the manifest below. Setting
`VK_DRIVER_FILES` restricts the loader to the supplied entries, so unset it
when checking the full list. [Vulkan loader documentation](https://github.com/KhronosGroup/Vulkan-Loader/blob/main/docs/LoaderDriverInterface.md)

```sh
VK_DRIVER_FILES=/Library/Frameworks/Venus.framework/Resources/icd.d/Venus_icd.json \
  vulkaninfo --summary
```

## What gets installed

| Path | Contents |
| --- | --- |
| `/Applications/Venus vGPU Settings.app` | Settings, DriverKit, the private Vulkan loader, and the microVM launcher |
| `/Library/Frameworks/Venus.framework` | Vulkan ICD manifests and libraries, guest boot files, and the microVM image |
| `~/Library/Application Support/Venus vGPU` | Per-user Vulkan preference, runtime diagnostics, and the downloaded NVIDIA archive |

**Uninstall NVIDIA…** removes the download and its acceptance record once the
microVMs have stopped. The next start uses NVK. **Uninstall Venus…** removes
the app, framework, and
driver through the Venus uninstaller. Open **Licenses…** in Settings to read
the bundled software and firmware notices, the Fedora package inventory, and
the agreement for the optional NVIDIA download.

## Build from source

CMake fetches pinned sources and applies the [project patches](patches). Use
separate build directories for macOS and Linux arm64.

1. Build the Linux guest on Fedora arm64. Select `VENUS_GUEST_GPU=multi` for
   NVIDIA, AMD, and Intel, or use `multi-open` to omit the proprietary driver
   download option. See the [guest build profiles](guest/README.md#gpu-profiles).
   Keep the proprietary NVIDIA installer in local build storage.
2. On macOS, install Xcode, CMake 3.24+, Git, Ninja, Meson, pkg-config, and
   Python 3.10+ with Mako and PyYAML. Stage the source-built QEMU dependencies
   and the [native Vulkan ICDs](host/README.md#native-vulkan-drivers).
3. Build the DMG with the paths from those steps.

```sh
cmake -S . -B build-host -G Ninja -DVENUS_BUILD_HOST=ON \
  -DVENUS_QEMU_DEPS_PREFIX=/absolute/path/to/qemu-dependencies \
  -DVENUS_GUEST_ARTIFACTS_DIR=/absolute/path/to/guest/artifacts \
  -DVENUS_NATIVE_ICDS_DIR=/absolute/path/to/native-icd-prefix
cmake --build build-host --target venus-dmg
```

The framework and Vulkan loader can also be built with the
`venus-framework` and `venus-vulkan-loader` targets. See the
[host build and signing guide](host/README.md) for details and the
[release checklist](docs/RELEASING.md) for distribution requirements.

### Try it with a real workload

- [Cornell box](demo/README.md) compares vertex rasterization, mesh
  rasterization, and ray queries in one scene.
- [Ollama Vulkan runner](inference/README.md) runs local inference against a
  Vulkan device selected by the application.

See [source provenance](docs/PROVENANCE.md), [licensing](LICENSE.md), and
[third-party notices](NOTICE).
