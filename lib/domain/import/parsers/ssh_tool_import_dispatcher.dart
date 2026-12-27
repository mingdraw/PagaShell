import 'dart:convert';

import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import '../zip_archive_reader.dart';
import 'electerm_parser.dart';
import 'finalshell_parser.dart';
import 'import_batch.dart';
import 'mobaxterm_parser.dart';
import 'openssh_tool_parser.dart';
import 'parser_helpers.dart';
import 'putty_parser.dart';
import 'remmina_parser.dart';
import 'royal_tsx_parser.dart';
import 'securecrt_parser.dart';
import 'tabby_parser.dart';
import 'termius_and_table_parser.dart';
import 'windterm_parser.dart';
import 'winscp_parser.dart';
import 'xml_clients_parser.dart';
import 'xshell_parser.dart';

/// Parses external SSH client configurations into a unified preview model.
SshToolImportPreview parseSshToolImport({
  required SshImportSource source,
  required List<ImportedConfigFile> files,
  required String localUsername,
}) {
  if (files.isEmpty) {
    throw const FormatException('no configuration files provided');
  }
  final effectiveSource = source == SshImportSource.auto
      ? _detectSource(files)
      : source;
  final parse = switch (effectiveSource) {
    SshImportSource.auto || SshImportSource.openSsh => parseOpenSshToolImport,
    SshImportSource.xshell => parseXshellImport,
    SshImportSource.finalShell => parseFinalShellImport,
    SshImportSource.putty => parsePuttyRegImport,
    SshImportSource.mobaxterm => parseMobaxtermImport,
    SshImportSource.tabby => parseTabbyImport,
    SshImportSource.royalTsx => parseRoyalTsxImport,
    SshImportSource.secureCrt => parseSecureCrtImport,
    SshImportSource.windTerm => parseWindTermImport,
    SshImportSource.electerm => parseElectermImport,
    SshImportSource.fileZilla => parseFileZillaImport,
    SshImportSource.winScp => parseWinScpImport,
    SshImportSource.mRemoteNg => parseMRemoteNgImport,
    SshImportSource.superPutty => parseSuperPuttyImport,
    SshImportSource.remmina => parseRemminaImport,
    SshImportSource.termius || SshImportSource.genericTable =>
      (List<ImportedConfigFile> items, {required String localUsername}) =>
          parseTermiusOrTableImport(
            items,
            source: effectiveSource,
            localUsername: localUsername,
          ),
  };
  return parse(files, localUsername: localUsername);
}

