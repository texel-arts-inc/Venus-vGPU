# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

"""Assemble, sign and package Venus vGPU Settings.app and Venus.framework."""

import argparse
import json
import os
import plistlib
import shutil
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path

from stage_qemu import APP_BUNDLE, QEMU_HELPER, command, command_output, stage_qemu


GUEST_ARTIFACTS = ("Image", "guest.initrd", "vram.qcow2", "venus-root.qcow2")


def input_file(path):
    if not path.is_file() or not path.stat().st_size:
        raise ValueError(f"Missing or empty input: {path}")
    return path


def codesign(path, identity, entitlements=None):
    args = ["/usr/bin/codesign", "--force", "--sign", identity]
    args += ["--timestamp=none"] if identity == "-" else ["--options", "runtime", "--timestamp"]
    if entitlements:
        args += ["--entitlements", entitlements]
    command(*args, path)


def verify_qemu(contents):
    helpers = contents / "Helpers"
    qemu = helpers / QEMU_HELPER
    version = command_output(qemu, "--version").splitlines()[0]
    if not version.startswith("QEMU emulator version 11.1.4"):
        raise ValueError(f"Unexpected bundled QEMU version: {version}")
    devices = command_output(qemu, "-device", "help")
    for device in ("apple-dma-pci", "ivshmem-doorbell", "vfio-apple-pci"):
        if f'name "{device}"' not in devices:
            raise ValueError(f"Bundled QEMU does not support {device}")
    vfio_properties = command_output(qemu, "-device", "vfio-apple-pci,help")
    if "venus-pm-chardev=" not in vfio_properties or "venus-pm-socket=" not in vfio_properties:
        raise ValueError("Bundled QEMU is missing the Venus VFIO power-management interface")
    command(helpers / "qemu-img", "--version")
    command(helpers / "ivshmem-server", "-h")


def create_dtb(contents, dtb, input_dtb, memory_mib):
    if input_dtb:
        shutil.copy2(input_file(input_dtb), dtb)
    else:
        command(
            contents / "Helpers" / QEMU_HELPER,
            "-L", contents / "Resources/QEMU",
            "-nodefaults", "-machine", f"virt,accel=hvf,dumpdtb={dtb}",
            "-cpu", "host", "-smp", "2", "-m", str(memory_mib),
            "-object", f"memory-backend-ram,id=ram0,size={memory_mib - 1536}M",
            "-object", "memory-backend-ram,id=pool,size=1536M",
            "-numa", "node,nodeid=0,cpus=0-1,memdev=ram0",
            "-numa", "node,nodeid=1,memdev=pool",
            "-display", "none", "-monitor", "none", "-serial", "none",
            "-kernel", dtb.parent / "Image",
        )
    with input_file(dtb).open("rb") as stream:
        if stream.read(4) != b"\xd0\x0d\xfe\xed":
            raise ValueError(f"Invalid QEMU device tree: {dtb}")


def build_uninstaller(args, output):
    scripts = Path(__file__).resolve().parent
    identifier = args.identifier + ".uninstall"
    with tempfile.TemporaryDirectory(prefix="venus-uninstall-", dir=output.parent) as temp:
        work = Path(temp)
        component = work / "RemovalPayload.pkg"
        command("/usr/bin/pkgbuild", "--nopayload", "--scripts", scripts / "uninstall",
                "--identifier", identifier, "--version", args.version, component)

        document = ET.Element("installer-gui-script", {"minSpecVersion": "2"})
        ET.SubElement(document, "title").text = "Venus vGPU Removal"
        ET.SubElement(document, "welcome", {"file": "Welcome.rtf", "mime-type": "text/rtf"})
        ET.SubElement(document, "conclusion", {"file": "Conclusion.rtf", "mime-type": "text/rtf"})
        ET.SubElement(document, "options", {"customize": "always", "hostArchitectures": "arm64"})
        ET.SubElement(document, "domains", {"enable_localSystem": "true", "enable_anywhere": "false",
                                            "enable_currentUserHome": "false"})
        outline = ET.SubElement(document, "choices-outline")
        ET.SubElement(outline, "line", {"choice": "remove"})
        choice = ET.SubElement(document, "choice", {
            "id": "remove", "title": "Remove Venus vGPU",
            "description": "Remove Venus and the signed-in user's downloaded NVIDIA driver.",
        })
        ET.SubElement(choice, "pkg-ref", {"id": identifier})
        ET.SubElement(document, "pkg-ref", {"id": identifier, "version": args.version}).text = component.name
        distribution = work / "Distribution"
        ET.ElementTree(document).write(distribution, encoding="utf-8", xml_declaration=True)
        productbuild = ["/usr/bin/productbuild", "--distribution", distribution, "--package-path", work,
                        "--resources", scripts / "uninstall-ui"]
        if args.installer_identity:
            productbuild += ["--sign", args.installer_identity]
        command(*productbuild, output)


