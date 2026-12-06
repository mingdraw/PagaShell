import 'dart:convert';

import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import '../zip_archive_reader.dart';
import 'electerm_parser.dart';
import 'finalshell_parser.dart';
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
  return switch (effectiveSource) {
    SshImportSource.auto || SshImportSource.openSsh => parseOpenSshToolImport(
      files,
      localUsername: localUsername,
    ),
    SshImportSource.xshell => parseXshellImport(
      files,
      localUsername: localUsername,
    ),
    SshImportSource.finalShell => parseFinalShellImport(
      files,
      localUsername: localUsername,
    ),
    SshImportSource.putty => parsePuttyRegImport(
      files,
      localUsername: localUsername,
    ),
    SshImportSource.mobaxterm => parseMobaxtermImport(
      files,
      localUsername: localUsername,
    ),
    SshImportSource.termius => parseTermiusOrTableImport(
      files,
      source: SshImportSource.termius,
      localUsername: localUsername,
    ),
    SshImportSource.tabby => parseTabbyImport(
      files,
      localUsername: localUsername,
    ),
    SshImportSource.royalTsx => parseRoyalTsxImport(
      files,
      localUsername: localUsername,
    ),
    SshImportSource.secureCrt => parseSecureCrtImport(
      files,
      localUsername: localUsername,
    ),
    SshImportSource.windTerm => parseWindTermImport(
      files,
      localUsername: localUsername,
    ),
    SshImportSource.electerm => parseElectermImport(
      files,
      localUsername: localUsername,
    ),
    SshImportSource.fileZilla => parseFileZillaImport(
      files,
      localUsername: localUsername,
    ),
    SshImportSource.winScp => parseWinScpImport(
      files,
      localUsername: localUsername,
    ),
    SshImportSource.mRemoteNg => parseMRemoteNgImport(
      files,
      localUsername: localUsername,
    ),
    SshImportSource.superPutty => parseSuperPuttyImport(
      files,
      localUsername: localUsername,
    ),
    SshImportSource.remmina => parseRemminaImport(
      files,
      localUsername: localUsername,
    ),
    SshImportSource.genericTable => parseTermiusOrTableImport(
      files,
      source: SshImportSource.genericTable,
      localUsername: localUsername,
    ),
  };
}

SshImportSource _detectSource(List<ImportedConfigFile> files) {
  final extensions = files.map((file) => file.extension).toSet();

  // Only unmistakable single-tool extensions skip content inspection.
  if (extensions.contains('xsh') || extensions.contains('xts')) {
    return SshImportSource.xshell;
  }
  if (extensions.contains('rtsx') ||
      extensions.contains('rtsz') ||
      extensions.contains('rjson')) {
    return SshImportSource.royalTsx;
  }
  if (extensions.contains('mxtsessions')) return SshImportSource.mobaxterm;
  if (extensions.contains('remmina')) return SshImportSource.remmina;

  // Inspect ZIP containers when extension is ambiguous or generic (.zip / etc.).
  for (final file in files) {
    if (isZipBytes(file.bytes)) {
      final zip = readZipArchive(
        file.bytes,
        entryFilter: (path) {
          final lower = path.toLowerCase();
          return lower.endsWith('.xsh') ||
              lower.endsWith('.rtsx') ||
              lower.endsWith('.xml') ||
              lower.endsWith('.rjson') ||
              lower.endsWith('.json');
        },
      );
      if (zip.files.any((inner) => inner.extension == 'xsh')) {
        return SshImportSource.xshell;
      }
      if (zip.files.any(
        (inner) =>
            inner.extension == 'rtsx' ||
            inner.extension == 'xml' ||
            inner.extension == 'rjson',
      )) {
        return SshImportSource.royalTsx;
      }
    }
  }

  for (final file in files) {
    final name = file.fileName.toLowerCase();
    final text = decodeConfigText(file.bytes);
    final trimmed = text.trimLeft();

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
        (trimmed.contains('#109#') ||
            trimmed.contains('#91#') ||
            trimmed.contains('#128#') ||
            trimmed.contains('SubRep='))) {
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
      if (trimmed.toLowerCase().contains('hostname/ip') ||
          trimmed.toLowerCase().startsWith('groups,label,')) {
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
    if (decoded is List<Object?>) {
      for (final item in decoded) {
        final map = asJsonMap(item);
        if (map == null) continue;
        if (map.containsKey('session.target') ||
            map.containsKey('session.protocol')) {
          return SshImportSource.windTerm;
        }
        if (map.containsKey('conection_type') ||
            map.containsKey('secret_key_id') ||
            map.containsKey('parent_id') ||
            map.containsKey('user_name')) {
          return SshImportSource.finalShell;
        }
        if (map.containsKey('connectionHoppings')) {
          return SshImportSource.electerm;
        }
        return SshImportSource.genericTable;
      }
      return SshImportSource.genericTable;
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
    if (map.containsKey('conection_type') ||
        map.containsKey('connection_type') ||
        map.containsKey('secret_key_id') ||
        map.containsKey('parent_id') ||
        map.containsKey('user_name') ||
        map.containsKey('auth_type') ||
        map.containsKey('authentication_type') ||
        fileName.endsWith('_connect_config.json')) {
      return SshImportSource.finalShell;
    }
    if (map.containsKey('hosts') && map.containsKey('groups')) {
      return SshImportSource.termius;
    }
    if (map.containsKey('hosts') ||
        map.containsKey('servers') ||
        map.containsKey('sessions') ||
        map.containsKey('connections') ||
        map.containsKey('host')) {
      return SshImportSource.genericTable;
    }
    return SshImportSource.genericTable;
  } on FormatException {
    return null;
  }
}

bool _looksLikeCsv(String trimmed) {
  final firstLine = trimmed.split(RegExp(r'[\r\n]+')).firstOrNull ?? '';
  final lower = firstLine.toLowerCase();
  return (firstLine.contains(',') || firstLine.contains(';')) &&
      (lower.contains('host') ||
          lower.contains('ip') ||
          lower.contains('地址') ||
          lower.contains('server'));
}
