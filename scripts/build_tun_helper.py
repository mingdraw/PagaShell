#!/usr/bin/env python3
"""Bundle PagaShell's virtual adapter component for a desktop build."""

import argparse
import hashlib
import io
import os
from pathlib import Path
import platform
import shutil
import subprocess
import tempfile
import urllib.request
import zipfile


PLATFORMS = {"Windows": "windows", "Darwin": "darwin", "Linux": "linux"}
ARCHES = {"amd64": "amd64", "x86_64": "amd64", "arm64": "arm64", "aarch64": "arm64"}
WINTUN_SHA256 = "07c256185d6ee3652e09fa55c0b673e2624b565e02c4b9091c79ca7d2f24ef51"
WINTUN_URL = "https://www.wintun.net/builds/wintun-0.14.1.zip"
MAX_WINTUN_BYTES = 2 * 1024 * 1024


def read_wintun(archive, arch):
    if archive is None:
        with urllib.request.urlopen(WINTUN_URL, timeout=30) as request:
            data = request.read(MAX_WINTUN_BYTES + 1)
    else:
        with archive.open("rb") as source:
            data = source.read(MAX_WINTUN_BYTES + 1)
    if hashlib.sha256(data).hexdigest() != WINTUN_SHA256:
        raise ValueError("expected the signed Wintun 0.14.1 ZIP")
    with zipfile.ZipFile(io.BytesIO(data)) as contents:
        return contents.read(f"wintun/bin/{arch}/wintun.dll"), contents.read("wintun/LICENSE.txt")


def bundle(target, archs, output_dir, go, driver):
    source = Path(__file__).resolve().parents[1] / "native" / "virtual_adapter"
    output_dir.mkdir(parents=True, exist_ok=True)
    filename = "pagashell-tun-helper.exe" if target == "windows" else "pagashell-tun-helper"
    with tempfile.TemporaryDirectory(prefix="pagashell-adapter-", dir=output_dir) as folder:
        stage = Path(folder)
        binaries = []
        for arch in archs:
            binary = stage / (arch + "-" + filename)
            subprocess.run(
                [go, "build", "-mod=readonly", "-trimpath", "-buildvcs=false",
                 "-o", str(binary), "."],
                cwd=source,
                env={**os.environ, "GOOS": target, "GOARCH": arch, "CGO_ENABLED": "0"},
                check=True,
            )
            binaries.append(binary)
        binary = binaries[0]
        if len(binaries) > 1:
            binary = stage / filename
            subprocess.run(["lipo", "-create", *binaries, "-output", binary], check=True)
        if driver:
            for name, data in zip(("wintun.dll", "wintun.LICENSE.txt"), driver):
                asset = stage / name
                asset.write_bytes(data)
                asset.replace(output_dir / name)
        binary.replace(output_dir / filename)
    print(output_dir / filename)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--platform", choices=PLATFORMS.values(),
                        default=PLATFORMS.get(platform.system()))
    parser.add_argument("--arch", choices=("amd64", "arm64", "x86_64"), action="append")
    parser.add_argument("--macos-archs",
                        help="Whitespace separated Xcode architectures")
    parser.add_argument("--output-dir", type=Path, required=True,
                        help="Directory containing the app executable")
    parser.add_argument("--go", default=shutil.which("go"))
    parser.add_argument("--wintun-archive", type=Path,
                        help="Use a local copy of the official Wintun ZIP")
    args = parser.parse_args()
    requested_archs = args.arch or (args.macos_archs or "").split() or [platform.machine().lower()]
    archs = list(dict.fromkeys(ARCHES.get(arch) for arch in requested_archs))
    if not args.platform or not all(archs):
        parser.error("Specify a supported desktop platform and architecture")
    if len(archs) != 1 and args.platform != "darwin":
        parser.error("Only macOS supports bundling multiple architectures")
    if not args.go:
        parser.error("Go is required to build the virtual adapter component")
    try:
        driver = read_wintun(args.wintun_archive, archs[0]) if args.platform == "windows" else None
        bundle(args.platform, archs, args.output_dir.resolve(), args.go, driver)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