def stage_icds(framework, args, licenses):
    version = framework / "Versions/A"
    manifests = version / "Resources/icd.d"
    libraries = version / "Frameworks"
    libraries.mkdir()
    venus_manifest = json.loads((manifests / "Venus_icd.json").read_text())

    for slot in range(1, 4):
        name = f"libVenus{slot}.dylib"
        image = libraries / name
        shutil.copy2(version / "Venus", image)
        codesign(image, args.identity)
        venus_manifest["ICD"]["library_path"] = f"../../Frameworks/{name}"
        (manifests / f"Venus{slot}_icd.json").write_text(json.dumps(venus_manifest, indent=2) + "\n")

    if args.native_icds:
        inputs = sorted((args.native_icds / "icd.d").glob("*.json"))
        if not inputs:
            raise ValueError(f"No native ICD manifests under {args.native_icds / 'icd.d'}")
        for path in inputs:
            if (manifests / path.name).exists():
                raise ValueError(f"Native ICD manifest conflicts with Venus: {path.name}")
            manifest = json.loads(path.read_text())
            name = Path(manifest["ICD"]["library_path"]).name
            image = libraries / name
            if image.exists():
                raise ValueError(f"Duplicate native ICD library: {name}")
            shutil.copy2(input_file(args.native_icds / "lib" / name).resolve(), image)
            for dependency in command_output("/usr/bin/otool", "-arch", "arm64", "-L", image).splitlines()[2:]:
                if not dependency.strip().startswith(("/usr/lib/", "/System/Library/")):
                    raise ValueError(f"{name} has an external dependency: {dependency.strip()}")
            codesign(image, args.identity)
            manifest["ICD"]["library_path"] = f"../../Frameworks/{name}"
            (manifests / path.name).write_text(json.dumps(manifest, indent=2) + "\n")
        shutil.copytree(args.native_icds / "licenses", licenses / "Native-Vulkan")


