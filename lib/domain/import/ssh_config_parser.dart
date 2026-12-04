import 'dart:convert';

class SshConfigEndpoint {
  const SshConfigEndpoint({
    required this.alias,
    required this.hostname,
    required this.username,
    required this.port,
    required this.identityFiles,
  });

  final String alias;
  final String hostname;
  final String username;
  final int port;
  final List<String> identityFiles;

  String get address {
    final host = hostname.contains(':') ? '[$hostname]' : hostname;
    return '$username@$host:$port';
  }
}

enum SshConfigIssue { invalidEndpoint, unsupportedProxy }

class SshConfigEntry {
  const SshConfigEntry(this.alias, {this.endpoint, this.jump, this.issue});
  final String alias;
  final SshConfigEndpoint? endpoint;
  final SshConfigEndpoint? jump;
  final SshConfigIssue? issue;
}

class SshConfigPreview {
  const SshConfigPreview(this.entries, {required this.hasUnsupportedSections});
  final List<SshConfigEntry> entries;
  final bool hasUnsupportedSections;
}

/// A local preview of the supported ssh_config directives. It neither opens
/// included files nor evaluates Match, ProxyCommand, or shell substitutions.
class SshConfigParser {
  const SshConfigParser({required this.localUsername});

  final String localUsername;
  static final _directive = RegExp(
    r'^([a-z][a-z0-9]*)(?:\s*=\s*|\s+|$)',
    caseSensitive: false,
  );
  static final _literal = RegExp(r'^[^\s\x00-\x1f\x7f@,#/\\%*?!]+$');

  SshConfigPreview parse(String source) {
    final blocks = <_HostBlock>[
      _HostBlock(const ['*']),
    ];
    final aliases = <String, String>{};
    _HostBlock? block = blocks.first;
    var unsupportedSections = false;
    for (final rawLine in const LineSplitter().convert(source)) {
      final line = rawLine.replaceFirst(RegExp(r'^\uFEFF'), '').trimLeft();
      final match = _directive.firstMatch(line);
      if (match == null) continue;
      final name = match[1]!.toLowerCase();
      if (name == 'include' || name == 'match') {
        unsupportedSections = true;
        if (name == 'match') block = null;
        continue;
      }
      if (!const {
        'host',
        'hostname',
        'user',
        'port',
        'identityfile',
        'proxyjump',
        'proxycommand',
      }.contains(name)) {
        continue;
      }
      final arguments = _arguments(line.substring(match.end));
      if (name == 'host') {
        // Even a malformed Host directive starts a new section.
        block = null;
        if (arguments == null || arguments.isEmpty) continue;
        block = _HostBlock(arguments);
        blocks.add(block);
        for (final alias in arguments.where(_literal.hasMatch)) {
          aliases.putIfAbsent(alias.toLowerCase(), () => alias);
        }
        if (blocks.length > 4096 || aliases.length > 1024) {
          throw const FormatException('too many ssh config entries');
        }
      } else if (block != null) {
        // An invalid first value must not remove a configured jump or fall
        // through to a different host or port.
        final value = arguments?.length == 1 ? arguments!.single : '';
        if (name == 'identityfile') {
          if (value.isNotEmpty && value.toLowerCase() != 'none') {
            block.identities.add(value);
          }
        } else {
          block.options.putIfAbsent(
            name == 'proxycommand' || name == 'proxyjump' ? 'proxy' : name,
            () => (name, value),
          );
        }
      }
    }

    final effective = <String, _SshOptions>{};
    _SshOptions optionsFor(String alias) =>
        effective.putIfAbsent(alias.toLowerCase(), () {
          final options = <String, (String, String)>{};
          final identities = <String>{};
          for (final block in blocks) {
            if (!block.matches(alias.toLowerCase())) continue;
            for (final entry in block.options.entries) {
              options.putIfAbsent(entry.key, () => entry.value);
            }
            identities.addAll(block.identities);
          }
          return _SshOptions(options, List.unmodifiable(identities));
        });

    SshConfigEndpoint? endpointFor(
      String alias,
      _SshOptions options, {
      String? username,
      int? port,
    }) {
      var hostname = (options.value('hostname') ?? alias).replaceAll(
        '%h',
        alias,
      );
      if (hostname.startsWith('[') && hostname.endsWith(']')) {
        hostname = hostname.substring(1, hostname.length - 1);
      }
      final user = username ?? options.value('user') ?? localUsername;
      final portValue = options.value('port');
      final resolvedPort =
          port ?? (portValue == null ? 22 : int.tryParse(portValue));
      if (!_literal.hasMatch(hostname) ||
          !_literal.hasMatch(user) ||
          resolvedPort == null ||
          resolvedPort < 1 ||
          resolvedPort > 65535) {
        return null;
      }
      return SshConfigEndpoint(
        alias: alias,
        hostname: hostname,
        username: user,
        port: resolvedPort,
        identityFiles: options.identities,
      );
    }

    SshConfigEntry resolve(String alias) {
      final options = optionsFor(alias);
      final endpoint = endpointFor(alias, options);
      if (endpoint == null) {
        return SshConfigEntry(alias, issue: SshConfigIssue.invalidEndpoint);
      }
      final proxy = options.proxy;
      if (proxy == null) return SshConfigEntry(alias, endpoint: endpoint);
      final jumpSpec = proxy.$1 == 'proxyjump' ? _parseJump(proxy.$2) : null;
      SshConfigEndpoint? jump;
      if (jumpSpec != null &&
          jumpSpec.host.toLowerCase() != alias.toLowerCase()) {
        final jumpAlias = aliases[jumpSpec.host.toLowerCase()] ?? jumpSpec.host;
        final jumpOptions = optionsFor(jumpAlias);
        if (jumpOptions.proxy == null) {
          jump = endpointFor(
            jumpAlias,
            jumpOptions,
            username: jumpSpec.user,
            port: jumpSpec.port,
          );
        }
      }
      return SshConfigEntry(
        alias,
        endpoint: endpoint,
        jump: jump,
        issue: jump == null ? SshConfigIssue.unsupportedProxy : null,
      );
    }

    return SshConfigPreview(
      List.unmodifiable(aliases.values.map(resolve)),
      hasUnsupportedSections: unsupportedSections,
    );
  }

