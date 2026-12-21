import 'dart:convert';

import 'package:flutter/foundation.dart' show compute, visibleForTesting;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

/// 注册 `assets/locales/` 下的语言词表；中文原文作为键，动态值使用 trParams。
class AppTranslations extends Translations {
  static const defaultLocale = Locale('zh', 'CN');
  static const traditionalChineseLocale = Locale('zh', 'TW');
  static const englishLocale = Locale('en', 'US');
  static const supportedLocales = [
    defaultLocale,
    traditionalChineseLocale,
    englishLocale,
  ];
  static Map<String, Map<String, String>>? _catalogs;
  static final _pending = <Locale, Future<void>>{};

  /// 沿用已发布版本的 zh、en；其他语言保留地区以区分中文变体。
  static String languageCodeForLocale(Locale locale) =>
      locale == defaultLocale || locale == englishLocale
      ? locale.languageCode
      : locale.toString();

  static Locale? localeForLanguageCode(String? code) {
    if (code == null) return null;
    final normalized = code.toLowerCase().replaceAll('-', '_');
    final exact = supportedLocales
        .where((locale) => locale.toString().toLowerCase() == normalized)
        .firstOrNull;
    if (exact != null) return exact;
    final parts = normalized.split('_');
    return switch (parts.first) {
      'zh' when parts.contains('hant') => traditionalChineseLocale,
      'zh'
          when !parts.contains('hans') &&
              parts.any(const {'tw', 'hk', 'mo'}.contains) =>
        traditionalChineseLocale,
      'zh' => defaultLocale,
      'en' => englishLocale,
      _ => null,
    };
  }

  /// 首次启动时识别系统繁体中文，其余使用原有的简体中文默认值。
  static Locale initialLocaleForDevice(Locale? deviceLocale) =>
      localeForLanguageCode(deviceLocale?.toLanguageTag()) ==
          traditionalChineseLocale
      ? traditionalChineseLocale
      : defaultLocale;

  /// Prepare all catalogs for consumers that need several languages at once.
  static Future<void> load({Future<String> Function(String)? readAsset}) async {
    final read =
        readAsset ?? (String path) => rootBundle.loadString(path, cache: false);
    final translated = await Future.wait([
      for (final locale in supportedLocales)
        if (locale != defaultLocale) _loadCatalog(locale.toString(), read),
    ]);
    _catalogs = Map.unmodifiable({
      ...Map.fromEntries(translated),
      // GetX 按语言回退时采用最后匹配的词表，zh 仍默认显示简体中文。
      defaultLocale.toString(): Map<String, String>.unmodifiable({
        for (final catalog in translated)
          for (final key in catalog.value.keys) key: key,
      }),
    });
  }

  /// Load only the requested catalog. Simplified Chinese (`zh_CN`) uses
  /// source keys directly, so initial startup skips reading translation JSON.
  static Future<void> prepareLocale(Locale locale) {
    if (locale == defaultLocale) {
      final key = defaultLocale.toString();
      final current = _catalogs;
      if (current == null || !current.containsKey(key)) {
        _catalogs = Map.unmodifiable({
          ...?current,
          key: const <String, String>{},
        });
      }
      return Future<void>.value();
    }
    if (_catalogs?.containsKey(locale.toString()) ?? false) {
      return Future<void>.value();
    }
    return _pending.putIfAbsent(
      locale,
      () => _loadBundleLocale(locale).whenComplete(() {
        _pending.remove(locale);
      }),
    );
  }

  static bool hasLocale(Locale locale) =>
      _catalogs?.containsKey(locale.toString()) ?? false;

  @visibleForTesting
  static void clearCachedCatalogsForTest() {
    assert(_pending.isEmpty);
    _catalogs = null;
  }