def build(args, root, guest_inputs, vendors):
    contents = root / APP_BUNDLE / "Contents"
    helpers = contents / "Helpers"
    macos = contents / "MacOS"
    extensions = contents / "Library/SystemExtensions"
    for directory in (helpers, macos, extensions):
        directory.mkdir(parents=True)
    shutil.copy2(args.app, macos / "Venus")
    shutil.copy2(args.app_info, contents / "Info.plist")
    shutil.copy2(args.launcher, helpers / "venus-vgpud")
    driver = extensions / args.driver.name
    shutil.copytree(args.driver, driver, symlinks=True)
    if args.app_profile:
        shutil.copy2(input_file(args.app_profile), contents / "embedded.provisionprofile")
    if args.driver_profile:
        shutil.copy2(input_file(args.driver_profile), driver / "embedded.provisionprofile")

    stage_qemu(contents, prefix=args.qemu_prefix, source=args.qemu_source, build=args.qemu_build,
               dependency_prefix=args.qemu_deps_prefix,
               firmware=args.edk2_firmware)
    icon = Path(__file__).resolve().parents[1] / "app/Venus.icns"
    shutil.copy2(input_file(icon), contents / "Resources/Venus.icns")
    build_uninstaller(args, contents / "Resources/Uninstall Venus.pkg")
    license_dir = contents / "Resources/OpenSourceLicenses"
    project = Path(__file__).resolve().parents[2]
    shutil.copy2(project / "NOTICE", license_dir)
    shutil.copy2(project / "LICENSE.md", license_dir)
    shutil.copytree(project / "LICENSES", license_dir / "LICENSES")
    (license_dir / "docs").mkdir(exist_ok=True)
    shutil.copy2(project / "docs/PROVENANCE.md", license_dir / "docs")
    (license_dir / "host/qemu").mkdir(parents=True, exist_ok=True)
    shutil.copy2(project / "host/qemu/sources.json", license_dir / "host/qemu")
    if args.mesa_licenses:
        shutil.copytree(args.mesa_licenses, license_dir / "Mesa")

    loader = contents / "Frameworks/libvulkan.1.dylib"
    shutil.copy2(input_file(args.loader_dir / "libvulkan.1.dylib"), loader)
    for dependency in command_output("/usr/bin/otool", "-L", loader).splitlines()[2:]:
        if not dependency.strip().startswith(("/usr/lib/", "/System/Library/")):
            raise ValueError(f"Vulkan loader has an external dependency: {dependency.strip()}")
    guest_notices = args.guest / "guest-gpu-notices"
    if guest_notices.exists():
        shutil.copytree(guest_notices, license_dir / "Guest-GPU")
    fedora_notices = args.guest / "guest-fedora-notices"
    shutil.copytree(fedora_notices, license_dir / "Guest-Fedora")
    agreement = args.guest / "nvidia-driver-license.txt"
    if agreement.is_file():
        nvidia_notices = license_dir / "NVIDIA"
        nvidia_notices.mkdir()
        shutil.copy2(agreement, nvidia_notices / "Driver License Agreement.txt")
    firmware_notice = contents / "Resources/QEMU/edk2-licenses.txt"
    if firmware_notice.is_file():
        shutil.copy2(firmware_notice, license_dir / "EDK2 License Notices.txt")
    loader_notices = license_dir / "Vulkan-Loader"
    shutil.copytree(args.loader_source / "LICENSES", loader_notices)
    shutil.copy2(args.loader_source / "LICENSE.txt", loader_notices)

    for image in (contents / "Frameworks").iterdir():
        codesign(image, args.identity)
    for helper in helpers.iterdir():
        entitlements = Path(__file__).resolve().parents[1] / "qemu/Entitlements.plist"
        codesign(helper, args.identity, entitlements if helper.name == QEMU_HELPER else None)
    verify_qemu(contents)
    device_probe = helpers / "venus-vulkan-devices"
    shutil.copy2(input_file(args.device_probe), device_probe)
    codesign(device_probe, args.identity)

    framework = root / "Library/Frameworks/Venus.framework"
    shutil.copytree(args.framework, framework, symlinks=True)
    guest_resources = framework / "Versions/A/Resources/MicroVM"
    guest_resources.mkdir()
    for source in guest_inputs:
        shutil.copy2(source, guest_resources / source.name)
    create_dtb(contents, guest_resources / "base.dtb", args.base_dtb, 3072)
    if "nouveau" in vendors:
        create_dtb(contents, guest_resources / "base-nouveau.dtb", args.nouveau_base_dtb, 8192)
    stage_icds(framework, args, license_dir)

    codesign(framework, args.identity)
    codesign(driver, args.identity, args.driver_entitlements)
    app = contents.parent
    codesign(app, args.identity, args.app_entitlements)
    command("/usr/bin/codesign", "--verify", "--strict", "--deep", app)
    command("/usr/bin/codesign", "--verify", "--strict", framework)


