import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:math' show Random;
import 'dart:typed_data';

import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import '../../domain/vault/secret_store.dart';
import '../../src/rust/api/desktop.dart';

class RdpBitmapCache {
  RdpBitmapCache(this._secrets);

  static const _keyRef = 'pagashell-rdp-bitmap-cache-key-v1';
  final SecretStore _secrets;
  Future<DesktopBitmapCache?>? _loading;

  Future<DesktopBitmapCache?> config() async {
    if (Platform.environment['PAGASHELL_RDP_BITMAP_CACHE'] != '1') {
      return null;
    }
    return (_loading ??= _load()).timeout(
      const Duration(milliseconds: 350),
      onTimeout: () => null,
    );
  }

  Future<DesktopBitmapCache?> _load() async {
    try {
      final cache = await getApplicationCacheDirectory();
      final saved = await _secrets.read(_keyRef);
      final Uint8List key;
      if (saved == null) {
        final random = Random.secure();
        key = Uint8List.fromList(List.generate(32, (_) => random.nextInt(256)));
        await _secrets.put(_keyRef, base64Encode(key));
      } else {
        key = base64Decode(saved);
        if (key.length != 32) return null;
      }
      return DesktopBitmapCache(
        directory: path.join(cache.path, 'rdp_bitmap_cache'),
        key: key,
      );
    } on Object {
      // The cache is optional. Keychain and filesystem errors never block RDP.
      return null;
    }
  }
}
