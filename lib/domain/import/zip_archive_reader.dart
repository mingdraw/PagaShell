import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'ssh_tool_import.dart';

const int maxZipArchiveBytes = 16 * 1024 * 1024;
const int maxZipEntries = 4096;
const int maxZipEntryBytes = 4 * 1024 * 1024;
const int maxZipTotalUncompressedBytes = 32 * 1024 * 1024;

bool isZipBytes(Uint8List bytes) =>
    bytes.length >= 4 &&
    bytes[0] == 0x50 &&
    bytes[1] == 0x4B &&
    bytes[2] == 0x03 &&
    bytes[3] == 0x04;

class ZipArchiveResult {
  const ZipArchiveResult({
    required this.files,
    required this.encryptedEntryCount,
  });

  final List<ImportedConfigFile> files;
  final int encryptedEntryCount;
}

/// Safe read-only ZIP extractor supporting Store (0) and Deflate (8) entries
/// with bounded entry count, size caps, and path traversal checks.
ZipArchiveResult readZipArchive(
  Uint8List bytes, {
  bool Function(String relativePath)? entryFilter,
}) {
  if (bytes.length > maxZipArchiveBytes) {
    throw const FormatException('ZIP archive exceeds size limit');
  }
  final eocdOffset = _findEndOfCentralDirectory(bytes);
  if (eocdOffset < 0) {
    throw const FormatException('Invalid ZIP archive: EOCD not found');
  }
  final data = ByteData.sublistView(bytes);
  final diskNumber = data.getUint16(eocdOffset + 4, Endian.little);
  final cdStartDisk = data.getUint16(eocdOffset + 6, Endian.little);
  final entryCount = data.getUint16(eocdOffset + 10, Endian.little);
  final cdSize = data.getUint32(eocdOffset + 12, Endian.little);
  final cdOffset = data.getUint32(eocdOffset + 16, Endian.little);

  if (diskNumber != 0 || cdStartDisk != 0 || entryCount > maxZipEntries) {
    throw const FormatException('Unsupported or oversized ZIP archive');
  }
  if (cdOffset + cdSize > eocdOffset) {
    throw const FormatException('Corrupt ZIP central directory');
  }

  final files = <ImportedConfigFile>[];
  var encryptedEntryCount = 0;
  var totalUncompressed = 0;
  var cursor = cdOffset;

  for (var i = 0; i < entryCount; i++) {
    if (cursor + 46 > eocdOffset ||
        data.getUint32(cursor, Endian.little) != 0x02014B50) {
      throw const FormatException('Corrupt ZIP central directory entry');
    }
    final flags = data.getUint16(cursor + 8, Endian.little);
    final method = data.getUint16(cursor + 10, Endian.little);
    final compressedSize = data.getUint32(cursor + 20, Endian.little);
    final uncompressedSize = data.getUint32(cursor + 24, Endian.little);
    final nameLength = data.getUint16(cursor + 28, Endian.little);
    final extraLength = data.getUint16(cursor + 30, Endian.little);
    final commentLength = data.getUint16(cursor + 32, Endian.little);
    final localHeaderOffset = data.getUint32(cursor + 42, Endian.little);

    final recordEnd = cursor + 46 + nameLength + extraLength + commentLength;
    if (recordEnd > cdOffset + cdSize) {
      throw const FormatException('Truncated ZIP central directory entry');
    }
    final rawNameBytes = bytes.sublist(cursor + 46, cursor + 46 + nameLength);
    final rawName = _decodeZipEntryName(rawNameBytes);
    cursor = recordEnd;

    final normalizedPath = _sanitizeZipPath(rawName);
    if (normalizedPath == null) continue;
    if (entryFilter != null && !entryFilter(normalizedPath)) continue;

    if ((flags & 0x0001) != 0) {
      encryptedEntryCount++;
      continue;
    }

    if (uncompressedSize > maxZipEntryBytes ||
        totalUncompressed + uncompressedSize > maxZipTotalUncompressedBytes) {
      throw const FormatException('ZIP entry exceeds uncompressed limit');
    }
    if (localHeaderOffset + 30 > cdOffset ||
        data.getUint32(localHeaderOffset, Endian.little) != 0x04034B50) {
      throw const FormatException('Invalid ZIP local file header');
    }
    final localNameLen = data.getUint16(localHeaderOffset + 26, Endian.little);
    final localExtraLen = data.getUint16(localHeaderOffset + 28, Endian.little);
    final payloadStart = localHeaderOffset + 30 + localNameLen + localExtraLen;
    final payloadEnd = payloadStart + compressedSize;
    if (payloadEnd > cdOffset) {
      throw const FormatException('Truncated ZIP entry payload');
    }

    final compressedPayload = bytes.sublist(payloadStart, payloadEnd);
    final Uint8List entryBytes;
    if (method == 0) {
      if (compressedPayload.length > maxZipEntryBytes) {
        throw const FormatException('ZIP entry exceeds size limit');
      }
      entryBytes = compressedPayload;
    } else if (method == 8) {
      entryBytes = _inflateDeflate(
        compressedPayload,
        remainingBudget: maxZipTotalUncompressedBytes - totalUncompressed,
      );
    } else {
      throw FormatException('Unsupported ZIP compression method: $method');
    }

    totalUncompressed += entryBytes.length;
    if (totalUncompressed > maxZipTotalUncompressedBytes) {
      throw const FormatException('ZIP total uncompressed size exceeds limit');
    }
    files.add(
      ImportedConfigFile(relativePath: normalizedPath, bytes: entryBytes),
    );
  }

  return ZipArchiveResult(
    files: List.unmodifiable(files),
    encryptedEntryCount: encryptedEntryCount,
  );
}