  static Future<void> _loadBundleLocale(Locale locale) async {
    final keysOnly = locale == defaultLocale;
    final path = 'assets/locales/${keysOnly ? englishLocale : locale}.json';
    final bytes = await rootBundle.load(path);
    final messages = await compute(_decodeBundle, (bytes, path, keysOnly));
    final current = _catalogs ?? const <String, Map<String, String>>{};
    final defaultKey = defaultLocale.toString();
    final existingDefault = current[defaultKey];
    _catalogs = Map.unmodifiable({
      for (final MapEntry(:key, :value) in current.entries)
        if (key != defaultKey) key: value,
      if (!keysOnly) locale.toString(): messages,
      defaultKey: existingDefault != null && existingDefault.isNotEmpty
          ? existingDefault
          : (keysOnly
                ? messages
                : Map<String, String>.unmodifiable({
                    for (final key in messages.keys) key: key,
                  })),
    });
  }

  static Map<String, String> _decodeBundle((ByteData, String, bool) input) {
    final (data, path, keysOnly) = input;
    final bytes = data.buffer.asUint8List(
      data.offsetInBytes,
      data.lengthInBytes,
    );
    return _parseCatalog(utf8.decode(bytes), path, keysOnly: keysOnly);
  }

  static void registerLoaded() {
    final catalogs = _catalogs;
    if (catalogs == null) return;
    // GetX uses the last catalog for a language if an exact locale is missing.
    Get.translations.remove(defaultLocale.toString());
    Get.addTranslations(catalogs);
  }

  static Future<MapEntry<String, Map<String, String>>> _loadCatalog(
    String locale,
    Future<String> Function(String) readAsset,
  ) async {
    final path = 'assets/locales/$locale.json';
    return MapEntry(locale, _parseCatalog(await readAsset(path), path));
  }

  static Map<String, String> _parseCatalog(
    String data,
    String path, {
    bool keysOnly = false,
  }) {
    final Object? decoded = jsonDecode(data);
    if (decoded is! Map<String, Object?>) {
      throw FormatException('Expected a translation object in $path');
    }
    final messages = <String, String>{};
    for (final MapEntry(:key, :value) in decoded.entries) {
      if (value is! String) {
        throw FormatException(
          'Expected a string translation for "$key" in $path',
        );
      }
      messages[key] = keysOnly ? key : value;
    }
    return Map.unmodifiable(messages);
  }

  static final _dockerTerminalExitCode = RegExp(
    r'^Docker 执行容器终端失败（退出码 (\d+)）$',
  );