def package(args):
    if not args.guest:
        raise ValueError("Set VENUS_GUEST_ARTIFACTS_DIR to the Linux guest build's guest/artifacts directory")
    guest_inputs = [input_file(args.guest / filename) for filename in GUEST_ARTIFACTS]
    input_file(args.guest / "guest-fedora-notices/Components.tsv")
    vendors = set()
    profiles = args.guest / "gpu-profiles"
    if profiles.exists():
        guest_inputs.append(input_file(profiles))
        vendors = set(profiles.read_text().split())
        notices = args.guest / "guest-gpu-notices"
        if vendors & {"amd", "intel", "nouveau"}:
            input_file(notices / "linux-firmware-whence/WHENCE")
            input_file(notices / "linux-firmware-whence/LICENSE")
        if vendors & {"amd", "intel"} and not (notices / "Mesa").is_dir():
            raise ValueError("Missing guest RADV and ANV license notices")
        if "nouveau" in vendors:
            guest_inputs.append(input_file(args.guest / "nouveau-swap.qcow2"))
            if not (notices / "NVK").is_dir():
                raise ValueError("Missing patched guest NVK license notices")
            input_file(notices / "nvidia-gpu-firmware/LICENCE.nvidia")
        if "amd" in vendors:
            input_file(notices / "amd-gpu-firmware/LICENSE.amdgpu")
        if "intel" in vendors:
            input_file(notices / "intel-gpu-firmware/LICENSE.xe")
            input_file(notices / "intel-gpu-firmware/LICENSE.i915")
    manifest = args.guest / "nvidia-driver.json"
    if manifest.exists():
        guest_inputs.extend((input_file(manifest), input_file(args.guest / "nvidia-driver-license.txt")))
    output = args.output.resolve()
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="venus-package-", dir=output.parent) as temp:
        work = Path(temp)
        root = work / "root"
        build(args, root, guest_inputs, vendors)
        components = work / "components.plist"
        with components.open("wb") as stream:
            plistlib.dump([
                {
                    "BundleHasStrictIdentifier": True,
                    "BundleIsRelocatable": False,
                    "BundleIsVersionChecked": False,
                    "BundleOverwriteAction": "upgrade",
                    "RootRelativeBundlePath": bundle,
                }
                for bundle in (str(APP_BUNDLE), "Library/Frameworks/Venus.framework")
            ], stream)
        component = work / "VenusPayload.pkg"
        staged = work / "Venus.pkg"
        local_signing = args.identity == "-"
        pkgbuild = [
            "/usr/bin/pkgbuild", "--root", root, "--component-plist", components,
            "--identifier", args.identifier, "--version", args.version, "--install-location", "/",
        ]
        scripts = work / "install-scripts"
        shutil.copytree(Path(__file__).resolve().parent / "install", scripts)
        if local_signing:
            (scripts / "ad-hoc-signing").touch()
        command(*pkgbuild, "--scripts", scripts, component)
        distribution = work / "Distribution"
        document = ET.Element("installer-gui-script", {"minSpecVersion": "2"})
        ET.SubElement(document, "title").text = "Venus vGPU"
        ET.SubElement(document, "options", {"customize": "always", "hostArchitectures": "arm64"})
        ET.SubElement(document, "domains", {"enable_localSystem": "true", "enable_anywhere": "false",
                                            "enable_currentUserHome": "false"})
        outline = ET.SubElement(document, "choices-outline")
        ET.SubElement(outline, "line", {"choice": "signing"})
        title = "Ad hoc signing (requires SIP disabled)" if local_signing else "Use the publisher signature"
        description = (
            "Sign Venus locally with the bundled entitlements. The installer checks SIP before copying files."
            if local_signing else
            "Install Venus with its existing publisher signature and embedded provisioning profiles."
        )
        choice = ET.SubElement(document, "choice", {"id": "signing", "title": title,
                               "description": description, "start_selected": "true"})
        ET.SubElement(choice, "pkg-ref", {"id": args.identifier})
        ET.SubElement(document, "pkg-ref", {"id": args.identifier, "version": args.version}).text = component.name
        app_reference = ET.SubElement(document, "pkg-ref", {"id": args.identifier})
        must_close = ET.SubElement(app_reference, "must-close")
        ET.SubElement(must_close, "app", {"id": args.identifier})
        ET.ElementTree(document).write(distribution, encoding="utf-8", xml_declaration=True)
        productbuild = ["/usr/bin/productbuild", "--distribution", distribution, "--package-path", work]
        if args.installer_identity:
            productbuild += ["--sign", args.installer_identity]
        command(*productbuild, staged)
        os.replace(staged, output)
    print(f"Created {output}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for option in ("output", "app", "app-info", "app-entitlements", "driver",
                   "driver-entitlements", "launcher", "framework", "loader-dir", "loader-source", "device-probe"):
        parser.add_argument(f"--{option}", type=Path, required=True)
    for option in ("guest", "base-dtb", "nouveau-base-dtb", "edk2-firmware", "app-profile", "driver-profile", "qemu-prefix",
                   "qemu-source", "qemu-build", "qemu-deps-prefix", "mesa-licenses", "native-icds"):
        parser.add_argument(f"--{option}", type=lambda value: Path(value) if value else None)
    for option in ("identity", "installer-identity", "identifier", "version"):
        parser.add_argument(f"--{option}", required=True)
    args = parser.parse_args()
    if not args.qemu_prefix and not (args.qemu_source and args.qemu_build and args.qemu_deps_prefix):
        parser.error("provide either a runtime prefix or the QEMU source, build, and dependency prefix directories")
    package(args)


if __name__ == "__main__":
    main()
