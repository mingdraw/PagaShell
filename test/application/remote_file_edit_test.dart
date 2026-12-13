import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/ai/ssh_ops_tools.dart';
import 'package:pagashell/domain/ssh/agent_ops.dart';

void main() {
  RemoteFileEdit edit(Map<String, Object?> options) => RemoteFileEdit.parse({
    'path': '/private/etc/app.conf',
    'purpose': 'Tune workers',
    ...options,
  })!;

  test('仅明确缺失且允许创建时返回空快照，受保护路径先重试一次提权读取', () async {
    for (final sudo in [false, true]) {
      final request = edit({
        'content': 'workers=2',
        'use_sudo': sudo,
        'create_if_missing': true,
      });
      final attempts = <bool>[];
      final snapshot = await request.readOriginal((elevated) async {
        attempts.add(elevated);
        throw const RemoteFileOpsException(RemoteFileError.notFound);
      });
      expect(snapshot, isNull);
      expect(attempts, [if (!sudo) false, true]);
      expect(request.sudo, isTrue);
      await expectLater(
        request.readOriginal((_) async => null),
        throwsA(isA<InvalidRemoteEdit>()),
      );
      await expectLater(
        request.readOriginal(
          (_) async =>
              throw const RemoteFileOpsException(RemoteFileError.failed),
        ),
        throwsA(isA<RemoteFileOpsException>()),
      );
    }
  });

  test('普通路径不隐式提权，受保护路径不重试敏感文件错误', () async {
    for (final (path, reason) in [
      ('/home/user/app.conf', RemoteFileError.failed),
      ('/etc/app.conf', RemoteFileError.sensitive),
    ]) {
      final attempts = <bool>[];
      final request = edit({'path': path, 'content': 'workers=2'});
      await expectLater(
        request.readOriginal((elevated) async {
          attempts.add(elevated);
          throw RemoteFileOpsException(reason);
        }),
        throwsA(isA<RemoteFileOpsException>()),
      );
      expect(attempts, [false]);
    }
  });

  test('精确编辑要求 1 至 32 条字符串替换，按顺序匹配，保留原文末尾换行', () {
    final operations = List.generate(
      32,
      (i) => {'oldText': 'n=$i', 'newText': 'n=${i + 1}'},
    );
    final request = edit({'edits': operations});
    final (text, diff) = request.prepare('n=0\n')!;
    expect(text, 'n=32\n');
    expect(diff.toText('config'), contains('-n=0\n+n=32\n'));
    expect(() => request.prepare(null), throwsA(isA<InvalidRemoteEdit>()));
    for (final invalid in [
      <Object?>[],
      [...operations, operations.first],
      [
        {'oldText': 'n', 'newText': 2},
      ],
      [
        {'oldText': 'absent', 'newText': 'x'},
      ],
    ]) {
      expect(
        () => edit({'edits': invalid}).prepare('n=0'),
        throwsA(isA<InvalidRemoteEdit>()),
      );
    }
  });

  test('内容未改动仍检查敏感值，原文和新文本都受保护', () {
    const safe = 'workers=2';
    const sensitive = 'password=redacted';
    expect(edit({'content': safe}).prepare(safe), isNull);
    for (final (original, updated) in [
      (safe, sensitive),
      (sensitive, safe),
      (sensitive, sensitive),
      (safe, 'abc\u0000'),
      (safe, '文' * 700000),
    ]) {
      expect(
        () => edit({'content': updated}).prepare(original),
        throwsA(isA<InvalidRemoteEdit>()),
      );
    }
  });
}