  /// 翻译原生错误的已知文案，同时保留动态地址、句柄与底层诊断。
  static String error(String message) {
    final dockerExit = _dockerTerminalExitCode.firstMatch(message);
    if (dockerExit != null) {
      // 兼容已保存在失败页签中的旧版原生错误。
      final reason = switch (dockerExit[1]) {
        '126' => '容器内的 bash 或 sh 无法执行（退出码 126）',
        '127' => '容器内命令未找到，无法启动 bash 或 sh（退出码 127）',
        _ => null,
      };
      if (reason != null) return reason.tr;
      return 'Docker 执行容器终端失败（退出码 @code）'.trParams({'code': dockerExit[1]!});
    }
    final proxyBind = RegExp(r'^无法监听本地代理端口 (\d+)$').firstMatch(message);
    if (proxyBind != null) {
      return '无法监听本地代理端口 @port，请检查端口占用或权限'.trParams({'port': proxyBind[1]!});
    }
    final rdp = RegExp(
      r'^(RDP NLA 认证失败|RDP 会话初始化失败)：([^（）\r\n]+)（([^（）\r\n]+)）$',
    ).firstMatch(message);
    if (rdp != null) {
      return '@stage：@reason（@code）'.trParams({
        'stage': rdp[1]!.tr,
        'reason': rdp[2]!.tr,
        'code': rdp[3]!,
      });
    }
    final bind = RegExp(r'^无法监听本地端口 (\d+)，请检查端口占用或权限$').firstMatch(message);
    if (bind != null) {
      return '无法监听本地端口 @port，请检查端口占用或权限'.trParams({'port': bind[1]!});
    }
    final forwardDetail = RegExp(r'^本地端口 (\d+) 的目标连接失败：(.+)$')
        .firstMatch(message);
    if (forwardDetail != null) {
      return '本地端口 @port 的目标连接失败：@reason'.trParams({
        'port': forwardDetail[1]!,
        'reason': error(forwardDetail[2]!),
      });
    }
    final forwardOccupied = RegExp(r'^本地端口 (\d+) 已被运行中的服务「(.+)」占用$')
        .firstMatch(message);
    if (forwardOccupied != null) {
      return '本地端口 @port 已被运行中的服务「@service」占用'.trParams({
        'port': forwardOccupied[1]!,
        'service': forwardOccupied[2]!,
      });
    }
    final remoteFailedDetail = RegExp(r'^远程端口 (\d+) 的本地目标连接失败：(.+)$')
        .firstMatch(message);
    if (remoteFailedDetail != null) {
      return '远程端口 @port 的本地目标连接失败：@reason'.trParams({
        'port': remoteFailedDetail[1]!,
        'reason': error(remoteFailedDetail[2]!),
      });
    }
    final remoteFailed = RegExp(r'^远程端口 (\d+) 的本地目标连接失败，请检查本机目标地址和端口$')
        .firstMatch(message);
    if (remoteFailed != null) {
      return '远程端口 @port 的本地目标连接失败，请检查本机目标地址和端口'.trParams({
        'port': remoteFailed[1]!,
      });
    }
    final remoteListen = RegExp(
      r'^无法在远端监听端口 (\d+)，请检查远端端口占用或 SSH 服务器的 AllowTcpForwarding 配置$',
    ).firstMatch(message);
    if (remoteListen != null) {
      return '无法在远端监听端口 @port，请检查远端端口占用或 SSH 服务器的 AllowTcpForwarding 配置'
          .trParams({'port': remoteListen[1]!});
    }
    final remoteTimeout = RegExp(r'^请求远端监听端口 (\d+) 超时$').firstMatch(message);
    if (remoteTimeout != null) {
      return '请求远端监听端口 @port 超时'.trParams({'port': remoteTimeout[1]!});
    }
    final remoteTargetDial = RegExp(r'^无法连接本地目标 (.+) \((.+)\)$')
        .firstMatch(message);
    if (remoteTargetDial != null) {
      return '无法连接本地目标 @target (@reason)'.trParams({
        'target': remoteTargetDial[1]!,
        'reason': remoteTargetDial[2]!,
      });
    }
    final forwardSsh = RegExp(r'^本地端口 (\d+) 的目标连接失败，请检查目标地址、端口和 SSH 转发权限$')
        .firstMatch(message);
    if (forwardSsh != null) {
      return '本地端口 @port 的目标连接失败，请检查目标地址、端口和 SSH 转发权限'.trParams({
        'port': forwardSsh[1]!,
      });
    }
    final remoteKeyExists = RegExp(r'^远端已存在同名密钥文件 ~/.ssh/(.+)，已拒绝覆盖$')
        .firstMatch(message);
    if (remoteKeyExists != null) {
      return '远端已存在同名密钥文件 ~/.ssh/@name，已拒绝覆盖'.trParams({
        'name': remoteKeyExists[1]!,
      });
    }
    for (final prefix in _errorPrefixes) {
      if (message.startsWith(prefix)) {
        return '$prefix@value'.trParams({
          'value': error(message.substring(prefix.length)),
        });
      }
    }
    // anyhow 的错误链以英文冒号分隔，仅翻译词表中已知的上下文。
    final separator = message.indexOf(': ');
    if (separator > 0) {
      final label = message.substring(0, separator);
      if (_catalogs?[defaultLocale.toString()]?.containsKey(label) ?? false) {
        return '${label.tr}: ${error(message.substring(separator + 2))}';
      }
    }
    return message.tr;
  }

  static const _errorPrefixes = [
    'RDP 服务连接失败：',
    'RDP 会话运行失败：',
    'RDP 服务器结束了会话：',
    '连接超时: ',
    '无法连接 ',
    '会话不存在: ',
    '终端未启动或会话不存在: ',
    '删除失败: ',
  ];

  @override
  Map<String, Map<String, String>> get keys =>
      _catalogs ?? (throw StateError('Call AppTranslations.load() first'));
}
