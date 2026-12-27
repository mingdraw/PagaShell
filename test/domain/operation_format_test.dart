import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/ssh/operation_format.dart';

void main() {
  test('字节按 1024 换算，速率支持小数且最大单位为 TiB', () {
    expect(formatBinaryBytes(0), '0 B');
    expect(formatBinaryBytes(1023), '1023 B');
    expect(formatBinaryBytes(1023.75), '1024 B');
    expect(formatBinaryBytes(1024), '1.0 KiB');
    expect(formatBinaryBytes(1536.5), '1.5 KiB');
    expect(formatBinaryBytes(1 << 20), '1.0 MiB');
    expect(formatBinaryBytes(1 << 30), '1.0 GiB');
    expect(formatBinaryBytes(1 << 50), '1024.0 TiB');
  });

  test('进程名区分大小写并保留路径末尾为空时的原始名称', () {
    expect(processDisplayName('/usr/bin/SSHd'), 'SSHd');
    expect(processDisplayName(' 系统 服务 '), ' 系统 服务 ');
    expect(processDisplayName('/usr/bin/'), '/usr/bin/');
    expect(processDisplayName('/'), '/');
    expect(processDisplayName(''), '');
  });
}