int _findEndOfCentralDirectory(Uint8List bytes) {
  if (bytes.length < 22) return -1;
  final minOffset = (bytes.length - 65557).clamp(0, bytes.length - 22);
  for (var i = bytes.length - 22; i >= minOffset; i--) {
    if (bytes[i] == 0x50 &&
        bytes[i + 1] == 0x4B &&
        bytes[i + 2] == 0x05 &&
        bytes[i + 3] == 0x06) {
      final commentLength = bytes[i + 20] | (bytes[i + 21] << 8);
      if (i + 22 + commentLength == bytes.length) {
        return i;
      }
    }
  }
  return -1;
}

String _decodeZipEntryName(Uint8List rawNameBytes) {
  try {
    return utf8.decode(rawNameBytes);
  } on FormatException {
    return latin1.decode(rawNameBytes);
  }
}

String? _sanitizeZipPath(String rawPath) {
  if (rawPath.contains('\u0000')) return null;
  final normalized = rawPath.replaceAll('\\', '/');
  if (normalized.isEmpty || normalized.endsWith('/')) return null;
  if (normalized.startsWith('/') ||
      RegExp(r'^[A-Za-z]:').hasMatch(normalized)) {
    throw const FormatException('Unsafe absolute path in ZIP archive');
  }
  final segments = normalized.split('/');
  for (final segment in segments) {
    if (segment == '..') {
      throw const FormatException('Unsafe parent traversal in ZIP archive');
    }
  }
  final cleaned = segments.where((s) => s.isNotEmpty && s != '.').join('/');
  return cleaned.isEmpty ? null : cleaned;
}

Uint8List _inflateDeflate(
  Uint8List compressed, {
  required int remainingBudget,
}) {
  final filter = RawZLibFilter.inflateFilter(raw: true);
  final builder = BytesBuilder(copy: false);
  const chunkSize = 16 * 1024;
  var total = 0;

  void drain() {
    while (true) {
      final chunk = filter.processed(flush: false);
      if (chunk == null || chunk.isEmpty) break;
      total += chunk.length;
      if (total > maxZipEntryBytes || total > remainingBudget) {
        throw const FormatException('ZIP entry exceeds uncompressed limit');
      }
      builder.add(chunk);
    }
  }

  for (var offset = 0; offset < compressed.length; offset += chunkSize) {
    final end = (offset + chunkSize).clamp(0, compressed.length);
    filter.process(compressed, offset, end);
    drain();
  }
  while (true) {
    final chunk = filter.processed(flush: true);
    if (chunk == null || chunk.isEmpty) break;
    total += chunk.length;
    if (total > maxZipEntryBytes || total > remainingBudget) {
      throw const FormatException('ZIP entry exceeds uncompressed limit');
    }
    builder.add(chunk);
  }
  return builder.takeBytes();
}
