import 'dart:typed_data';

/// Supported SSH client configuration sources for service import.
enum SshImportSource {
  auto,
  openSsh,
  xshell,
  finalShell,
  putty,
  mobaxterm,
  termius,
  tabby,
  royalTsx,
  secureCrt,
  windTerm,
  electerm,
  fileZilla,
  winScp,
  mRemoteNg,
  superPutty,
  remmina,
  genericTable;

  /// Display label (Chinese key for GetX translation).
  String get label => switch (this) {
    SshImportSource.auto => '自动识别（推荐）',
    SshImportSource.openSsh => 'OpenSSH',
    SshImportSource.xshell => 'Xshell',
    SshImportSource.finalShell => 'FinalShell',
    SshImportSource.putty => 'PuTTY / KiTTY',
    SshImportSource.mobaxterm => 'MobaXterm',
    SshImportSource.termius => 'Termius',
    SshImportSource.tabby => 'Tabby / Terminus',
    SshImportSource.royalTsx => 'Royal TSX / Royal TS',
    SshImportSource.secureCrt => 'SecureCRT',
    SshImportSource.windTerm => 'WindTerm',
    SshImportSource.electerm => 'Electerm',
    SshImportSource.fileZilla => 'FileZilla',
    SshImportSource.winScp => 'WinSCP',
    SshImportSource.mRemoteNg => 'mRemoteNG',
    SshImportSource.superPutty => 'SuperPuTTY',
    SshImportSource.remmina => 'Remmina',
    SshImportSource.genericTable => '通用 CSV / JSON',
  };

  /// Concise non-localized format summary shown alongside hints.
  String get formatSummary => switch (this) {
    SshImportSource.auto => '.conf / .xsh / .xts / .json / .reg / .mxtsessions / .yaml / .rtsx / .rtsz / .rjson / .xml / .ini / .remmina / .csv',
    SshImportSource.openSsh => '~/.ssh/config, *.conf',
    SshImportSource.xshell => '.xsh, .xts',
    SshImportSource.finalShell => 'conn/ (*_connect_config.json, *.json)',
    SshImportSource.putty => '.reg',
    SshImportSource.mobaxterm => '.mxtsessions, MobaXterm.ini',
    SshImportSource.termius => '.csv, .json',
    SshImportSource.tabby => 'config.yaml, *.yml',
    SshImportSource.royalTsx => '.rtsx, .rtsz, .rjson',
    SshImportSource.secureCrt => 'Sessions.xml, *.ini',
    SshImportSource.windTerm => 'user.sessions, *.json',
    SshImportSource.electerm => 'electerm-bookmarks.json, *.json',
    SshImportSource.fileZilla => 'sitemanager.xml',
    SshImportSource.winScp => 'WinSCP.ini',
    SshImportSource.mRemoteNg => 'confCons.xml',
    SshImportSource.superPutty => 'Sessions.xml',
    SshImportSource.remmina => '*.remmina',
    SshImportSource.genericTable =>
      '.csv, .json (Termora / XTerminal / NxShell)',
  };

  /// Contextual import instruction (Chinese key for GetX translation).
  String get hint => switch (this) {
    SshImportSource.auto => '选择常见 SSH 工具的导出文件、配置文件或会话目录，将自动识别格式并预览可导入服务。',
    SshImportSource.openSsh =>
      '选择 ~/.ssh/config 或其他 OpenSSH 配置文件，先预览和勾选服务，再导入。',
    SshImportSource.xshell =>
      '支持单个或多个 .xsh 会话文件、.xts 导出包，或直接选择 Xshell Sessions 会话目录。',
    SshImportSource.finalShell =>
      '选择 FinalShell 的 conn 会话目录或导出的连接 JSON 文件；可保留目录分组结构。',
    SshImportSource.putty =>
      '选择从注册表导出的 PuTTY / KiTTY .reg 文件，支持十六进制端口与 KiTTY 分组。',
    SshImportSource.mobaxterm =>
      '选择 MobaXterm 导出的 .mxtsessions 或 MobaXterm.ini，支持目录分组与跳板网关。',
    SshImportSource.termius => '选择 Termius 导出的 CSV 或 JSON 主机清单，支持分组、标签与明文密码。',
    SshImportSource.tabby =>
      '选择 Tabby（或旧版 Terminus）的 config.yaml，支持分组、私钥路径与 jumpHost。',
    SshImportSource.royalTsx => '选择未加密的 .rtsx、.rtsz 或 .rjson 文档，支持文件夹层级与关联凭证。',
    SshImportSource.secureCrt =>
      '选择 SecureCRT 导出的 XML、单个或多个 .ini 会话文件，或 Sessions 目录。',
    SshImportSource.windTerm =>
      '选择 WindTerm 的 user.sessions 文件，将筛选 SSH/SFTP 会话并保留分组。',
    SshImportSource.electerm => '选择 Electerm 导出的书签 JSON，支持分组层级、跳板隧道与私钥内容。',
    SshImportSource.fileZilla =>
      '选择 FileZilla 的 sitemanager.xml，将导入其中 SFTP 站点并保留文件夹层级。',
    SshImportSource.winScp => '选择 WinSCP.ini 配置文件，将导入其中的 SSH/SFTP/SCP 会话与目录结构。',
    SshImportSource.mRemoteNg =>
      '选择 mRemoteNG 的 confCons.xml，将导入 SSH 连接并保留容器目录树。',
    SshImportSource.superPutty =>
      '选择 SuperPuTTY 的 Sessions.xml，将导入 SSH 会话并还原目录树。',
    SshImportSource.remmina =>
      '选择单个或多个 .remmina 文件，或 ~/.local/share/remmina 目录。',
    SshImportSource.genericTable =>
      '支持常见 CSV 或 JSON 服务清单，兼容 Termora、XTerminal、NxShell 与自定义表格。',
  };

