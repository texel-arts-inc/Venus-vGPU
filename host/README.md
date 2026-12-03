# macOS host build

Build on Apple Silicon with Xcode and its macOS and DriverKit SDKs, CMake
3.24 or newer, Git, Ninja, Meson, pkg-config, and Python 3.10 or newer. Put
the tools and Python's Mako and PyYAML modules on the build environment's
search path. Build GLib, pixman, gettext, PCRE2, libiconv, and zlib from their upstream sources into
a common prefix. The QEMU build reads pkg-config metadata from this prefix
and uses Python’s venv and pip. Give QEMU a
build directory without spaces or colons.

From the source root, configure CMake with the Linux
[guest build output](../guest/README.md).

```sh
cmake -S . -B build-host -G Ninja \
  -DVENUS_QEMU_DEPS_PREFIX=/absolute/path/to/dependency-prefix \
  -DVENUS_GUEST_ARTIFACTS_DIR=/absolute/path/to/build-guest/guest/artifacts
cmake --build build-host --target venus-package
```

The target produces `build-host/Venus vGPU.pkg`. The package installs
`/Applications/Venus vGPU Settings.app` and `/Library/Frameworks/Venus.framework`. The
app carries a private headless arm64 QEMU runtime, `qemu-img`, and the
Darwin IVSHMEM server. The installer includes a Vulkan loader built from
pinned Khronos sources at
`/Applications/Venus vGPU Settings.app/Contents/Frameworks/libvulkan.1.dylib`.
For applications you build, add that directory to the application's runtime
search path and set `VK_DRIVER_FILES` to
`/Library/Frameworks/Venus.framework/Resources/icd.d/Venus_icd.json`.
Packaging follows the Mach-O dependency closure,
rewrites dependency paths into the app, and checks the bundled QEMU's
VFIO, DMA, IVSHMEM, and power-management interfaces. It generates
`base.dtb` for the 3 GiB guests and `base-nouveau.dtb` for the 8 GiB NVK
guest. To supply pre-generated trees, set `VENUS_BASE_DTB` and
`VENUS_NOUVEAU_BASE_DTB` to their matching topologies. Both have a 1.5 GiB
shared graphics pool. Device tree generation uses HVF with no physical device attached and exits
before booting Linux. The optional `venus-dmg` target wraps the package.

Guests with free-page reporting enabled automatically report unused RAM
to the VirtIO balloon. The arm64
HVF runtime releases the backing of those ranges and maps clean pages at the
same guest addresses. It preserves the shared graphics pool and any pages
still mapped by DriverKit for GPU DMA. A DriverKit version that confirms DMA
teardown lets QEMU reclaim those DMA pages once the guest later reports them
free. No fixed balloon target is required. Nouveau keeps the balloon device
but disables free-page reporting to avoid an HVF shutdown deadlock observed
on that profile.

Individual build targets are `venus-app` for the SwiftUI executable,
`venus-driver` for the DriverKit extension, `venus-vgpud` for the
microVM launcher, `venus-qemu` for the QEMU runtime, `venus-framework`
for the Vulkan ICD, and `venus-vulkan-loader` for the Vulkan loader and headers. QEMU and libfdt default to pinned Git source. To override QEMU’s bundled
ARM UEFI firmware, set `VENUS_EDK2_FIRMWARE_DIR` to a directory containing
`edk2-aarch64-code.fd`, `edk2-arm-vars.fd`, and `edk2-licenses.txt`.
Each flash image must be 64 MiB. The
`VENUS_QEMU_ARCHIVE` and `VENUS_DTC_ARCHIVE` cache entries accept the
hash-verified release archives. `VENUS_QEMU_PREFIX` accepts an existing
relocated 11.1.4 runtime with the matching Venus VFIO and IVSHMEM changes
for local package validation. `VENUS_BASE_DTB` accepts a device tree
generated with the same HVF, CPU and memory configuration.

## App icon

To regenerate `Venus.icns` from the selected Venus lava landscape in
`host/app/Venus.png`, run this command from the repository root on macOS.

```sh
host/scripts/generate-icon.sh
```

## Native Vulkan drivers

The packaged loader discovers `/Library/Frameworks/Venus.framework/Resources/icd.d`
in addition to the ordinary macOS Vulkan driver locations. Give a package
build `VENUS_NATIVE_ICDS_DIR` to install macOS-native drivers with the Venus ICD.
The driver staging directory has three subdirectories.

| Directory | Inputs |
| --- | --- |
| `icd.d` | Vulkan ICD JSON manifests, including the portability flag where required |
| `lib` | The arm64 Mach-O libraries named by those manifests |
| `licenses` | License texts and source/version attribution for the staged drivers |

Stage MoltenVK from its macOS source build, KosmicKrisp from a Mesa macOS
build or the Vulkan SDK, and Lavapipe from an arm64 Mesa build. The packager
rewrites the manifest library paths relative to the framework and verifies
that these libraries use only macOS system dylibs. For Lavapipe, link the
AArch64 LLVM libraries statically and add `-Dcpp_rtti=false` if LLVM was
built without RTTI. The Mesa build uses `-Dvulkan-drivers=swrast`
and `-Dplatforms=macos`. The native drivers start in the calling process
without a microVM. [Mesa build documentation](https://docs.mesa3d.org/install.html)

## Activation and signing

The default signing identity is ad hoc, for local build and package
inspection. For deployment, supply `VENUS_APP_SIGN_IDENTITY` and the
app and DriverKit provisioning profiles with
`VENUS_APP_PROVISIONING_PROFILE` and `VENUS_DRIVER_PROVISIONING_PROFILE`.
The Apple-issued entitlements and provisioning profiles must cover the
bundle IDs `com.texel-arts.venus-vgpu` and
`com.texel-arts.venus-vgpu.driver`. If your provisioned DriverKit
entitlements differ, pass the plist with `VENUS_DRIVER_ENTITLEMENTS`.
Set `VENUS_INSTALLER_SIGN_IDENTITY` to the Developer ID Installer
identity for public distribution. The `venus-dmg` target creates the
container. Follow the [release requirements](../docs/RELEASING.md#sign-and-test)
to sign, notarize, staple, and validate it.

Installer shows the signing mode available in that artifact. An ad hoc
build checks that SIP is disabled before copying any files, then signs
and verifies Venus locally with its bundled entitlements. A publisher-signed
build uses the identities and provisioning profiles supplied at build time.

After installing a provisioned build, open Venus from Applications,
activate the system extension, and use **Start Venus** with the GPU
connected. **Disconnect GPU** stops the active microVMs and checks that
DriverKit has released each GPU before you disconnect an enclosure.

To remove Venus, choose **Uninstall Venus…** in the app and approve the
macOS Installer prompt. Venus stops its microVM, requests DriverKit
deactivation, and removes its app, framework, and package receipt. If
macOS requests a reboot, finish the uninstall after restarting. The
uninstaller removes the signed-in user's downloaded NVIDIA driver and
its agreement receipt. It keeps user settings.

The NVIDIA-free maintenance guest verifies the guest boot path. To serve
Vulkan, package a guest with a compatible GPU renderer and driver.
Keep vendor driver and firmware artifacts subject to their individual
redistribution terms. The package includes project notices and license
texts for the source QEMU build's GLib, pixman, libintl, PCRE2 and libfdt
dependencies. If your development libraries introduce another private
Mach-O dependency, include its corresponding notices and source
information before distributing a binary package. See the project
[source provenance](../docs/PROVENANCE.md).
