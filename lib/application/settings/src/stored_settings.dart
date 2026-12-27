import 'dart:convert';
import 'dart:math';

import '../../../domain/vault/secret_store.dart';

String newSettingsId() {
  final random = Random.secure();
  return base64UrlEncode(List.generate(18, (_) => random.nextInt(256)));
}

/// 引用在写入保险库前就已落盘。删除失败时保留它，下一次加载或保存再试。
Future<void> cleanPendingSecrets(
  SecretStore? store,
  List<String> pending, {
  required bool Function(String) inUse,
  required Future<void> Function(List<String>) save,
}) async {
  if (store == null || pending.isEmpty) return;
  final remaining = <String>[];
  for (final ref in pending.toSet()) {
    if (inUse(ref)) continue;
    try {
      await store.delete(ref);
    } on Object {
      remaining.add(ref);
    }
  }
  if (remaining.length == pending.length) return;
  try {
    await save(remaining);
  } on Object {
    // 原有待删清单仍在，可在重启后重试。
  }
}
