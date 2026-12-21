import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/infrastructure/ssh/rust_server_status.dart';
import 'package:pagashell/src/rust/api/server_status.dart' as native;
import 'package:pagashell/src/rust/frb_generated.dart';

void nativeOperationTests(String name, void Function() tests) {
  const library = String.fromEnvironment('PAGASHELL_NATIVE_LIBRARY');
  group(name, () {
    setUpAll(
      () => RustLib.init(externalLibrary: ExternalLibrary.open(library)),
    );
    tearDownAll(RustLib.dispose);
    tests();
  }, skip: library.isEmpty ? '通过 PAGASHELL_NATIVE_LIBRARY 指定原生库' : false);
}

/// 直接使用采集脚本的标准输出，不为测试保存本机进程、端口或磁盘快照。
Future<Uint8List> runLocalCollector(
  String script, [
  List<String> args = const [],
]) async {
  final result = await Process.run('/bin/sh', [
    'rust/src/api/$script.sh',
    ...args,
  ], stdoutEncoding: null).timeout(const Duration(seconds: 10));
  expect(result.exitCode, 0, reason: script);
  return Uint8List.fromList(result.stdout as List<int>);
}

Future<RustServerStatus> parseServerStatus(
  String raw, {
  RustServerStatus? previous,
}) => decodeStatusSample(utf8.encode(raw), previous: previous);

Future<RustServerStatus> decodeStatusSample(
  Uint8List raw, {
  RustServerStatus? previous,
}) async => RustServerStatus.fromNative(
  await native.decodeServerStatus(output: raw, previous: previous?.baseline),
  previous,
);
