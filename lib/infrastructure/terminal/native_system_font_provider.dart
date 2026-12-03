import 'dart:io';

import 'package:flutter/services.dart';

import '../../domain/terminal/system_font_provider.dart';

final class NativeSystemFontProvider implements SystemFontProvider {
  const NativeSystemFontProvider();

  static const _channel = MethodChannel('pagashell/fonts');

  @override
  Future<List<String>> listMonospaceFonts() async {
    final Iterable<String> families;
    try {
      if (Platform.isWindows || Platform.isMacOS) {
        families =
            await _channel.invokeListMethod<String>('listSystemFonts') ?? [];
      } else if (Platform.isLinux) {
        final result = await Process.run('fc-list', [':spacing=100', 'family']);
        if (result.exitCode != 0) return const [];
        families = (result.stdout as String).split(RegExp(r'[,\n]'));
      } else {
        return const [];
      }
    } on MissingPluginException {
      return const [];
    } on PlatformException {
      return const [];
    } on ProcessException {
      return const [];
    }
    final deduplicated = <String, String>{};
    for (final family in families) {
      final name = family.trim();
      if (name.isNotEmpty) {
        deduplicated.putIfAbsent(name.toLowerCase(), () => name);
      }
    }
    final keys = deduplicated.keys.toList()..sort();
    return [for (final key in keys) deduplicated[key]!];
  }
}
