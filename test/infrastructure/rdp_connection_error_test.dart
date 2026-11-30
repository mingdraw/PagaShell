import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/rdp/rdp_engine.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/ssh/rdp_connection_error.dart';

void main() {
  for (final status in [
    'STATUS_WRONG_PASSWORD / 0xC000006A',
    'STATUS_LOGON_FAILURE / 0xC000006D',
    'SSPI LogonDenied / 0x8009030C',
  ]) {
    test('$status 允许重新输入密码并保留底层原因', () {
      final cause = StateError('native failure');
      final error = rdpConnectionError(
        'RDP NLA 认证失败：Windows 拒绝了登录（$status）\nbacktrace',
        cause: cause,
      );
      expect(error, isA<RdpAuthenticationException>());
      expect(error.cause, same(cause));
      expect(error.message, isNot(contains('backtrace')));
    });
  }

  for (final message in [
    'RDP NLA 认证失败：Windows 拒绝了登录（STATUS_ACCOUNT_LOCKED_OUT / 0xC0000234; SSPI LogonDenied / 0x8009030C）',
    'RDP NLA 认证失败：Windows 拒绝了登录（STATUS_PASSWORD_EXPIRED / 0xC0000071）',
    'RDP NLA 认证失败：Windows 拒绝了登录（STATUS_LOGON_TYPE_NOT_GRANTED / 0xC000015B）',
    'RDP NLA 认证失败：Windows 拒绝了登录（SSPI InvalidToken / 0x80090308）',
    'RDP 会话初始化失败：Windows 拒绝了登录（STATUS_LOGON_FAILURE / 0xC000006D）',
    'RDP TLS 握手失败',
    '无法连接 windows.test:3389',
  ]) {
    test('$message 保留原错误且不提示改密码', () {
      final error = rdpConnectionError(message);
      expect(error, isA<SshEngineException>());
      expect(error, isNot(isA<RdpAuthenticationException>()));
      expect(error.message, message);
    });
  }

  test('保留 RDP 服务端明确返回的图形错误码', () {
    final cause = StateError('native failure');
    for (final code in ['0x0000112E', '0x0000112F']) {
      for (final context in ['', 'RDP 调整分辨率后远端图形异常 ($code): ']) {
        final message =
            'RDP 会话运行失败：${context}RDP 服务器结束了会话：'
            '[RDP specific code]: Graphics subsystem failed ($code)';
        final error = rdpSessionError('$message\nbacktrace', cause: cause);
        expect(error, isA<RdpGraphicsException>());
        expect(error, isNot(isA<RdpResolutionChangeException>()));
        expect(error.message, message);
        expect(error.cause, same(cause));
      }
    }
    for (final message in [
      'RDP 会话运行失败：RDP 服务器结束了会话：graphics subsystem failed (0x0000112F)',
      'RDP 会话运行失败：RDP 服务器结束了会话：[RDP specific code]: other error (0x0000112C)',
      'RDP 会话运行失败：RDP 服务器结束了会话：[Protocol independent error] logged off',
      'RDP 数据接收失败',
    ]) {
      final error = rdpSessionError(message);
      expect(error, isNot(isA<RdpGraphicsException>()));
      expect(error.message, message);
    }
  });

  test('仅将尺寸限制和调整超时归为可在当前会话处理的分辨率错误', () {
    final cause = StateError('native failure');
    for (final message in ['远端不支持所选分辨率，请选择较小的尺寸', 'RDP 分辨率调整超时，请重试']) {
      final error = rdpSessionError('$message\nbacktrace', cause: cause);
      expect(error, isA<RdpResolutionChangeException>());
      expect(error.message, message);
      expect(error.cause, same(cause));
    }
    expect(
      rdpSessionError('RDP 分辨率请求发送失败'),
      isNot(isA<RdpResolutionChangeException>()),
    );
  });

  test('切换数秒后的图形断开保留可复制的协议诊断', () {
    const message =
        'RDP 会话运行失败：RDP 服务器结束了会话：[RDP specific code]: Graphics subsystem failed (0x0000112F) '
        '[RDP-GFX mode=Avc420; caps=0x00080105; codecs=AVC420; size=1366x768; '
        'layout=1366x768@5000ms; reset=4750ms; redraw=none; client-reset=none; drops=1; udp=false]';
    final error = rdpSessionError('$message\nbacktrace');
    expect(error, isA<RdpGraphicsException>());
    expect(error.message, message);
  });
}
