import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

const _wintunSha256 =
    '07c256185d6ee3652e09fa55c0b673e2624b565e02c4b9091c79ca7d2f24ef51';
const _wintunUrl = 'https://www.wintun.net/builds/wintun-0.14.1.zip';
const _maxWintunBytes = 2 * 1024 * 1024;

const _supportedPlatforms = {'windows', 'darwin', 'linux'};
const _archMap = {
  'amd64': 'amd64',
  'x86_64': 'amd64',
  'x64': 'amd64',
  'arm64': 'arm64',
  'aarch64': 'arm64',
};

Future<void> main(List<String> arguments) async {
  try {
    final options = _Options.parse(arguments);
    final driver = options.platform == 'windows'
        ? await readWintunArchive(options.wintunArchive, options.archs.first)
        : null;
    final output = await _bundle(options, driver);
    stdout.writeln(output);
  } on _UsageException catch (error) {
    stderr.writeln('error: ${error.message}');
    exitCode = 2;
  } on Object catch (error) {
    stderr.writeln('error: $error');
    exitCode = 1;
  }
}

class _UsageException implements Exception {
  const _UsageException(this.message);
  final String message;
}

class _Options {
  const _Options({
    required this.platform,
    required this.archs,
    required this.outputDir,
    required this.cargo,
    required this.wintunArchive,
  });

  final String platform;
  final List<String> archs;
  final Directory outputDir;
  final String cargo;
  final File? wintunArchive;

  static _Options parse(List<String> arguments) {
    String? targetPlatform;
    final explicitArches = <String>[];
    String? macosArches;
    String? outputDir;
    String? cargo;
    String? wintunArchive;

    for (var i = 0; i < arguments.length; i++) {
      final arg = arguments[i];
      String nextValue(String flag) {
        if (i + 1 >= arguments.length) {
          throw _UsageException('Missing value for $flag');
        }
        return arguments[++i];
      }

      switch (arg) {
        case '--platform':
          targetPlatform = nextValue(arg);
        case '--arch':
          explicitArches.add(nextValue(arg));
        case '--macos-archs':
          macosArches = nextValue(arg);
        case '--output-dir':
          outputDir = nextValue(arg);
        case '--cargo':
          cargo = nextValue(arg);
        case '--wintun-archive':
          wintunArchive = nextValue(arg);
        case '--help' || '-h':
          stdout.writeln(
            'Usage: dart scripts/build_tun_helper.dart '
            '--output-dir <dir> [--platform windows|darwin|linux] '
            '[--arch amd64|arm64] [--macos-archs "<archs>"] '
            '[--cargo <path>] [--wintun-archive <zip>]',
          );
          exit(0);
        default:
          throw _UsageException('Unknown argument: $arg');
      }
    }

    final resolvedPlatform = targetPlatform ?? _hostPlatform();
    if (resolvedPlatform == null ||
        !_supportedPlatforms.contains(resolvedPlatform)) {
      throw const _UsageException(
        'Specify a supported desktop platform (windows, darwin, linux)',
      );
    }
    if (outputDir == null || outputDir.isEmpty) {
      throw const _UsageException('--output-dir is required');
    }

    final requestedArches = explicitArches.isNotEmpty
        ? explicitArches
        : (macosArches != null && macosArches.trim().isNotEmpty
              ? macosArches.trim().split(RegExp(r'\s+'))
              : [_hostArch()]);

    final normalizedArches = <String>[];
    for (final raw in requestedArches) {
      final mapped = _archMap[raw.toLowerCase()];
      if (mapped == null) {
        throw _UsageException('Unsupported architecture: $raw');
      }
      if (!normalizedArches.contains(mapped)) {
        normalizedArches.add(mapped);
      }
    }
    if (normalizedArches.isEmpty) {
      throw const _UsageException('Specify at least one target architecture');
    }
    if (normalizedArches.length != 1 && resolvedPlatform != 'darwin') {
      throw const _UsageException(
        'Only macOS supports bundling multiple architectures',
      );
    }

    final resolvedCargo = _resolveCargo(cargo);
    if (resolvedCargo == null) {
      throw const _UsageException(
        'Cargo (Rust toolchain) is required to build the virtual adapter component',
      );
    }

    return _Options(
      platform: resolvedPlatform,
      archs: normalizedArches,
      outputDir: Directory(outputDir).absolute,
      cargo: resolvedCargo,
      wintunArchive: wintunArchive == null ? null : File(wintunArchive),
    );
  }
}

