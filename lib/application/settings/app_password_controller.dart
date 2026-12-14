import 'package:get/get.dart';

import '../../domain/vault/secret_store.dart';

/// A local startup gate. It never changes the existing vault encryption keys.
class AppPasswordController extends GetxController {
  AppPasswordController({
    required this._store,
    required this._derive,
    required this._verify,
  });

  static const _key = 'pagashell-app-password-v1';
  final SecretStore _store;
  final Future<String> Function({required String password}) _derive;
  final Future<bool> Function({
    required String password,
    required String verifier,
  })
  _verify;
  final enabled = false.obs;
  bool _changing = false;

  Future<bool> requiresUnlock() async {
    final saved = await _store.read(_key);
    enabled.value = saved != null;
    return enabled.value;
  }

  Future<bool> unlock(String password) async {
    final saved = await _store.read(_key);
    if (saved == null) return false;
    return _verify(password: password, verifier: saved);
  }

  /// Re-read the OS record so an older running window cannot replace a newly
  /// enabled password without authenticating.
  Future<bool> change({
    required String current,
    required String? replacement,
  }) async {
    if (_changing) return false;
    _changing = true;
    try {
      final saved = await _store.read(_key);
      enabled.value = saved != null;
      if (saved != null && !await _verify(password: current, verifier: saved)) {
        return false;
      }
      if (replacement == null) {
        if (saved == null) return false;
        await _store.delete(_key);
      } else {
        if (replacement.trim().isEmpty) return false;
        final verifier = await _derive(password: replacement);
        await _store.put(_key, verifier);
      }
      enabled.value = replacement != null;
      return true;
    } finally {
      _changing = false;
    }
  }
}