  bool get supportsDirectory => switch (this) {
    SshImportSource.auto ||
    SshImportSource.xshell ||
    SshImportSource.finalShell ||
    SshImportSource.secureCrt ||
    SshImportSource.remmina => true,
    _ => false,
  };

  bool get supportsMultipleFiles => switch (this) {
    SshImportSource.auto ||
    SshImportSource.xshell ||
    SshImportSource.finalShell ||
    SshImportSource.secureCrt ||
    SshImportSource.remmina => true,
    _ => false,
  };

  List<String> get fileExtensions => switch (this) {
    SshImportSource.auto => const [
      'conf',
      'config',
      'xsh',
      'xts',
      'json',
      'reg',
      'mxtsessions',
      'ini',
      'csv',
      'yaml',
      'yml',
      'rtsx',
      'rtsz',
      'rjson',
      'xml',
      'sessions',
      'remmina',
    ],
    SshImportSource.openSsh => const ['conf', 'config', 'txt'],
    SshImportSource.xshell => const ['xsh', 'xts'],
    SshImportSource.finalShell => const ['json'],
    SshImportSource.putty => const ['reg'],
    SshImportSource.mobaxterm => const ['mxtsessions', 'ini'],
    SshImportSource.termius => const ['csv', 'json'],
    SshImportSource.tabby => const ['yaml', 'yml'],
    SshImportSource.royalTsx => const ['rtsx', 'rtsz', 'rjson'],
    SshImportSource.secureCrt => const ['xml', 'ini'],
    SshImportSource.windTerm => const ['sessions', 'json'],
    SshImportSource.electerm => const ['json'],
    SshImportSource.fileZilla => const ['xml'],
    SshImportSource.winScp => const ['ini'],
    SshImportSource.mRemoteNg => const ['xml'],
    SshImportSource.superPutty => const ['xml'],
    SshImportSource.remmina => const ['remmina'],
    SshImportSource.genericTable => const ['csv', 'json'],
  };
}

/// An in-memory representation of a selected file or directory entry.
class ImportedConfigFile {
  const ImportedConfigFile({required this.relativePath, required this.bytes});

  final String relativePath;
  final Uint8List bytes;

  String get fileName {
    final normalized = relativePath.replaceAll('\\', '/');
    final slash = normalized.lastIndexOf('/');
    return slash >= 0 ? normalized.substring(slash + 1) : normalized;
  }

  String get extension {
    final name = fileName;
    final dot = name.lastIndexOf('.');
    if (dot <= 0 || dot == name.length - 1) return '';
    return name.substring(dot + 1).toLowerCase();
  }
}

enum ImportedServiceIssue { invalidEndpoint, unsupportedProxy }

/// Validated SSH endpoint parsed from an external tool configuration.
class ImportedEndpoint {
  const ImportedEndpoint({
    required this.alias,
    required this.hostname,
    required this.username,
    required this.port,
    this.identityFiles = const [],
    this.inlinePrivateKey,
    this.inlinePassphrase,
  });

  static final RegExp _hostLiteral = RegExp(r'^[^\s\x00-\x1f\x7f@,/\\#*?!]+$');
  static final RegExp _userLiteral = RegExp(r'^[^\s\x00-\x1f\x7f]+$');

