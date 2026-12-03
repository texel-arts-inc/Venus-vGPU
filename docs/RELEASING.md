# Preparing a public release

Build from the intended release commit. Keep the macOS and Fedora aarch64
build outputs separate and record the inputs used for the final DMG. Keep
local signing keys, raw vendor downloads, and provisioned guest disks out
of release assets.

## Rights and payload review

1. Resolve the ownership and license grants in [source provenance](PROVENANCE.md),
   including any historical unmarked files and third-party artwork.
   Preserve upstream copyright and license notices.
2. Expand the actual package and inventory both the host and guest payloads.
   Include files inside the initramfs and guest disk, Mach-O dependencies,
   EDK2 and option ROMs, and Fedora files copied into the guest. Record each
   component's source revision or source RPM, license, and applicable notices.
   Use `builder-rpms.txt` to identify builder versions and map shipped files to
   their source RPMs. Use Venus branding for the modified guest.
   [Fedora trademark guidelines](https://docs.fedoraproject.org/en-US/legal/trademarks/)
3. Include the applicable license texts and notices in the package and verify
   them against that inventory. Verify the native ICD revisions and check
   notices for their statically linked code, including LLVM and SPIR-V tools. Confirm the redistribution terms for every
   included firmware image, including overrides and option ROMs.

### Mac App Store evaluation

Build the guest with `VENUS_GUEST_GPU=multi-open` to omit proprietary
driver provisioning. This addresses the optional download path only. Review
the app sandbox, DriverKit entitlements, framework installation layout, and
firmware redistribution before submission. The direct-download build can
continue to offer the optional NVIDIA driver.
[App Review Guidelines 2.4.5 and 2.5.2](https://developer.apple.com/app-store/review/guidelines/)

### NVIDIA review

For a first-launch download build, set `VENUS_GUEST_EXTERNAL_NVIDIA=ON`
and pass its artifact directory to the host packaging build. Confirm that
the final guest contains only empty placeholders for NVIDIA's proprietary
user-space libraries and firmware, and that the vendor runfile is absent.
The package carries the pinned manifest and agreement. Venus displays
the agreement before downloading the archive directly from NVIDIA.

Review the exact pinned NVIDIA agreement for the intended Apple Silicon
host and NVIDIA GPU configuration, including the platform-use and firmware
restrictions in §2.1. The conditional redistribution grant in §1.1(d)
addresses distribution of eligible unchanged binaries and requires
providing the agreement to recipients. The first-launch workflow keeps
these binaries out of the public package; acceptance of the agreement is
part of the user download flow.
[NVIDIA arm64 agreement](https://download.nvidia.com/XFree86/Linux-aarch64/620.85.02/license.txt)

The signed open NVIDIA kernel modules are part of the distributed disk.
Verify the matching source release and notices for the exact linked
objects, including the inputs delivered as `.o_binary` files in the runfile.
Use the preferred source for modification, with the build instructions
and inputs needed to reproduce the modules.
[NVIDIA Open GPU Kernel Modules license for 620.85.02](../LICENSES/NVIDIA-open-gpu-kernel-modules-COPYING.txt)

## Corresponding source

Publish an exact corresponding-source download alongside the DMG. Include
the source for the bundled GPL components and the applicable LGPL source
and relinking materials. Reconcile the archive against the actual package
inventory. Include the applied patches, generated kernel configuration,
build and installation scripts, and exact source packages for shipped
guest binaries and libraries. Record matching source and build inputs for
firmware. A project checkout and a builder RPM list alone are insufficient
to reproduce the distributed binaries.
[GPLv2 §3](https://www.gnu.org/licenses/old-licenses/gpl-2.0.en.html)

## Sign and test

Use the [host build instructions](../host/README.md#activation-and-signing)
to sign the app, nested code, and DriverKit extension with the approved
Developer ID Application identity and provisioning profiles. Sign the
installer and embedded removal package with Developer ID Installer.
Sign the outer DMG, submit it for notarization, staple the ticket, and
validate it. Verify the package signature and Gatekeeper assessment of the
stapled DMG. An ad hoc build is intended for a development Mac configured
for local system-extension testing.
[Apple distribution packaging](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution)
[Apple system extension testing](https://developer.apple.com/documentation/systemextensions/debugging-and-testing-system-extensions)

Install the exact distribution DMG on an Apple Silicon Mac with normal
system validation. Verify driver activation, the agreement and download
flow, rendering, GPU release, and uninstall. With NVK selected, measure a Vulkan workload before and
after real macOS sleep. Confirm that the original process keeps rendering,
that frame pacing recovers, and that the GPU releases after a normal stop.
Run `vulkaninfo --summary` with the
bundled loader. Check native enumeration without an eGPU, two connected
eGPUs, and the Settings preference with all devices still visible. Confirm
that uninstall removes the signed-in user's NVIDIA archive and acceptance
receipt.

Publish the verified DMG, corresponding source, and SHA-256 checksums
under the tag for the source commit used to build them.
