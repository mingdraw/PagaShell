import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/ai/remote_code_schema.dart';
import 'package:pagashell/application/ai/remote_code_tools.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/ssh/agent_ops.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';

import '../support/agent_ssh_fixture.dart';

class _Engine extends Fake implements SshEngine {}

class _Project extends AgentSshFixture {
  final hits = <(String?, String?)>[];
  Future<void> Function(String path)? beforeRead;
  @override
  String fingerprint(String text) =>
      sha256.convert(utf8.encode(text)).toString();

  @override
  Future<void> validateRemoteText(
    String content, {
    required String encoding,
  }) async {
    if (encoding == 'windows-1252' && content.contains('中文')) {
      throw const RemoteFileOpsException(RemoteFileError.invalidEncoding);
    }
  }

  @override
  Future<RemoteTextSnapshot> readRemoteText(
    String path, {
    required bool useSudo,
    String? encoding,
    String? knownSha256,
  }) async {
    hits.add((encoding, knownSha256));
    await beforeRead?.call(path);
    return super.readRemoteText(
      path,
      useSudo: useSudo,
      encoding: encoding,
      knownSha256: knownSha256,
    );
  }
}

void main() {
  late SessionController sessions;
  late RemoteCodeTools code;
  late Session target;
  late _Project project;
  const path = "/work/引号's/src/a.dart";
  const other = '/work/b.dart';
  const host = Host(
    id: 'host',
    name: 'Remote',
    hostname: 'fixture',
    username: 'user',
  );
  const read = RemoteCodeTool.read, bash = RemoteCodeTool.bash;
  const search = RemoteCodeTool.search, replace = RemoteCodeTool.replace;
  const find = RemoteCodeTool.find;
  const edits = [
    {'oldText': 'old', 'newText': 'new'},
  ];
  const one = [
    {'path': path},
  ];
  const both = [
    {'path': path},
    {'path': other},
  ];

  Future<CodeJson> run(RemoteCodeTool tool, CodeJson arguments) =>
      code.run(tool, arguments, target, mcp: true, authorized: () => true);

  setUp(() {
    sessions = SessionController(engine: _Engine());
    code = RemoteCodeTools(true.obs, sessions)..onInit();
    project = _Project()
      ..files.addAll({path: 'old\nsecond\nlast', other: 'old'});
    target = Session(
      id: 'one',
      host: host,
      phase: SessionPhase.ready,
      engineSession: project,
    );
    sessions.sessions.add(target);
  });
  tearDown(() {
    code.onClose();
    sessions.onClose();
  });

  test('分段读取合并同一文件，按原始字节摘要复核，强制刷新失败后不复用旧内容', () async {
    final batch = await run(read, {
      'files': [
        {'path': path, 'max_lines': 1},
        {'path': path, 'start_line': 2},
        {'path': other},
      ],
    });
    final rows = (batch['files']! as List<dynamic>).cast<CodeJson>();
    expect(rows.first['content'], 'old\n');
    expect(rows.first['next_start_line'], 2);
    expect(rows[1]['content'], 'second\nlast');
    expect(rows.last['content'], 'old');
    expect(project.reads, [(path, false), (other, false)]);
    final ranged = await run(read, {'files': both, 'max_lines': 1});
    expect(
      ((ranged['files'] as List<dynamic>).first as CodeJson)['content'],
      'old\n',
    );
    expect(
      (await run(read, {'files': both, 'path': path}))['error'],
      'supply_path_or_files',
    );
    expect((await run(read, {'path': path}))['cached'], true);
    expect(project.reads.length, 2);
    final hash = rows.first['sha256'];
    final verified = await run(read, {'path': path, 'if_sha256': hash});
    expect(project.hits.last, ('utf-8', hash));
    expect(verified['unchanged'], true);
    expect(verified, isNot(contains('content')));
    code.invalidate();
    final cold = await run(read, {'path': path, 'if_sha256': hash});
    expect(project.hits.last, ('utf-8', hash));
    expect(cold['unchanged'], true);
    expect(cold, isNot(contains('bytes')));
    expect((await run(read, {'path': path}))['content'], project.files[path]);
    expect(project.hits.last, ('utf-8', null));
    project.files[path] = 'changed';
    expect(
      (await run(read, {'path': path, 'refresh': true}))['content'],
      'changed',
    );
    project.files.remove(path);
    expect(
      (await run(read, {'path': path, 'refresh': true}))['error'],
      'notFound',
    );
    expect((await run(read, {'path': path}))['error'], 'notFound');
  });

  test('编码参与缓存键，长行和稀疏索引分页不会拆分表情或丢失文本', () async {
    final long = '${'a' * 12999}🙂${'\\' * 8800}\n';
    final source = long + List.generate(270, (index) => '第$index行\n').join();
    project.files[path] = '\uFEFF${source.replaceAll('\n', '\r\n')}';
    var page = await run(read, {'path': path});
    final all = StringBuffer();
    for (var i = 0; i < 20; i++) {
      expect(page['total_lines'], 271);
      expect(jsonEncode(page).length, lessThan(24000));
      final chunk = page['content']! as String;
      expect(utf8.decode(utf8.encode(chunk)), chunk);
      all.write(chunk);
      if (!page.containsKey('next_start_line')) break;
      page = await run(read, {
        'path': path,
        'start_line': page['next_start_line'],
        'start_column': ?page['next_column'],
      });
    }
    expect(all.toString(), source);
    expect(project.reads, hasLength(1));
    expect(
      (await run(read, {
        'path': path,
        'start_line': 257,
        'max_lines': 1,
      }))['content'],
      '第255行\n',
    );
    expect(
      (await run(read, {'path': path, 'start_column': 13001}))['error'],
      'invalid_start_column',
    );
    await run(read, {'path': path, 'encoding': 'gb18030'});
    expect(project.hits.last, ('gb18030', null));
    project.files[other] = '';
    final empty = await run(read, {'path': other});
    expect(empty['total_lines'], 0);
    expect(empty['content'], '');
    expect(empty, isNot(contains('next_start_line')));
  });

  test('参数和路径严格校验，拒绝私钥、凭据、越界目录和非 SSH 连接', () async {
    for (final name in [
      'relative',
      '/work/../path',
      '/work/.git/config',
      '/a/key.pem',
      '/work/.env.dev',
      '/work/.ssh/id_rsa',
      '/proc/self/environ',
      '/work/a\nb',
      '/work/.docker/config.json',
      '/work/.pypirc',
      '/work/.git-credentials',
    ]) {
      expect(
        (await run(read, {'path': name}))['error'],
        'invalid_or_protected_path',
      );
    }
    for (final args in <CodeJson>[
      {'path': path, 'start_line': 0},
      {'files': []},
      {'path': path, 'use_sudo': true},
      {
        'files': [
          {'path': path, 'arbitrary': true},
        ],
      },
      {'path': path, 'encoding': 'unknown'},
      {'session_id': 'elsewhere', 'path': path},
      {'path': path, 'max_lines': 501},
    ]) {
      expect((await run(read, args))['error'], 'invalid_arguments');
    }
    expect(project.reads, isEmpty);
    project.files[path] = 'db_password=sensitive-test-value\n';
    final blocked = await run(read, {'path': path});
    expect(blocked['error'], 'sensitive');
    expect(jsonEncode(blocked), isNot(contains('sensitive-test-value')));
    for (final service in [
      host.copyWith(moshEnabled: true),
      host.copyWith(serviceType: ServiceType.rdp),
      host.copyWith(serviceType: ServiceType.vnc),
    ]) {
      target = target.copyWith(host: service);
      sessions.sessions[0] = target;
      expect(
        (await run(read, {'path': other}))['error'],
        'disabled_or_disconnected',
      );
    }
    expect(project.reads, hasLength(1));
  });

  test('缓存按实际连接隔离，同 ID 重绑、关闭再开启与写入都会失效', () async {
    await run(read, {'path': path});
    final old = target;
    final next = _Project()..files[path] = 'new connection';
    target = target.copyWith(engineSession: next);
    sessions.sessions[0] = target;
    expect((await run(read, {'path': path}))['content'], 'new connection');
    final stale = await code.run(
      read,
      {'path': path},
      old,
      mcp: true,
      authorized: () => true,
    );
    expect(stale['error'], 'disabled_or_disconnected');
    code.enabled.value = false;
    expect(
      (await run(read, {'path': path}))['error'],
      'disabled_or_disconnected',
    );
    code.enabled.value = true;
    next.files[path] = 'fresh';
    expect((await run(read, {'path': path}))['content'], 'fresh');
    expect(next.reads.length, 2);
    expect(project.reads.length, 1);
  });

  test('搜索与查找走固定 JSON 通道，窗口翻页不重复访问远端，写入后刷新', () async {
    project.onQuery = (handle) {
      final query = jsonDecode(project.queries.last) as CodeJson;
      final first = query['offset']! as int;
      final payload = jsonEncode({
        'more': true,
        'rows': [
          for (var n = first; n < first + 4; n++)
            {
              'path': 'dev/中文$n.dart',
              'line': n + 1,
              'text': 'test$n',
              'context': [
                [1, 'password=fixture-secret'],
              ],
            },
        ],
      });
      handle.emit(
        SshExecEvent(SshExecEventKind.stdout, data: payload.substring(0, 20)),
      );
      handle.emit(
        SshExecEvent(SshExecEventKind.stdout, data: payload.substring(20)),
      );
      handle.finish(code: 0);
    };
    const args = {
      'root': '/work',
      'pattern': r'''it's "$var"''',
      'context': 1,
      'limit': 2,
      'globs': ['**/*.dart', '!build/**'],
    };
    final first = await run(search, args);
    expect(first['next_offset'], 2);
    expect(jsonEncode(first), isNot(contains('fixture-secret')));
    expect(jsonEncode(first), contains('[redacted]'));
    expect(
      (jsonDecode(project.queries.single) as CodeJson)['pattern'],
      args['pattern'],
    );
    expect(project.execs, isEmpty);
    final second = await run(search, {...args, 'offset': 2});
    expect(second['next_offset'], 4);
    expect(second['cached'], true);
    expect(project.queries, hasLength(1));
    expect((await run(search, {...args, 'offset': 4}))['next_offset'], 6);
    expect(project.queries, hasLength(2));
    await run(find, {'root': '/work'});
    await run(find, {'root': '/work', 'limit': 1});
    expect(project.queries, hasLength(3));
    await run(find, {'root': '/work', 'refresh': true});
    expect(project.queries, hasLength(4));
    await run(replace, {'files': one, 'edits': edits, 'dry_run': false});
    await run(find, {'root': '/work'});
    expect(project.queries, hasLength(5));
  });

  test('拦截伪造的相对路径、解释器报错和无效响应，不透出远端错误细节', () async {
    Future<CodeJson> probe(String raw, int exit) {
      project.onQuery = (handle) {
        handle.emit(SshExecEvent(SshExecEventKind.stdout, data: raw));
        handle.emit(
          const SshExecEvent(SshExecEventKind.stderr, data: 'sensitive-test'),
        );
        handle.finish(code: exit);
      };
      return run(find, {'root': '/work'});
    }

    for (final relative in [
      '../x',
      '/usr/src',
      'a//other',
      '.env',
      'a/.git/config',
    ]) {
      final payload = jsonEncode({
        'rows': [
          {'path': relative},
        ],
      });
      expect((await probe(payload, 0))['error'], 'invalid_or_protected_path');
    }
    expect((await probe('', 127))['error'], 'remote_python3_required');
    expect(
      (await probe('{"error":"invalid_regex"}', 0))['error'],
      'invalid_regex',
    );
    expect(
      (await probe('{"error":"sensitive-test"}', 0))['error'],
      'remote_query_failed',
    );
    expect(
      jsonEncode(await probe('oops', 1)),
      isNot(contains('sensitive-test')),
    );
    expect(
      (await probe('{"rows":[],"more":true}', 0))['error'],
      'invalid_response',
    );
  });

  test('替换默认预览，完整预检后逐个写入，保留 BOM 和 CRLF，支持创建文件', () async {
    project.files[path] = '\uFEFFold\r\nold\r\n';
    const all = [
      {
        'oldText': 'old\n',
        'newText': 'new\n',
        'replace_all': true,
        'expected_count': 2,
      },
    ];
    const files = [
      {'path': path, 'edits': all},
      {'path': other, 'edits': edits},
      {
        'path': '/work/new/file',
        'content': 'new file',
        'create_if_missing': true,
        'create_parent_dirs': true,
      },
    ];
    final preview = await run(replace, {'files': files});
    expect(preview['dry_run'], true);
    expect(preview['applied'], 0);
    expect(jsonEncode(preview), contains('diff'));
    expect(project.writes, isEmpty);
    final before = project.files[path];
    final applied = await run(replace, {'files': files, 'dry_run': false});
    expect(applied['applied'], 3);
    expect(project.files[path], '\uFEFFnew\r\nnew\r\n');
    expect(project.files[other], 'new');
    expect(project.files['/work/new/file'], 'new file');
    expect(project.backups.values, contains(before));
    expect(project.writes.every((write) => !write.$2), true);
    expect((await run(read, {'path': path}))['content'], 'new\nnew\n');
  });

  test('批量预检最多并发三个请求，全部通过后才按调用方顺序写入', () async {
    final waiting = List.generate(5, (_) => Completer<void>());
    final files = [
      for (var i = 0; i < 5; i++) {'path': '/work/$i'},
    ];
    for (final file in files) {
      project.files[file['path']!] = 'old';
    }
    final started = <int>[];
    project.beforeRead = (path) {
      final index = int.parse(path.split('/').last);
      started.add(index);
      return waiting[index].future;
    };
    final operation = run(replace, {
      'files': files,
      'edits': edits,
      'dry_run': false,
    });
    await Future<void>.delayed(Duration.zero);
    expect(started, [0, 1, 2]);
    expect(project.writes, isEmpty);
    for (final item in waiting.take(3).toList().reversed) {
      item.complete();
    }
    await Future<void>.delayed(Duration.zero);
    expect(started, [0, 1, 2, 3, 4]);
    expect(project.writes, isEmpty);
    waiting[4].complete();
    waiting[3].complete();
    expect((await operation)['applied'], 5);
    expect(
      project.writes.map((entry) => entry.$1),
      files.map((file) => file['path']),
    );
  });

  test('批量预检遇到歧义、过期内容、保护路径或错误数量时整个批次都不落盘', () async {
    project.files[other] = 'old old';
    Future<Object?> fail(CodeJson args) async =>
        (await run(replace, {'dry_run': false, ...args}))['error'];
    expect(
      await fail({'files': both, 'edits': edits}),
      'unexpected_match_count',
    );
    expect(
      await fail({
        'files': [...one, ...one],
        'edits': edits,
      }),
      'duplicate_path',
    );
    expect(
      await fail({
        'files': [
          {'path': other, 'content': 'new'},
        ],
      }),
      'expected_sha256_required_for_full_overwrite',
    );
    expect(
      await fail({
        'files': [
          {'path': other, 'expected_sha256': '1' * 64, 'content': 'new'},
        ],
      }),
      'conflict',
    );
    expect(
      await fail({
        'files': [
          {'path': '/etc/file', 'edits': edits},
        ],
      }),
      'invalid_edit',
    );
    expect(
      await fail({
        'files': one,
        'edits': [
          {'oldText': 'old', 'newText': 'password=abc'},
        ],
      }),
      'sensitive',
    );
    expect(
      await fail({
        'files': [
          {'path': path, 'edits': edits},
          {
            'path': other,
            'encoding': 'windows-1252',
            'edits': [
              {'oldText': 'old old', 'newText': '中文'},
            ],
          },
        ],
      }),
      'invalidEncoding',
    );
    expect(
      await fail({
        'files': both,
        'edits': [
          {
            'oldText': 'old',
            'newText': 'new',
            'replace_all': true,
            'expected_count': 1,
          },
        ],
      }),
      'unexpected_match_count',
    );
    project.files[other] = 'aaa';
    expect(
      await fail({
        'files': [
          {'path': other},
        ],
        'edits': [
          {'oldText': 'aa', 'newText': 'b'},
        ],
      }),
      'unexpected_match_count',
    );
    expect(project.writes, isEmpty);
    expect(project.files[path], 'old\nsecond\nlast');
    final sha = project.fingerprint('aaa');
    final written = await run(replace, {
      'dry_run': false,
      'files': [
        {'path': other, 'content': 'new', 'expected_sha256': sha},
      ],
    });
    expect(written['applied'], 1);
  });

  test('审批与写入之间出现冲突时保留已经成功的结果并中止后续操作', () async {
    var reviewed = 0;
    final data = await code.run(
      replace,
      {'files': both, 'edits': edits, 'dry_run': false, 'purpose': 'update'},
      target,
      mcp: false,
      authorized: () => true,
      reviewWrite: (change, commit) {
        if (++reviewed == 2) {
          project.files[change.path] = 'changed by another editor';
        }
        return commit();
      },
    );
    expect(data['error'], 'conflict');
    expect(data['applied'], 1);
    expect(data['failed_path'], other);
    expect(jsonEncode(data), contains('backup_path'));
    expect(project.files[other], 'changed by another editor');
    expect(project.files[path], 'new\nsecond\nlast');
  });

  test('Bash 分离命令与带引号的参数，按输出编号翻页不会重跑或跨通道复用', () async {
    final out = '${'a' * 255}🙂${'中文\n' * 6000}';
    project.onExec = (handle) {
      handle.emit(SshExecEvent(SshExecEventKind.stdout, data: out));
      handle.emit(
        const SshExecEvent(
          SshExecEventKind.stderr,
          data: 'password=secret-data\nexit failure\n',
        ),
      );
      handle.finish(code: 2);
    };
    const args = {
      'cwd': "/work/it's",
      'command': r'printf "%s" "$1"',
      'args': ["a'b; whoami", r'$(false)'],
      'timeout_secs': 40,
      'max_output_chars': 256,
    };
    var result = await run(bash, args);
    expect(result['exitCode'], 2);
    expect(result['truncated'], true);
    expect(project.execs.single.timeoutSecs, 40);
    expect(
      project.execs.single.command,
      contains(r"cd '/work/it'\''s' && exec /bin/bash"),
    );
    expect(
      project.execs.single.command,
      endsWith(r"pagashell 'a'\''b; whoami' '$(false)'"),
    );
    final id = result['output_id']! as String;
    final stdout = StringBuffer(), stderr = StringBuffer();
    for (var i = 0; i < 12; i++) {
      stdout.write(result['stdout']);
      stderr.write(result['stderr']);
      if (result['next_offset'] == null) break;
      result = await run(bash, {
        'output_id': id,
        'offset': result['next_offset'],
        'max_output_chars': 3200,
      });
      expect(result['cached'], true);
    }
    expect(stdout.toString(), out);
    expect(stderr.toString(), contains('[redacted]'));
    expect(stderr.toString(), isNot(contains('secret-data')));
    expect(
      (await run(bash, {...args, 'output_id': id}))['error'],
      'separate_command_and_output',
    );
    code.revokeMcp();
    expect((await run(bash, {'output_id': id}))['error'], 'output_expired');
    expect(project.execs, hasLength(1));
  });

  test('连续构建分别保留日志，超长转义输出可直接跳转错误流，关闭开关清除日志', () async {
    project.onExec = (handle) {
      handle.emit(SshExecEvent(SshExecEventKind.stdout, data: '\\' * 18000));
      handle.emit(
        SshExecEvent(
          SshExecEventKind.stderr,
          data: 'error ${project.execs.length}',
        ),
      );
      handle.finish(code: 1);
    };
    const args = {'cwd': '/work', 'command': 'make', 'max_output_chars': 16000};
    final first = await run(bash, args);
    final second = await run(bash, args);
    expect(jsonEncode(first).length, lessThan(24000));
    expect(first['output_id'], isNot(second['output_id']));
    final error = await run(bash, {
      'output_id': first['output_id'],
      'offset': first['stderr_offset'],
    });
    expect(error['stderr'], 'error 1');
    expect(error['stdout'], '');
    code.enabled.value = false;
    code.enabled.value = true;
    expect(
      (await run(bash, {'output_id': second['output_id']}))['error'],
      'output_expired',
    );
    expect(project.execs, hasLength(2));
  });

  test('只允许已授权的后台操作，撤销授权或关闭功能取消正在运行的查询和命令', () async {
    const args = {'cwd': '/work', 'command': 'make'};
    final denied = await code.run(
      bash,
      args,
      target,
      mcp: true,
      authorized: () => false,
    );
    expect(denied['error'], 'disabled_or_disconnected');
    final unreviewed = await code.run(
      bash,
      {...args, 'purpose': 'Build'},
      target,
      mcp: false,
      authorized: () => true,
    );
    expect(unreviewed['error'], 'approval_required');
    expect(
      (await run(bash, {...args, 'command': 'sshpass -p sample'}))['error'],
      'invalid_command_or_credentials',
    );
    expect(project.execs, isEmpty);
    final exec = run(bash, args);
    expect(project.execs, hasLength(1));
    code.enabled.value = false;
    expect((await exec)['error'], 'interrupted_verify_remote_state');
    expect(project.execs.single.cancels, 1);
    code.enabled.value = true;
    late AgentExecFixture waiting;
    project.onQuery = (handle) => waiting = handle;
    final query = run(find, {'root': '/work'});
    sessions.sessions.clear();
    expect((await query)['error'], 'disabled_or_disconnected');
    expect(waiting.cancels, 1);
  });
}
