import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/proxy/system_proxy.dart';
import 'package:pagashell/domain/proxy/upstream_proxy_decoder.dart';

void main() {
  UpstreamProxyConfig? read(
    String protocol,
    num port, {
    required bool daemon,
  }) => decodeUpstreamProxy({
    'https': {'host': '  ::1 ', 'protocol': protocol, 'port': port},
    'bypass': ['  host ', null, '', 1, 'host'],
    'excludeSimpleHostnames': true,
  }, fromDaemon: daemon);

  test('only native adapters accept aliases and mixed-case protocol names', () {
    for (final name in ['https', 'HTTP', 'SOCKS', 'Socks5']) {
      expect(read(name, 1, daemon: true), isNull);
      final native = read(name, 1, daemon: false)!;
      expect(
        native.https!.protocol,
        name.startsWith('S')
            ? UpstreamProxyProtocol.socks5
            : UpstreamProxyProtocol.http,
      );
    }
    expect(read('http', 65535.5, daemon: true)!.https!.port, 65535);
    expect(read('http', 65535.0, daemon: false), isNull);
  });

  test('both sources enforce port bounds and keep immutable bypass order', () {
    for (final daemon in [true, false]) {
      for (final port in [0, -1, 65536]) {
        expect(read('socks5', port, daemon: daemon), isNull);
      }
      final proxy = read('socks5', 65535, daemon: daemon)!;
      expect(proxy.https!.address, '[::1]:65535');
      expect(proxy.bypass, ['host', 'host']);
      expect(proxy.excludeSimpleHostnames, isTrue);
      expect(() => proxy.bypass.add('new'), throwsUnsupportedError);
      expect(
        decodeUpstreamProxy(proxy.toEngineJson(), fromDaemon: true),
        proxy,
      );
    }
  });
}
