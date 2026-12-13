import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/proxy/terminal_proxy_command.dart';

void main() {
  test('两种代理面板保留各平台的单行和逐行命令', () {
    const posix = [
      'http_proxy=http://127.0.0.1:8080',
      'https_proxy=http://127.0.0.1:8080',
      'all_proxy=socks5h://127.0.0.1:1080',
    ];
    const powershell = [
      r'$env:HTTP_PROXY="http://127.0.0.1:8080"',
      r'$env:HTTPS_PROXY="http://127.0.0.1:8080"',
      r'$env:ALL_PROXY="socks5h://127.0.0.1:1080"',
    ];
    String? command({required bool windows, required bool multiline}) =>
        terminalProxyCommand(
          windows: windows,
          multiline: multiline,
          httpPort: 8080,
          socksPort: 1080,
        );
    expect(
      command(windows: false, multiline: false),
      'export ${posix.join(' ')}',
    );
    expect(
      command(windows: false, multiline: true),
      'export ${posix.join('\nexport ')}',
    );
    expect(command(windows: true, multiline: false), powershell.join('; '));
    expect(command(windows: true, multiline: true), powershell.join('\n'));
  });

  test('忽略未启用或无效的端口', () {
    expect(terminalProxyCommand(windows: true), isNull);
    expect(
      terminalProxyCommand(windows: false, httpPort: 0, socksPort: 65536),
      isNull,
    );
    expect(
      terminalProxyCommand(windows: false, httpPort: -1, socksPort: 1080),
      'export all_proxy=socks5h://127.0.0.1:1080',
    );
  });
}
