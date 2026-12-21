import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show AnyhowException;
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/ssh/network_ports.dart';
import 'package:pagashell/infrastructure/ssh/rust_operation_tables.dart';
import 'package:pagashell/src/rust/api/network_ports.dart' as native;
import 'package:pagashell/src/rust/api/port_table.dart' as ports;

import '../support/native_operations.dart';

const _localPorts = bool.fromEnvironment('PAGASHELL_LOCAL_PORTS_TEST');

void main() => nativeOperationTests('Rust 端口采集', _tests);

void _tests() {
  test('真实原生端口桥接返回明确的关闭原因', () async {
    await expectLater(
      native.sshReadNetworkPorts(sessionId: 0),
      throwsA(
        isA<AnyhowException>().having(
          (error) => error.message,
          'message',
          '网络端口连接已关闭',
        ),
      ),
    );
  });

  test(
    'macOS 真实 lsof 输出完整解析为自有 TCP/UDP 和双栈端口及进程',
    () async {
      final tcp = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(tcp.close);
      final udp = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(udp.close);
      final ipv6 = await ServerSocket.bind(InternetAddress.loopbackIPv6, 0);
      addTearDown(ipv6.close);
      // 与正式采集共用 skip 参数，禁止探测 sudo。
      final result = rustNetworkPorts(
        await ports.decodeNetworkPorts(
          output: await runLocalCollector('network_ports', ['skip']),
        ),
      );
      for (final (number, protocol, host, v6) in [
        (tcp.port, NetworkPortProtocol.tcp, '127.0.0.1', false),
        (udp.port, NetworkPortProtocol.udp, '127.0.0.1', false),
        (ipv6.port, NetworkPortProtocol.tcp, '::1', true),
      ]) {
        final found = result.ports.where(
          (p) =>
              p.port == number &&
              p.protocol == protocol &&
              p.processes.any((process) => process.pid == pid),
        );
        expect(found, isNotEmpty);
        expect(
          found.any(
            (p) => p.addresses.any((a) => a.address == host && a.ipv6 == v6),
          ),
          isTrue,
        );
        expect(found.first.processes.first.name, isNotEmpty);
      }
    },
    skip: !_localPorts || !Platform.isMacOS
        ? '设置 PAGASHELL_LOCAL_PORTS_TEST 和 PAGASHELL_NATIVE_LIBRARY 验证本机采集'
        : false,
  );
}
