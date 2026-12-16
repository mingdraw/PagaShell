import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/session/crontab_controller.dart';
import 'package:pagashell/domain/ssh/crontab.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';

const _original = '@daily echo original\n';
const _next = '@hourly echo changed\n';

class _Source implements CrontabSource {
  _Source({this.login = 'ops'});

  final String login;
  int reads = 0;
  int writes = 0;
  String remote = _original;
  Completer<void>? readGate;
  Completer<void>? writeGate;
  Object? readFailure;
  Object? writeFailure;

  CrontabSnapshot get snapshot => CrontabSnapshot(
    content: remote,
    login: login,
    serverTime: DateTime.utc(2026, 4, 1, 3, 45),
    zone: 'UTC +0000',
  );

  @override
  Future<CrontabSnapshot> readCrontab() async {
    reads++;
    final result = snapshot;
    if (readGate case final gate?) await gate.future;
    if (readFailure case final error?) throw error;
    return result;
  }

  @override
  Future<CrontabSnapshot> writeCrontab({
    required String expected,
    required String content,
  }) async {
    writes++;
    if (writeGate case final gate?) await gate.future;
    if (writeFailure case final error?) throw error;
    if (expected != remote) {
      throw const SshEngineException('远端定时任务已变更，请刷新后重新编辑');
    }
    remote = content;
    return snapshot;
  }
}

CrontabController _panel(_Source source, {String endpoint = 'db.example'}) {
  final panel = CrontabController(source, endpoint: endpoint);
  addTearDown(panel.onClose);
  return panel;
}

Future<void> _settle() => Future<void>.delayed(Duration.zero);

Matcher _failure(String message) => throwsA(
  isA<SshEngineException>().having(
    (error) => error.message,
    'message',
    message,
  ),
);

void main() {
  test('面板按需读取，隐藏后重新打开会丢弃过期响应并补读一次', () async {
    final gate = Completer<void>();
    final source = _Source()..readGate = gate;
    final panel = _panel(source);
    await panel.refreshPanel();
    expect(source.reads, 0);
    panel.setEnabled(true);
    panel.setEnabled(false);
    panel.setEnabled(true);
    expect(source.reads, 1);
    expect(panel.loading.value, isTrue);
    expect(panel.canEdit, isFalse);
    source.remote = _next;
    gate.complete();
    await _settle();
    expect(source.reads, 2);
    expect(panel.snapshot.value!.content, _next);
    expect(panel.canEdit, isTrue);
    panel.setEnabled(false);
    expect(panel.canEdit, isFalse);
    await expectLater(
      panel.save(panel.snapshot.value!, _original),
      _failure('定时任务列表已失效，请刷新后重试'),
    );
    expect(source.writes, 0);
  });

  test('相同目标和账号互斥，其他账号可写，完成后远端冲突需刷新', () async {
    final gate = Completer<void>();
    final source = _Source()..writeGate = gate;
    final first = _panel(source)..setEnabled(true);
    final second = _panel(source, endpoint: 'DB.example')..setEnabled(true);
    final other = _panel(_Source(login: 'other'))..setEnabled(true);
    await _settle();
    final base = second.snapshot.value!;
    final pending = first.save(first.snapshot.value!, _next);
    expect(first.busy, isTrue);
    await expectLater(
      second.save(base, ''),
      _failure('其他窗口正在保存此用户的定时任务，请稍后刷新'),
    );
    expect(source.writes, 1);
    await other.save(other.snapshot.value!, '');
    expect(other.snapshot.value!.jobs, isEmpty);
    gate.complete();
    await pending;
    expect(first.snapshot.value!.content, _next);
    expect(first.busy, isFalse);
    await expectLater(second.save(base, ''), _failure('远端定时任务已变更，请刷新后重新编辑'));
    expect(second.canEdit, isFalse);
    await second.refreshPanel();
    expect(second.canEdit, isTrue);
    await expectLater(second.save(base, ''), _failure('定时任务列表已失效，请刷新后重试'));
    await second.save(second.snapshot.value!, '');
    expect(source.remote, isEmpty);
  });

  test('读取失败或写入结果未知时保留原列表，刷新前禁止写入，错误不泄露命令', () async {
    final source = _Source();
    final panel = _panel(source)..setEnabled(true);
    await _settle();
    final base = panel.snapshot.value!;
    source.readFailure = StateError('private diagnostics');
    await panel.refreshPanel();
    expect(panel.error.value, '无法读取定时任务，请检查连接和 crontab 权限');
    expect(panel.snapshot.value, same(base));
    expect(panel.canEdit, isFalse);
    source.readFailure = null;
    await panel.refreshPanel();
    await panel.save(base, _original);
    expect(source.writes, 0);
    source.writeFailure = const FormatException('private command');
    await expectLater(panel.save(base, _next), _failure('定时任务保存结果未确认，请刷新后核对'));
    expect(panel.canEdit, isFalse);
    expect(panel.error.value, '定时任务保存结果未确认，请刷新后核对');
    expect(panel.busy, isFalse);
    source.writeFailure = null;
    await panel.refreshPanel();
    await panel.save(panel.snapshot.value!, _next);
    expect(source.remote, _next);
    expect(panel.error.value, isNull);
  });
}