String _joinPath(List<String> parts) {
  final sep = Platform.pathSeparator;
  final buffer = StringBuffer();
  for (final part in parts) {
    if (part.isEmpty) continue;
    if (buffer.isEmpty) {
      buffer.write(part);
    } else {
      final current = buffer.toString();
      final hasTrailing = current.endsWith('/') || current.endsWith(r'\');
      final trimmed = part.startsWith('/') || part.startsWith(r'\')
          ? part.substring(1)
          : part;
      if (!hasTrailing) buffer.write(sep);
      buffer.write(trimmed);
    }
  }
  return buffer.toString();
}

String? _hostPlatform() {
  if (Platform.isWindows) return 'windows';
  if (Platform.isMacOS) return 'darwin';
  if (Platform.isLinux) return 'linux';
  return null;
}

String _hostArch() {
  final version = Platform.version.toLowerCase();
  if (version.contains('arm64') || version.contains('aarch64')) {
    return 'arm64';
  }
  if (version.contains('x64') ||
      version.contains('x86_64') ||
      version.contains('amd64')) {
    return 'amd64';
  }
  final procArch = (Platform.environment['PROCESSOR_ARCHITECTURE'] ?? '')
      .toLowerCase();
  if (procArch.contains('arm64')) return 'arm64';
  return 'amd64';
}

String? _resolveCargo(String? explicit) {
  if (explicit != null && explicit.isNotEmpty) {
    return explicit;
  }
  final envCargo = Platform.environment['CARGO'];
  if (envCargo != null && envCargo.isNotEmpty && File(envCargo).existsSync()) {
    return envCargo;
  }
  final exeName = Platform.isWindows ? 'cargo.exe' : 'cargo';
  final cargoHome = Platform.environment['CARGO_HOME'];
  if (cargoHome != null && cargoHome.isNotEmpty) {
    final candidate = _joinPath([cargoHome, 'bin', exeName]);
    if (File(candidate).existsSync()) {
      return candidate;
    }
  }
  final home =
      Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
  if (home != null && home.isNotEmpty) {
    final rustupCargo = _joinPath([home, '.cargo', 'bin', exeName]);
    if (File(rustupCargo).existsSync()) {
      return rustupCargo;
    }
  }
  final pathVar = Platform.environment['PATH'] ?? '';
  final separator = Platform.isWindows ? ';' : ':';
  for (final dir in pathVar.split(separator)) {
    if (dir.isEmpty) continue;
    final candidate = _joinPath([dir, exeName]);
    if (File(candidate).existsSync()) {
      return candidate;
    }
  }
  return null;
}

String _rustTriple(String targetPlatform, String arch) =>
    switch ((targetPlatform, arch)) {
      ('darwin', 'amd64') => 'x86_64-apple-darwin',
      ('darwin', 'arm64') => 'aarch64-apple-darwin',
      ('linux', 'amd64') => 'x86_64-unknown-linux-gnu',
      ('linux', 'arm64') => 'aarch64-unknown-linux-gnu',
      ('windows', 'amd64') => 'x86_64-pc-windows-msvc',
      ('windows', 'arm64') => 'aarch64-pc-windows-msvc',
      _ => throw _UsageException(
        'Unsupported target combination: $targetPlatform/$arch',
      ),
    };

Future<({Uint8List dll, Uint8List license})> readWintunArchive(
  File? archive,
  String arch,
) async {
  final Uint8List data;
  if (archive != null) {
    final length = await archive.length();
    if (length > _maxWintunBytes) {
      throw const FormatException('Wintun archive exceeds maximum size');
    }
    data = await archive.readAsBytes();
  } else {
    data = await _downloadBounded(Uri.parse(_wintunUrl), _maxWintunBytes);
  }
  if (sha256Hex(data) != _wintunSha256) {
    throw const FormatException('expected the signed Wintun 0.14.1 ZIP');
  }
  final entries = extractZipEntries(data, {
    'wintun/bin/$arch/wintun.dll',
    'wintun/LICENSE.txt',
  });
  final dll = entries['wintun/bin/$arch/wintun.dll'];
  final license = entries['wintun/LICENSE.txt'];
  if (dll == null || license == null) {
    throw FormatException('Wintun archive missing files for $arch');
  }
  return (dll: dll, license: license);
}

Future<Uint8List> _downloadBounded(Uri url, int maxBytes) async {
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 30)
    ..findProxy = HttpClient.findProxyFromEnvironment;
  try {
    final request = await client
        .getUrl(url)
        .timeout(const Duration(seconds: 30));
    final response = await request.close().timeout(const Duration(seconds: 30));
    if (response.statusCode != HttpStatus.ok) {
      throw HttpException(
        'Failed to download Wintun archive: HTTP ${response.statusCode}',
        uri: url,
      );
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response.timeout(const Duration(seconds: 30))) {
      if (builder.length + chunk.length > maxBytes) {
        throw const FormatException('Wintun archive exceeds maximum size');
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  } finally {
    client.close(force: true);
  }
}

/// Pure-Dart FIPS 180-4 SHA-256 hex digest so the build script runs without
/// needing a resolved `.dart_tool/package_config.json`.
String sha256Hex(Uint8List input) {
  const k = <int>[
    0x428a2f98,
    0x71374491,
    0xb5c0fbcf,
    0xe9b5dba5,
    0x3956c25b,
    0x59f111f1,
    0x923f82a4,
    0xab1c5ed5,
    0xd807aa98,
    0x12835b01,
    0x243185be,
    0x550c7dc3,
    0x72be5d74,
    0x80deb1fe,
    0x9bdc06a7,
    0xc19bf174,
    0xe49b69c1,
    0xefbe4786,
    0x0fc19dc6,
    0x240ca1cc,
    0x2de92c6f,
    0x4a7484aa,
    0x5cb0a9dc,
    0x76f988da,
    0x983e5152,
    0xa831c66d,
    0xb00327c8,
    0xbf597fc7,
    0xc6e00bf3,
    0xd5a79147,
    0x06ca6351,
    0x14292967,
    0x27b70a85,
    0x2e1b2138,
    0x4d2c6dfc,
    0x53380d13,
    0x650a7354,
    0x766a0abb,
    0x81c2c92e,
    0x92722c85,
    0xa2bfe8a1,
    0xa81a664b,
    0xc24b8b70,
    0xc76c51a3,
    0xd192e819,
    0xd6990624,
    0xf40e3585,
    0x106aa070,
    0x19a4c116,
    0x1e376c08,
    0x2748774c,
    0x34b0bcb5,
    0x391c0cb3,
    0x4ed8aa4a,
    0x5b9cca4f,
    0x682e6ff3,
    0x748f82ee,
    0x78a5636f,
    0x84c87814,
    0x8cc70208,
    0x90befffa,
    0xa4506ceb,
    0xbef9a3f7,
    0xc67178f2,
  ];

  int rotr(int x, int n) => ((x >>> n) | (x << (32 - n))) & 0xffffffff;

  final bitLen = input.length * 8;
  final paddedLen = ((input.length + 9 + 63) ~/ 64) * 64;
  final padded = Uint8List(paddedLen)..setRange(0, input.length, input);
  padded[input.length] = 0x80;
  final view = ByteData.sublistView(padded);
  view.setUint32(paddedLen - 8, (bitLen ~/ 0x100000000) & 0xffffffff);
  view.setUint32(paddedLen - 4, bitLen & 0xffffffff);

  var h0 = 0x6a09e667;
  var h1 = 0xbb67ae85;
  var h2 = 0x3c6ef372;
  var h3 = 0xa54ff53a;
  var h4 = 0x510e527f;
  var h5 = 0x9b05688c;
  var h6 = 0x1f83d9ab;
  var h7 = 0x5be0cd19;

  final w = Uint32List(64);
  for (var offset = 0; offset < paddedLen; offset += 64) {
    for (var i = 0; i < 16; i++) {
      w[i] = view.getUint32(offset + i * 4);
    }
    for (var i = 16; i < 64; i++) {
      final s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >>> 3);
      final s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >>> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
    }

    var a = h0;
    var b = h1;
    var c = h2;
    var d = h3;
    var e = h4;
    var f = h5;
    var g = h6;
    var h = h7;

    for (var i = 0; i < 64; i++) {
      final s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
      final ch = (e & f) ^ ((~e & 0xffffffff) & g);
      final temp1 = (h + s1 + ch + k[i] + w[i]) & 0xffffffff;
      final s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final temp2 = (s0 + maj) & 0xffffffff;

      h = g;
      g = f;
      f = e;
      e = (d + temp1) & 0xffffffff;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) & 0xffffffff;
    }

    h0 = (h0 + a) & 0xffffffff;
    h1 = (h1 + b) & 0xffffffff;
    h2 = (h2 + c) & 0xffffffff;
    h3 = (h3 + d) & 0xffffffff;
    h4 = (h4 + e) & 0xffffffff;
    h5 = (h5 + f) & 0xffffffff;
    h6 = (h6 + g) & 0xffffffff;
    h7 = (h7 + h) & 0xffffffff;
  }

  final words = [h0, h1, h2, h3, h4, h5, h6, h7];
  return words.map((word) => word.toRadixString(16).padLeft(8, '0')).join();
}

/// Minimal ZIP reader (Central Directory + Store/Deflate) for verified archives.
Map<String, Uint8List> extractZipEntries(
  Uint8List zipBytes,
  Set<String> wantedNames,
) {
  final view = ByteData.sublistView(zipBytes);
  var eocdOffset = -1;
  final minOffset = (zipBytes.length - 65557).clamp(0, zipBytes.length);
  for (var i = zipBytes.length - 22; i >= minOffset; i--) {
    if (view.getUint32(i, Endian.little) == 0x06054b50) {
      eocdOffset = i;
      break;
    }
  }
  if (eocdOffset < 0) {
    throw const FormatException('Invalid ZIP archive: missing EOCD');
  }
  final totalEntries = view.getUint16(eocdOffset + 10, Endian.little);
  final cdOffset = view.getUint32(eocdOffset + 16, Endian.little);
  if (cdOffset >= zipBytes.length) {
    throw const FormatException('Invalid ZIP archive: bad central directory');
  }

  final found = <String, Uint8List>{};
  var cursor = cdOffset;
  for (var entryIndex = 0; entryIndex < totalEntries; entryIndex++) {
    if (cursor + 46 > zipBytes.length ||
        view.getUint32(cursor, Endian.little) != 0x02014b50) {
      throw const FormatException('Invalid ZIP central directory header');
    }
    final method = view.getUint16(cursor + 10, Endian.little);
    final compressedSize = view.getUint32(cursor + 20, Endian.little);
    final uncompressedSize = view.getUint32(cursor + 24, Endian.little);
    final nameLen = view.getUint16(cursor + 28, Endian.little);
    final extraLen = view.getUint16(cursor + 30, Endian.little);
    final commentLen = view.getUint16(cursor + 32, Endian.little);
    final localHeaderOffset = view.getUint32(cursor + 42, Endian.little);

    final nameStart = cursor + 46;
    final nameEnd = nameStart + nameLen;
    if (nameEnd > zipBytes.length) {
      throw const FormatException('Invalid ZIP entry name bounds');
    }
    final name = utf8.decode(zipBytes.sublist(nameStart, nameEnd));
    cursor = nameEnd + extraLen + commentLen;

    if (!wantedNames.contains(name)) {
      continue;
    }
    if (localHeaderOffset + 30 > zipBytes.length ||
        view.getUint32(localHeaderOffset, Endian.little) != 0x04034b50) {
      throw FormatException('Invalid ZIP local header for $name');
    }
    final localNameLen = view.getUint16(localHeaderOffset + 26, Endian.little);
    final localExtraLen = view.getUint16(localHeaderOffset + 28, Endian.little);
    final dataStart = localHeaderOffset + 30 + localNameLen + localExtraLen;
    final dataEnd = dataStart + compressedSize;
    if (dataEnd > zipBytes.length) {
      throw FormatException('Truncated ZIP payload for $name');
    }
    final compressed = Uint8List.sublistView(zipBytes, dataStart, dataEnd);
    final Uint8List decoded;
    if (method == 0) {
      decoded = Uint8List.fromList(compressed);
    } else if (method == 8) {
      decoded = Uint8List.fromList(ZLibDecoder(raw: true).convert(compressed));
    } else {
      throw FormatException('Unsupported ZIP compression method $method');
    }
    if (decoded.length != uncompressedSize) {
      throw FormatException('ZIP size mismatch for $name');
    }
    found[name] = decoded;
    if (found.length == wantedNames.length) {
      break;
    }
  }
  return found;
}

/// Prepares Cargo environment variables for building `pagashell-tun-helper`.
///
/// The installed Windows helper runs from Program Files without the app's
/// Visual C++ runtime DLLs, so Windows MSVC builds enable static CRT linking
/// only for this helper without affecting `rust_lib_pagashell`.
Map<String, String> cargoBuildEnvironment(
  Map<String, String> baseEnvironment, {
  required String cargo,
  required String platform,
  required String arch,
  String? pathSeparator,
}) {
  final separator = pathSeparator ?? (Platform.isWindows ? ';' : ':');
  final env = Map<String, String>.from(baseEnvironment);
  final hasDir = cargo.contains('/') || cargo.contains(r'\');
  if (hasDir) {
    final cargoDir = File(cargo).parent.path;
    final existingPath = env['PATH'] ?? '';
    if (cargoDir.isNotEmpty &&
        !existingPath.split(separator).contains(cargoDir)) {
      env['PATH'] = existingPath.isEmpty
          ? cargoDir
          : '$cargoDir$separator$existingPath';
    }
  }

  if (platform == 'windows') {
    const crtFlag = 'target-feature=+crt-static';
    final encoded = env['CARGO_ENCODED_RUSTFLAGS'];
    if (encoded != null && encoded.isNotEmpty) {
      if (!encoded.contains(crtFlag)) {
        env['CARGO_ENCODED_RUSTFLAGS'] = '$encoded\x1f-C\x1f$crtFlag';
      }
    } else {
      final rustflags = env['RUSTFLAGS'];
      if (rustflags != null && rustflags.trim().isNotEmpty) {
        if (!rustflags.contains(crtFlag)) {
          env['RUSTFLAGS'] = '$rustflags -C $crtFlag';
        }
      } else {
        final triple = _rustTriple(platform, arch);
        final key =
            'CARGO_TARGET_${triple.toUpperCase().replaceAll('-', '_')}_RUSTFLAGS';
        final existing = env[key]?.trim() ?? '';
        if (!existing.contains(crtFlag)) {
          env[key] = existing.isEmpty ? '-C $crtFlag' : '$existing -C $crtFlag';
        }
      }
    }
  }

  return env;
}

Future<String> _bundle(
  _Options options,
  ({Uint8List dll, Uint8List license})? driver,
) async {
  final repoRoot = File(Platform.script.toFilePath()).parent.parent.path;
  final workspaceDir = _joinPath([repoRoot, 'rust']);
  final manifestPath = _joinPath([workspaceDir, 'Cargo.toml']);
  final filename = options.platform == 'windows'
      ? 'pagashell-tun-helper.exe'
      : 'pagashell-tun-helper';

  await options.outputDir.create(recursive: true);
  final stage = await options.outputDir.createTemp('pagashell-adapter-');
  try {
    final hostPlatform = _hostPlatform();
    final hostArch = _hostArch();

    final builtBinaries = <String>[];
    for (final arch in options.archs) {
      final useDefaultHostTarget =
          options.archs.length == 1 &&
          options.platform == hostPlatform &&
          arch == hostArch;
      final args = <String>[
        'build',
        '--manifest-path',
        manifestPath,
        '-p',
        'pagashell-tun-helper',
        '--bin',
        'pagashell-tun-helper',
        '--locked',
        '--release',
      ];
      final String builtPath;
      if (useDefaultHostTarget) {
        builtPath = _joinPath([workspaceDir, 'target', 'release', filename]);
      } else {
        final triple = _rustTriple(options.platform, arch);
        args.addAll(['--target', triple]);
        builtPath = _joinPath([
          workspaceDir,
          'target',
          triple,
          'release',
          filename,
        ]);
      }

      final env = cargoBuildEnvironment(
        Platform.environment,
        cargo: options.cargo,
        platform: options.platform,
        arch: arch,
      );
      final result = await Process.run(
        options.cargo,
        args,
        workingDirectory: workspaceDir,
        environment: env,
      );
      if (result.exitCode != 0) {
        final details = '${result.stdout}${result.stderr}'.trim();
        throw ProcessException(
          options.cargo,
          args,
          details.isEmpty ? 'cargo build failed' : details,
          result.exitCode,
        );
      }

      final stagedCopy = _joinPath([stage.path, '$arch-$filename']);
      await File(builtPath).copy(stagedCopy);
      builtBinaries.add(stagedCopy);
    }

    var finalBinary = builtBinaries.first;
    if (builtBinaries.length > 1) {
      finalBinary = _joinPath([stage.path, filename]);
      final lipo = await Process.run('lipo', [
        '-create',
        ...builtBinaries,
        '-output',
        finalBinary,
      ]);
      if (lipo.exitCode != 0) {
        throw ProcessException(
          'lipo',
          ['-create', ...builtBinaries, '-output', finalBinary],
          '${lipo.stdout}${lipo.stderr}'.trim(),
          lipo.exitCode,
        );
      }
    }

    if (driver != null) {
      await _replaceAtomically(
        stage.path,
        options.outputDir.path,
        'wintun.dll',
        driver.dll,
      );
      await _replaceAtomically(
        stage.path,
        options.outputDir.path,
        'wintun.LICENSE.txt',
        driver.license,
      );
    }

    final targetPath = _joinPath([options.outputDir.path, filename]);
    if (Platform.isWindows && File(targetPath).existsSync()) {
      File(targetPath).deleteSync();
    }
    await File(finalBinary).rename(targetPath);
    return targetPath;
  } finally {
    if (stage.existsSync()) {
      await stage.delete(recursive: true);
    }
  }
}

Future<void> _replaceAtomically(
  String stageDir,
  String outputDir,
  String name,
  Uint8List bytes,
) async {
  final staged = File(_joinPath([stageDir, name]));
  await staged.writeAsBytes(bytes, flush: true);
  final target = File(_joinPath([outputDir, name]));
  if (Platform.isWindows && target.existsSync()) {
    target.deleteSync();
  }
  await staged.rename(target.path);
}