  final String alias;
  final String hostname;
  final String username;
  final int port;
  final List<String> identityFiles;
  final String? inlinePrivateKey;
  final String? inlinePassphrase;

  String get address {
    final host = hostname.contains(':') ? '[$hostname]' : hostname;
    return '$username@$host:$port';
  }

  /// Validates host, user, and port before constructing an endpoint.
  static ImportedEndpoint? tryCreate({
    required String alias,
    required String hostname,
    required String username,
    int port = 22,
    List<String> identityFiles = const [],
    String? inlinePrivateKey,
    String? inlinePassphrase,
  }) {
    var cleanHost = hostname.trim();
    if (cleanHost.startsWith('[') && cleanHost.endsWith(']')) {
      cleanHost = cleanHost.substring(1, cleanHost.length - 1).trim();
    }
    final cleanUser = username.trim();
    final cleanAlias = alias.trim().isEmpty ? cleanHost : alias.trim();
    final firstColon = cleanHost.indexOf(':');
    final hasSingleColon =
        firstColon >= 0 && firstColon == cleanHost.lastIndexOf(':');
    if (cleanHost.isEmpty ||
        cleanUser.isEmpty ||
        hasSingleColon ||
        !_hostLiteral.hasMatch(cleanHost) ||
        !_userLiteral.hasMatch(cleanUser) ||
        port < 1 ||
        port > 65535) {
      return null;
    }
    final cleanedFiles = <String>[];
    for (final file in identityFiles) {
      final trimmed = file.trim();
      if (trimmed.isNotEmpty && !cleanedFiles.contains(trimmed)) {
        cleanedFiles.add(trimmed);
      }
    }
    final trimmedKey = inlinePrivateKey?.trim();
    return ImportedEndpoint(
      alias: cleanAlias,
      hostname: cleanHost,
      username: cleanUser,
      port: port,
      identityFiles: List.unmodifiable(cleanedFiles),
      inlinePrivateKey: trimmedKey == null || trimmedKey.isEmpty
          ? null
          : trimmedKey,
      inlinePassphrase: inlinePassphrase == null || inlinePassphrase.isEmpty
          ? null
          : inlinePassphrase,
    );
  }
}

/// A parsed service item ready for preview and selective persistence.
///
/// Intentionally relies on object identity for equality so identically named
/// services in different folders can be independently selected.
class ImportedServiceEntry {
  ImportedServiceEntry({
    required this.name,
    required this.source,
    this.endpoint,
    ImportedEndpoint? jump,
    List<ImportedEndpoint>? jumps,
    this.folderPath = const [],
    this.note = '',
    this.tags = const [],
    this.plaintextPassword,
    this.hasEncryptedCredential = false,
    this.issue,
  }) : assert(
         jump == null || jumps == null,
         'Specify either jump or jumps, not both.',
       ),
       jumps = jumps != null
           ? List.unmodifiable(jumps)
           : (jump == null ? const [] : List.unmodifiable([jump]));

  final String name;
  final SshImportSource source;
  final ImportedEndpoint? endpoint;

  /// Ordered jump hosts from outermost (first hop) to innermost.
  final List<ImportedEndpoint> jumps;

  /// Innermost jump host for single-hop backward compatibility.
  ImportedEndpoint? get jump => jumps.isEmpty ? null : jumps.last;

  final List<String> folderPath;
  final String note;
  final List<String> tags;
  final String? plaintextPassword;
  final bool hasEncryptedCredential;
  final ImportedServiceIssue? issue;
}

/// Preview bundle produced by any SSH tool configuration parser.
class SshToolImportPreview {
  const SshToolImportPreview({
    required this.detectedSource,
    required this.entries,
    this.skippedNonSshCount = 0,
    this.hasIgnoredOpenSshSections = false,
    this.hasEncryptedCredentials = false,
    this.hasEncryptedFiles = false,
  });

  final SshImportSource detectedSource;
  final List<ImportedServiceEntry> entries;
  final int skippedNonSshCount;
  final bool hasIgnoredOpenSshSections;
  final bool hasEncryptedCredentials;
  final bool hasEncryptedFiles;

  bool get hasFolderStructure =>
      entries.any((entry) => entry.folderPath.isNotEmpty);

  bool get hasPlaintextPasswords => entries.any(
    (entry) =>
        entry.issue == null &&
        entry.plaintextPassword != null &&
        entry.plaintextPassword!.isNotEmpty,
  );

  int get selectableCount =>
      entries.where((entry) => entry.issue == null).length;
}

class EncryptedImportException implements Exception {
  const EncryptedImportException(this.message);

  final String message;
}
