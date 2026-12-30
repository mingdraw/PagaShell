import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/transfer/transfer_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/pagalink.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/ssh/rust_ssh_engine.dart';
import 'package:pagashell/src/rust/api/ssh.dart' as rust;
import 'package:pagashell/src/rust/api/ssh_keys.dart' as keys;
import 'package:pagashell/src/rust/frb_generated.dart';

// 指定 cargo build --lib 生成的库，核验实际 FRB 错误通道。
void main() {
  final library = Platform.environment['PAGASHELL_TEST_NATIVE_LIBRARY'];
  setUpAll(() async {
    if (library != null) {
      await RustLib.init(externalLibrary: ExternalLibrary.open(library));
    }
  });
  tearDownAll(() {
    if (library != null) RustLib.dispose();
  });

  for (final (route, method) in [
    (SftpCopyRoute.relayUnsupported, 'native'),
    (SftpCopyRoute.relayManual, 'pagalink-new'),
    (SftpCopyRoute.relayManual, 'pagalink-replace'),
    (SftpCopyRoute.relayUnsupported, 'reconnect'),
    (SftpCopyRoute.relayUnsupported, 'reconnect-overwrite'),
    if (Platform.environment['PAGASHELL_TEST_LARGE_RELAY'] == '1')
      (SftpCopyRoute.relayUnsupported, 'reconnect-large'),
    if (Platform.isMacOS || Platform.isLinux) ...[
      (SftpCopyRoute.directPush, 'native'),
      (SftpCopyRoute.directPull, 'native'),
      (SftpCopyRoute.directPush, 'ed25519'),
      (SftpCopyRoute.directPush, 'rsa_3072'),
      (SftpCopyRoute.directPush, 'ecdsa_p256'),
      (SftpCopyRoute.directPull, 'agent'),
      (SftpCopyRoute.relayManual, 'manual'),
      (SftpCopyRoute.relayUnreachable, 'disabled'),
      (SftpCopyRoute.directPush, 'password'),
      (SftpCopyRoute.directPull, 'password'),
    ],
  ]) {
    test(
      '真实 Flutter 和 Rust 经 SSH ${route.name} $method 传输并核对接收内容',
      () async {
        final random = Random.secure();
        final secret = base64UrlEncode(
          List.generate(32, (_) => random.nextInt(256)),
        );
        final identity =
            const {'ed25519', 'rsa_3072', 'ecdsa_p256'}.contains(method)
            ? await keys.sshGenerateKeyPair(
                algorithm: method,
                comment: 'fixture',
                passphrase: secret,
              )
            : null;
        final process = await Process.start(
          'cargo',
          [
            'test',
            '--manifest-path',
            'rust/Cargo.toml',
            '--locked',
            'flutter_sftp_copy_fixture',
            '--',
            '--ignored',
            '--nocapture',
          ],
          environment: {
            'PAGASHELL_COPY_FIXTURE_SECRET': secret,
            'PAGASHELL_COPY_FIXTURE_ROUTE': route.name,
            'PAGASHELL_COPY_FIXTURE_LOGIN': identity == null
                ? method
                : 'private',
            if (identity != null)
              'PAGASHELL_COPY_FIXTURE_PUBLIC': identity.publicKeyOpenssh,
          },
        );
        final errors = utf8.decoder.bind(process.stderr).join();
        final ready = Completer<void>();
        late final String agentEndpoint;
        var username = 'fixture';
        final endpoints = <String, (int, String)>{};
        final paths = <String, String>{};
        final marker = RegExp(
          r'COPY_FIXTURE (source|target) (\d+) (SHA256:\S+)(?: (.+))?',
        );
        final output = utf8.decoder
            .bind(process.stdout)
            .transform(const LineSplitter())
            .forEach((line) {
              if (line.startsWith('COPY_USER ')) {
                username =
                    jsonDecode(line.substring('COPY_USER '.length)) as String;
              }
              if (line.startsWith('COPY_AGENT ')) {
                agentEndpoint =
                    jsonDecode(line.substring('COPY_AGENT '.length)) as String;
              }
              if (marker.firstMatch(line) case final match?) {
                endpoints[match[1]!] = (int.parse(match[2]!), match[3]!);
                paths[match[1]!] = match[4] == null
                    ? '/${match[1]}'
                    : jsonDecode(match[4]!) as String;
                if (endpoints.length == 2 && !ready.isCompleted) {
                  ready.complete();
                }
              }
            });
        unawaited(
          output.then((_) async {
            if (!ready.isCompleted) {
              ready.completeError(StateError(await errors));
            }
          }),
        );
        addTearDown(() async {
          final code = await process.exitCode.timeout(
            const Duration(seconds: 5),
            onTimeout: () {
              process.kill();
              return -1;
            },
          );
          expect(code, 0, reason: await errors);
        });
        await ready.future.timeout(const Duration(minutes: 2));
        Future<SshEngineSession> connect(String name) async {
          final (port, fingerprint) = endpoints[name]!;
          final host = Host(
            id: name,
            name: name,
            hostname: '127.0.0.1',
            username: username,
            port: port,
          );
          final credentials = switch ((name, method)) {
            ('target', _) when identity != null => SshCredentials.privateKey(
              identity.privateKeyPem,
              passphrase: secret,
            ),
            ('source', 'agent') => const SshCredentials.agent(),
            _ => SshCredentials.password(secret),
          };
          final engine = RustSshEngine(
            readAgentEndpoint: () async => agentEndpoint,
          );
          Future<bool> verify(SshHostKey key) async =>
              key.fingerprint == fingerprint &&
              key.hostname == host.hostname &&
              key.port == port;
          final session = method.startsWith('pagalink-')
              ? await FileSshRoute().connect(
                  engine,
                  host,
                  credentials,
                  verifyHostKey: verify,
                  cancelled: Completer<void>().future,
                )
              : await engine.connect(host, credentials, verifyHostKey: verify);
          // A loopback port alone must never produce the verified fast badge.
          expect(fileProfile(session), isNull);
          addTearDown(session.close);
          expect(
            (session as RemoteCopySession).passwordUsername,
            credentials.password == null ? null : username,
          );
          return session;
        }

        final source = await connect('source');
        final target = await connect('target');
        if (method.startsWith('reconnect')) {
          final large = method == 'reconnect-large';
          final overwrite = method == 'reconnect-overwrite';
          final queue = TransferController()..registerService('test', 'target');
          addTearDown(() async {
            await queue.cancelSession('test');
            queue.onClose();
          });
          final recoveries = <(SftpCopyInterruption, int)>[];
          final task = queue.startRemoteCopy(
            sessionId: 'test',
            engineSession: target,
            peerSession: source,
            remotePath: paths['target']!,
            copy: RemoteCopy(
              peerId: 'source',
              peerName: 'source',
              ownerName: 'target',
              peerPath: paths['source']!,
              fromPeer: true,
              relayOnly: true,
            ),
            recover: (task, cause, peer, right) async {
              recoveries.add((cause, task.transferred.value));
              if (overwrite) {
                await queue.interruptSession('test');
                await right.close();
                queue.bindSession('test', await connect('target'));
                return;
              }
              await Future.wait([
                queue.interruptSession('test'),
                queue.interruptPeer('test', 'source'),
              ]);
              await Future.wait([peer.close(), right.close()]);
              final (a, b) = await (connect('source'), connect('target')).wait;
              queue.bindPeer('test', 'source', a);
              queue.bindSession('test', b);
            },
          );
          await task.status.stream
              .firstWhere((s) => !s.active)
              .timeout(Duration(seconds: large ? 90 : 40));
          expect(
            task.status.value,
            TransferStatus.done,
            reason: task.error.value,
          );
          expect(task.route.value, SftpCopyRoute.relayManual);
          expect(task.transferred.value, (large ? 186 : 4) * 1024 * 1024 + 77);
          expect(recoveries, hasLength(overwrite ? 2 : 1));
          expect(recoveries.first.$2, inExclusiveRange(0, task.total.value));
          if (overwrite) {
            expect(recoveries.last.$2, greaterThan(recoveries.first.$2));
            expect(recoveries.every((r) => r.$1.reconnectTarget), isTrue);
          }
          expect(queue.tasks.single, same(task));
          return;
        }
        final link = source as RemoteCopySession;
        final mapped = method.startsWith('pagalink-');
        final prepared = mapped
            ? SftpCopyRoute.relayManual
            : await link.prepareCopyTo(target).first;
        expect(prepared, switch (method) {
          'manual' => SftpCopyRoute.directPush,
          'password' => SftpCopyRoute.relayUnreachable,
          _ => route,
        });
        if (prepared.direct) {
          expect(
            await (target as RemoteCopySession).prepareCopyTo(source).first,
            prepared == SftpCopyRoute.directPush
                ? SftpCopyRoute.directPull
                : SftpCopyRoute.directPush,
          );
        }
        final push = route == SftpCopyRoute.directPush;
        final progress = await link
            .copyTo(
              target,
              paths['source']!,
              paths['target']!,
              resume: false,
              relayOnly: mapped || method == 'manual',
              checkpoint: mapped
                  ? SftpCopyCheckpoint(
                      publishReplace: method == 'pagalink-replace',
                    )
                  : null,
              passwordGrant: method == 'password'
                  ? SftpPasswordGrant(
                      owner: push ? target : source,
                      recipient: push ? source : target,
                    )
                  : null,
            )
            .toList();
        expect(progress.first.route, route);
        expect(progress.first.transferred, 0);
        expect(progress.last.route, route);
        expect(progress.last.transferred, 1024 * 1024 + 77);
        expect(progress.last.total, progress.last.transferred);
        // Both client sessions close before the Rust fixture checks every byte.
      },
      timeout: const Timeout(Duration(minutes: 3)),
      skip: library == null
          ? '设置 PAGASHELL_TEST_NATIVE_LIBRARY 后执行真实 FFI 回归'
          : false,
    );
  }

  for (final upload in [true, false]) {
    for (final resume in [true, false]) {
      test(
        '真实 Rust ${upload ? '上传' : '下载'}${resume ? '续传' : '新传'}连接异常在进度流报错，保留原文件',
        () async {
          final directory = await Directory.systemTemp.createTemp(
            'pagashell-transfer-',
          );
          addTearDown(() => directory.delete(recursive: true));
          final file = File('${directory.path}/original.txt');
          await file.writeAsString('original contents');
          final stream = upload
              ? rust.sftpUpload(
                  sessionId: 0,
                  transferId: 100,
                  localPath: file.path,
                  remotePath: '/unused',
                  resume: resume,
                )
              : rust.sftpDownload(
                  sessionId: 0,
                  transferId: 101,
                  localPath: file.path,
                  remotePath: '/unused',
                  resume: resume,
                );
          await expectLater(
            stream,
            emitsInOrder([
              emitsError(
                isA<AnyhowException>().having(
                  (error) => error.message,
                  'message',
                  contains('SSH连接已断开'),
                ),
              ),
              emitsDone,
            ]),
          );
          expect(await file.readAsString(), 'original contents');
        },
        skip: library == null
            ? '设置 PAGASHELL_TEST_NATIVE_LIBRARY 后执行真实 FFI 回归'
            : false,
      );
    }
  }
}