  static ({String host, String? user, int? port})? _parseJump(String value) {
    if (value.isEmpty || value.contains(',')) return null;
    final uri = Uri.tryParse(
      value.startsWith('ssh://') ? value : 'ssh://$value',
    );
    if (uri == null ||
        uri.path.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        !_literal.hasMatch(uri.host) ||
        (uri.userInfo.isNotEmpty && !_literal.hasMatch(uri.userInfo)) ||
        (uri.hasPort && (uri.port < 1 || uri.port > 65535))) {
      return null;
    }
    return (
      host: uri.host,
      user: uri.userInfo.isEmpty ? null : uri.userInfo,
      port: uri.hasPort ? uri.port : null,
    );
  }

  static List<String>? _arguments(String value) {
    final words = <String>[];
    final word = StringBuffer();
    String? quote;
    var started = false;
    for (var i = 0; i < value.length; i++) {
      final char = value[i];
      if (char == '\\' &&
          i + 1 < value.length &&
          const ['\\', '"', "'", '#', ' ', '\t'].contains(value[i + 1])) {
        word.write(value[++i]);
        started = true;
      } else if (char == quote) {
        quote = null;
      } else if (quote == null && (char == '"' || char == "'")) {
        quote = char;
        started = true;
      } else if (quote == null && char == '#') {
        break;
      } else if (quote == null && (char == ' ' || char == '\t')) {
        if (started) words.add(word.toString());
        word.clear();
        started = false;
      } else {
        word.write(char);
        started = true;
      }
    }
    if (quote != null) return null;
    if (started) words.add(word.toString());
    return words;
  }
}

class _HostBlock {
  _HostBlock(List<String> hosts)
    : _patterns = [
        for (final token in hosts)
          (
            token.startsWith('!'),
            (token.startsWith('!') ? token.substring(1) : token).toLowerCase(),
          ),
      ];

  final List<(bool, String)> _patterns;
  final options = <String, (String, String)>{};
  final identities = <String>[];

  static bool _matches(String pattern, String alias) {
    if (pattern == '*') return true;
    var p = 0;
    var a = 0;
    var star = -1;
    var retry = 0;
    while (a < alias.length) {
      if (p < pattern.length && pattern[p] == '*') {
        star = p++;
        retry = a;
      } else if (p < pattern.length &&
          (pattern[p] == '?' || pattern[p] == alias[a])) {
        p++;
        a++;
      } else if (star >= 0) {
        p = star + 1;
        a = ++retry;
      } else {
        return false;
      }
    }
    while (p < pattern.length && pattern[p] == '*') {
      p++;
    }
    return p == pattern.length;
  }

  bool matches(String alias) {
    var included = false;
    for (final (negated, pattern) in _patterns) {
      if (!_matches(pattern, alias)) continue;
      if (negated) return false;
      included = true;
    }
    return included;
  }
}

class _SshOptions {
  const _SshOptions(this.options, this.identities);
  final Map<String, (String, String)> options;
  final List<String> identities;

  String? value(String key) => options[key]?.$2;
  (String, String)? get proxy =>
      value('proxy')?.toLowerCase() == 'none' ? null : options['proxy'];
}
