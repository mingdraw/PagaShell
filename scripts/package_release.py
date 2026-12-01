#!/usr/bin/env python3
"""Verify native desktop binaries and package one GitHub Release asset."""

import argparse
import os
import re
import shutil
import struct
import subprocess
import tarfile
import tempfile
import zipfile
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent


def check_version(tag):
    if not re.fullmatch(r'v\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?', tag):
        raise ValueError(f'Invalid release tag: {tag}')
    match = re.search(
        r'^version:\s*(\S+)',
        (ROOT / 'pubspec.yaml').read_text(encoding='utf-8'),
        re.M,
    )
    if match is None or match[1].split('+')[0] != tag[1:]:
        raise ValueError('Release tag does not match pubspec.yaml version')


def check_binary(path, platform, arch):
    with path.open('rb') as binary:
        header = binary.read(64)
        if platform == 'linux':
            expected = 62 if arch == 'amd64' else 183
            if header[:5] != b'\x7fELF\x02' or int.from_bytes(header[18:20], 'little') != expected:
                raise ValueError(f'Unexpected ELF architecture: {path}')
        elif platform == 'windows':
            if header[:2] != b'MZ':
                raise ValueError(f'Invalid PE binary: {path}')
            binary.seek(struct.unpack_from('<I', header, 60)[0])
            pe = binary.read(6)
            expected = 0x8664 if arch == 'amd64' else 0xAA64
            if pe[:4] != b'PE\0\0':
                raise ValueError(f'Invalid PE signature: {path}')
            machine = struct.unpack_from('<H', pe, 4)[0]
            if machine != expected:
                raise ValueError(
                    f'Unexpected PE architecture 0x{machine:04X}, expected 0x{expected:04X}: {path}'
                )
        else:
            expected = 'x86_64' if arch == 'amd64' else 'arm64'
            subprocess.run(['lipo', str(path), '-verify_arch', expected], check=True)


def desktop_paths(platform, arch):
    flutter_arch = 'x64' if arch == 'amd64' else 'arm64'
    if platform == 'linux':
        source = ROOT / 'build/linux' / flutter_arch / 'release/bundle'
        executable = source / 'pagashell'
        rust_library = source / 'lib/librust_lib_pagashell.so'
    elif platform == 'windows':
        source = ROOT / 'build/windows' / flutter_arch / 'runner/Release'
        executable = source / 'pagashell.exe'
        rust_library = source / 'rust_lib_pagashell.dll'
    else:
        source = ROOT / 'build/macos/Build/Products/Release/pagashell.app'
        executable = source / 'Contents/MacOS/pagashell'
        rust_library = None  # Cargokit statically links Rust into the app.
    return source, executable, rust_library


def check_virtual_adapter(source, platform, arch):
    if platform == 'macos':
        directory = source / 'Contents/Helpers'
    else:
        directory = source / 'virtual_adapter'
    name = 'pagashell-tun-helper.exe' if platform == 'windows' else 'pagashell-tun-helper'
    adapter = directory / name
    files = [adapter]
    if platform == 'windows':
        files.extend([directory / 'wintun.dll', directory / 'wintun.LICENSE.txt'])
    if os.environ.get('PAGASHELL_BUNDLE_VIRTUAL_ADAPTER') == '0':
        for file in files:
            if file.exists():
                raise ValueError(f'Unexpected virtual adapter payload: {file}')
        return
    for file in files:
        if not file.is_file():
            raise ValueError(f'Missing virtual adapter payload: {file}')
    check_binary(adapter, platform, arch)
    if platform == 'windows':
        check_binary(directory / 'wintun.dll', platform, arch)
    elif not os.access(adapter, os.X_OK):
        raise ValueError(f'Virtual adapter is not executable: {adapter}')


def package(platform, arch, version):
    check_version(version)
    source, executable, rust_library = desktop_paths(platform, arch)

    check_binary(executable, platform, arch)
    if rust_library is not None:
        check_binary(rust_library, platform, arch)
    if platform == 'windows':
        for library in source.glob('*.dll'):
            check_binary(library, platform, arch)
    check_virtual_adapter(source, platform, arch)

    output = ROOT / 'dist'
    output.mkdir(exist_ok=True)
    name = f'pagashell_{version}_{platform}_{arch}'
    with tempfile.TemporaryDirectory(prefix='pagashell-release-') as temporary:
        staging = Path(temporary) / name
        staging.mkdir()
        if platform == 'macos':
            subprocess.run(['ditto', str(source), str(staging / 'PagaShell.app')], check=True)
            (staging / 'Applications').symlink_to('/Applications')
        else:
            shutil.copytree(source, staging, dirs_exist_ok=True)
        shutil.copy2(ROOT / 'README.md', staging)
        shutil.copy2(ROOT / 'LICENSE', staging)
        if platform == 'windows':
            archive = output / f'{name}.zip'
            with zipfile.ZipFile(archive, 'w', zipfile.ZIP_DEFLATED) as zipped:
                for item in sorted(staging.rglob('*')):
                    if item.is_file():
                        zipped.write(item, item.relative_to(staging.parent))
        elif platform == 'linux':
            archive = output / f'{name}.tar.gz'
            with tarfile.open(archive, 'w:gz') as tar:
                tar.add(staging, arcname=name)
        else:
            archive = output / f'{name}.dmg'
            subprocess.run([
                'hdiutil', 'create', '-volname', f'PagaShell {version}',
                '-srcfolder', str(staging), '-ov', '-format', 'UDZO', str(archive),
            ], check=True)
    print(archive)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check-version')
    parser.add_argument('--check-virtual-adapter', action='store_true')
    parser.add_argument('--platform', choices=['linux', 'macos', 'windows'])
    parser.add_argument('--arch', choices=['amd64', 'arm64'])
    parser.add_argument('--version')
    args = parser.parse_args()
    if args.check_version:
        check_version(args.check_version)
        return
    if args.check_virtual_adapter:
        if not args.platform or not args.arch:
            parser.error('--platform and --arch are required to check the virtual adapter')
        source, _, _ = desktop_paths(args.platform, args.arch)
        check_virtual_adapter(source, args.platform, args.arch)
        return
    if not all([args.platform, args.arch, args.version]):
        parser.error('--platform, --arch and --version are required for packaging')
    package(args.platform, args.arch, args.version)


if __name__ == '__main__':
    main()