SshImportSource _detectSource(List<ImportedConfigFile> files) {
  final extensions = files.map((file) => file.extension).toSet();

  // Only unmistakable single-tool extensions skip content inspection.
  if (const ['xsh', 'xts'].any(extensions.contains)) {
    return SshImportSource.xshell;
  }
  if (const ['rtsx', 'rtsz', 'rjson'].any(extensions.contains)) {
    return SshImportSource.royalTsx;
  }
  if (extensions.contains('mxtsessions')) return SshImportSource.mobaxterm;
  if (extensions.contains('remmina')) return SshImportSource.remmina;

  // Inspect ZIP containers when extension is ambiguous or generic (.zip / etc.).
  for (final file in files) {
    if (isZipBytes(file.bytes)) {
      final zip = readZipArchive(
        file.bytes,
        entryFilter: (path) => const [
          '.xsh',
          '.rtsx',
          '.xml',
          '.rjson',
          '.json',
        ].any(path.toLowerCase().endsWith),
      );
      if (zip.files.any((inner) => inner.extension == 'xsh')) {
        return SshImportSource.xshell;
      }
      if (zip.files.any(
        (inner) => const {'rtsx', 'xml', 'rjson'}.contains(inner.extension),
      )) {
        return SshImportSource.royalTsx;
      }
    }
  }

  for (final file in files) {
    final name = file.fileName.toLowerCase();
    final trimmed = decodeConfigText(file.bytes).trimLeft();

    if (trimmed.contains('[CONNECTION]') &&
        (trimmed.contains('[SessionInfo]') ||
            trimmed.contains('[CONNECTION:AUTHENTICATION]'))) {
      return SshImportSource.xshell;
    }
    if ((trimmed.contains('Windows Registry Editor') ||
            trimmed.contains('REGEDIT4')) &&
        (trimmed.contains(r'PuTTY\Sessions') ||
            trimmed.contains(r'KiTTY\Sessions'))) {
      return SshImportSource.putty;
    }
    if (trimmed.contains('[Bookmarks') &&
        const ['#109#', '#91#', '#128#', 'SubRep='].any(trimmed.contains)) {
      return SshImportSource.mobaxterm;
    }
    if (trimmed.contains('[remmina]')) {
      return SshImportSource.remmina;
    }
    if (name == 'winscp.ini' ||
        RegExp(
          r'\[Sessions(?:\\|%2f)',
          caseSensitive: false,
        ).hasMatch(trimmed)) {
      return SshImportSource.winScp;
    }
    if (trimmed.startsWith('<')) {
      if (trimmed.contains('<FileZilla3')) return SshImportSource.fileZilla;
      if (trimmed.contains('<VanDyke')) return SshImportSource.secureCrt;
      if (trimmed.contains('<Connections')) return SshImportSource.mRemoteNg;
      if (trimmed.contains('<ArrayOfSessionData') ||
          trimmed.contains('<SessionData')) {
        return SshImportSource.superPutty;
      }
      if (trimmed.contains('<RTSZDocument') ||
          trimmed.contains('<RoyalDocument') ||
          trimmed.contains('RoyalSSHConnection')) {
        return SshImportSource.royalTsx;
      }
    }
    if (RegExp(r'^[SDZB]:"[^"]+"=', multiLine: true).hasMatch(trimmed)) {
      return SshImportSource.secureCrt;
    }
    if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
      final detectedJson = _detectJsonSource(trimmed, name);
      if (detectedJson != null) return detectedJson;
    }
    if (extensions.contains('csv') || _looksLikeCsv(trimmed)) {
      final lower = trimmed.toLowerCase();
      if (lower.contains('hostname/ip') || lower.startsWith('groups,label,')) {
        return SshImportSource.termius;
      }
      return SshImportSource.genericTable;
    }
    if ((trimmed.contains('profiles:') && trimmed.contains('type: ssh')) ||
        RegExp(r'^ssh:\s*$', multiLine: true).hasMatch(trimmed)) {
      return SshImportSource.tabby;
    }
  }

  if (extensions.contains('yaml') || extensions.contains('yml')) {
    return SshImportSource.tabby;
  }
  if (extensions.contains('reg')) return SshImportSource.putty;

  return SshImportSource.openSsh;
}

SshImportSource? _detectJsonSource(String trimmed, String fileName) {
  try {
    final Object? decoded = jsonDecode(trimmed);
    const finalShellKeys = [
      'conection_type',
      'secret_key_id',
      'parent_id',
      'user_name',
    ];
    if (decoded is List<Object?>) {
      // Only the first object participates in detection. The list format
      // recognizes fewer FinalShell markers than an individual export.
      final first = jsonObjects(decoded).firstOrNull;
      if (first == null) return SshImportSource.genericTable;
      if (first.containsKey('session.target') ||
          first.containsKey('session.protocol')) {
        return SshImportSource.windTerm;
      }
      if (finalShellKeys.any(first.containsKey)) {
        return SshImportSource.finalShell;
      }
      return first.containsKey('connectionHoppings')
          ? SshImportSource.electerm
          : SshImportSource.genericTable;
    }
    final map = asJsonMap(decoded);
    if (map == null) return null;
    if (map.containsKey('bookmarks') || map.containsKey('bookmarkGroups')) {
      return SshImportSource.electerm;
    }
    if (map.containsKey('Objects')) {
      return SshImportSource.royalTsx;
    }
    if (map.containsKey('sessions') &&
        (fileName.contains('user.sessions') ||
            trimmed.contains('session.target'))) {
      return SshImportSource.windTerm;
    }
    if (finalShellKeys.any(map.containsKey) ||
        map.containsKey('connection_type') ||
        map.containsKey('auth_type') ||
        map.containsKey('authentication_type') ||
        fileName.endsWith('_connect_config.json')) {
      return SshImportSource.finalShell;
    }
    if (map.containsKey('hosts') && map.containsKey('groups')) {
      return SshImportSource.termius;
    }
    return SshImportSource.genericTable;
  } on FormatException {
    return null;
  }
}

bool _looksLikeCsv(String trimmed) {
  final end = trimmed.indexOf(RegExp(r'[\r\n]'));
  final header = (end < 0 ? trimmed : trimmed.substring(0, end)).toLowerCase();
  return (header.contains(',') || header.contains(';')) &&
      const ['host', 'ip', '地址', 'server'].any(header.contains);
}
