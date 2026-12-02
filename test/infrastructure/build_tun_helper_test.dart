import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../scripts/build_tun_helper.dart' as helper;

Uint8List _buildTestZip(Map<String, ({Uint8List data, bool deflate})> entries) {
  final output = BytesBuilder(copy: false);
  final centralDirectory = BytesBuilder(copy: false);

  for (final entry in entries.entries) {
    final nameBytes = utf8.encode(entry.key);
    final raw = entry.value.data;
    final deflate = entry.value.deflate;
    final payload = deflate
        ? Uint8List.fromList(ZLibEncoder(raw: true).convert(raw))
        : raw;
    final method = deflate ? 8 : 0;
    final localOffset = output.length;

    final localHeader = ByteData(30)
      ..setUint32(0, 0x04034b50, Endian.little)
      ..setUint16(4, 20, Endian.little)
      ..setUint16(8, method, Endian.little)
      ..setUint32(18, payload.length, Endian.little)
      ..setUint32(22, raw.length, Endian.little)
      ..setUint16(26, nameBytes.length, Endian.little);
    output
      ..add(localHeader.buffer.asUint8List())
      ..add(nameBytes)
      ..add(payload);

    final cdHeader = ByteData(46)
      ..setUint32(0, 0x02014b50, Endian.little)
      ..setUint16(4, 20, Endian.little)
      ..setUint16(6, 20, Endian.little)
      ..setUint16(10, method, Endian.little)
      ..setUint32(20, payload.length, Endian.little)
      ..setUint32(24, raw.length, Endian.little)
      ..setUint16(28, nameBytes.length, Endian.little)
      ..setUint32(42, localOffset, Endian.little);
    centralDirectory
      ..add(cdHeader.buffer.asUint8List())
      ..add(nameBytes);
  }

  final cdOffset = output.length;
  final cdBytes = centralDirectory.takeBytes();
  output.add(cdBytes);

  final eocd = ByteData(22)
    ..setUint32(0, 0x06054b50, Endian.little)
    ..setUint16(8, entries.length, Endian.little)
    ..setUint16(10, entries.length, Endian.little)
    ..setUint32(12, cdBytes.length, Endian.little)
    ..setUint32(16, cdOffset, Endian.little);
  output.add(eocd.buffer.asUint8List());
  return output.takeBytes();
}

void main() {
  test('sha256Hex matches package:crypto across standard vectors', () {
    for (final sample in [
      '',
      'abc',
      'abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq',
      List.filled(2048, 'PagaShell').join(),
    ]) {
      final bytes = Uint8List.fromList(utf8.encode(sample));
      expect(helper.sha256Hex(bytes), sha256.convert(bytes).toString());
    }
  });

  test('extractZipEntries reads stored and deflated entries', () {
    final dllBytes = Uint8List.fromList(List.generate(256, (i) => i));
    final licenseBytes = Uint8List.fromList(
      utf8.encode('Wintun License Text ' * 32),
    );
    final zip = _buildTestZip({
      'wintun/bin/amd64/wintun.dll': (data: dllBytes, deflate: true),
      'wintun/LICENSE.txt': (data: licenseBytes, deflate: false),
      'wintun/README.md': (
        data: Uint8List.fromList(utf8.encode('ignored')),
        deflate: true,
      ),
    });

    final extracted = helper.extractZipEntries(zip, {
      'wintun/bin/amd64/wintun.dll',
      'wintun/LICENSE.txt',
    });
    expect(extracted['wintun/bin/amd64/wintun.dll'], dllBytes);
    expect(extracted['wintun/LICENSE.txt'], licenseBytes);
    expect(extracted.containsKey('wintun/README.md'), isFalse);
  });

  test('extractZipEntries rejects non-ZIP input', () {
    expect(
      () => helper.extractZipEntries(
        Uint8List.fromList(utf8.encode('not a zip')),
        {'wintun/LICENSE.txt'},
      ),
      throwsFormatException,
    );
  });

  group('cargoBuildEnvironment', () {
    test('adds static CRT flag only for Windows targets', () {
      final winAmd64 = helper.cargoBuildEnvironment(
        const {'PATH': '/usr/bin'},
        cargo: '/Users/dev/.cargo/bin/cargo',
        platform: 'windows',
        arch: 'amd64',
        pathSeparator: ':',
      );
      expect(
        winAmd64['CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_RUSTFLAGS'],
        '-C target-feature=+crt-static',
      );
      expect(winAmd64['PATH'], '/Users/dev/.cargo/bin:/usr/bin');

      final winArm64 = helper.cargoBuildEnvironment(
        const {'PATH': '/usr/bin'},
        cargo: 'cargo',
        platform: 'windows',
        arch: 'arm64',
        pathSeparator: ':',
      );
      expect(
        winArm64['CARGO_TARGET_AARCH64_PC_WINDOWS_MSVC_RUSTFLAGS'],
        '-C target-feature=+crt-static',
      );
      expect(winArm64['PATH'], '/usr/bin');

      final macArm64 = helper.cargoBuildEnvironment(
        const {'PATH': '/usr/bin'},
        cargo: '/Users/dev/.cargo/bin/cargo',
        platform: 'darwin',
        arch: 'arm64',
        pathSeparator: ':',
      );
      expect(macArm64.keys.where((key) => key.contains('RUSTFLAGS')), isEmpty);

      final linuxAmd64 = helper.cargoBuildEnvironment(
        const {'PATH': '/usr/bin'},
        cargo: '/Users/dev/.cargo/bin/cargo',
        platform: 'linux',
        arch: 'amd64',
        pathSeparator: ':',
      );
      expect(
        linuxAmd64.keys.where((key) => key.contains('RUSTFLAGS')),
        isEmpty,
      );
    });

    test('preserves and deduplicates existing RUSTFLAGS and PATH entries', () {
      final withRustflags = helper.cargoBuildEnvironment(
        const {
          'PATH': '/Users/dev/.cargo/bin:/usr/bin',
          'RUSTFLAGS': '-C opt-level=3',
        },
        cargo: '/Users/dev/.cargo/bin/cargo',
        platform: 'windows',
        arch: 'amd64',
        pathSeparator: ':',
      );
      expect(
        withRustflags['RUSTFLAGS'],
        '-C opt-level=3 -C target-feature=+crt-static',
      );
      expect(withRustflags['PATH'], '/Users/dev/.cargo/bin:/usr/bin');
      expect(
        withRustflags.containsKey(
          'CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_RUSTFLAGS',
        ),
        isFalse,
      );

      final withEncoded = helper.cargoBuildEnvironment(
        const {'CARGO_ENCODED_RUSTFLAGS': '-C\x1fopt-level=3'},
        cargo: 'cargo',
        platform: 'windows',
        arch: 'amd64',
        pathSeparator: ':',
      );
      expect(
        withEncoded['CARGO_ENCODED_RUSTFLAGS'],
        '-C\x1fopt-level=3\x1f-C\x1ftarget-feature=+crt-static',
      );

      final alreadyStatic = helper.cargoBuildEnvironment(
        const {
          'CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_RUSTFLAGS':
              '-C target-feature=+crt-static',
        },
        cargo: 'cargo',
        platform: 'windows',
        arch: 'amd64',
        pathSeparator: ':',
      );
      expect(
        alreadyStatic['CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_RUSTFLAGS'],
        '-C target-feature=+crt-static',
      );
    });
  });
}
