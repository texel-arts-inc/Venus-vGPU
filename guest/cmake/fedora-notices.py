#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

"""Collect RPM source and license records for files staged from Fedora."""

import re
import shutil
import subprocess
import sys
from pathlib import Path

FIELDS = r"%{NAME}\t%{SOURCERPM}\t%{LICENSE}\n"
PACKAGE_SOURCE = r"%{NAME}\t%{SOURCERPM}\n"
NOTICE_NAME = re.compile(r"^(COPYING|LICENSE|LICENCE|COPYRIGHT)([._-].*)?$", re.I)


def rpm(*args):
    return subprocess.check_output(["rpm", *args], text=True).splitlines()


def stage():
    entries, supplemental, output = map(Path, sys.argv[1:4])
    sources = set()
    inventory = set()
    for line in entries.read_text().splitlines():
        target, source = line.split("\t", 1)
        if source.startswith("rpm:"):
            records = rpm("-q", "--qf", FIELDS, source[4:])
        else:
            path = Path(source).resolve(strict=True)
            if not path.is_relative_to("/usr"):
                continue
            records = rpm("-qf", "--qf", FIELDS, str(path))
        for record in records:
            _, source_rpm, _ = record.split("\t", 2)
            sources.add(source_rpm)
            inventory.add(f"{target}\t{record}")

    output.mkdir(parents=True, exist_ok=True)
    header = "Image path\tRPM\tSource RPM\tLicense identifier"
    (output / "Components.tsv").write_text("\n".join([header, *sorted(inventory)]) + "\n")
    for record in sorted(set(rpm("-qa", "--qf", PACKAGE_SOURCE))):
        package, source_rpm = record.split("\t")
        if source_rpm not in sources:
            continue
        names = set(rpm("-q", "--licensefiles", package))
        names.update(name for name in rpm("-qd", package) if NOTICE_NAME.fullmatch(Path(name).name))
        for name in sorted(names):
            license_file = Path(name)
            if not license_file.is_file():
                continue
            target = output / source_rpm / license_file.relative_to("/")
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(license_file, target)

    for source_rpm in sorted(sources):
        extra = supplemental / source_rpm
        if extra.is_dir():
            shutil.copytree(extra, output / source_rpm / "Upstream", dirs_exist_ok=True)
        if not (output / source_rpm).is_dir():
            raise ValueError(f"No copyright or license notices found for {source_rpm}")


if __name__ == "__main__":
    stage()
