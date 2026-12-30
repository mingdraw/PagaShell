import 'dart:async';

import 'package:pagashell/domain/ssh/ssh_engine.dart';

import 'fake_sftp_session.dart';

class FakeRemoteCopySession extends FakeSftpSession
    implements RemoteCopySession {
  FakeRemoteCopySession({super.localFiles});

  @override
  String? passwordUsername;
  final grants = <SftpPasswordGrant?>[];
  final checkpoints = <SftpCopyCheckpoint?>[];
  final preparations = <(SshEngineSession, bool)>[];
  final relayRequests = <bool>[];
  Stream<SftpCopyRoute> Function()? prepare;
  final copies = <(SshEngineSession, String, String, bool)>[];
  SftpCopyRoute route = SftpCopyRoute.directPush;
  Stream<SftpTransferProgress> Function()? openCopy;

  @override
  Stream<SftpCopyRoute> prepareCopyTo(
    SshEngineSession destination, {
    bool refresh = false,
  }) {
    preparations.add((destination, refresh));
    return prepare?.call() ?? Stream.value(route);
  }

  @override
  Stream<SftpTransferProgress> copyTo(
    SshEngineSession destination,
    String sourcePath,
    String destinationPath, {
    required bool resume,
    bool relayOnly = false,
    SftpPasswordGrant? passwordGrant,
    SftpCopyCheckpoint? checkpoint,
  }) {
    checkpoints.add(checkpoint);
    grants.add(passwordGrant);
    relayRequests.add(relayOnly);
    copies.add((destination, sourcePath, destinationPath, resume));
    if (openCopy != null) return openCopy!();
    final source = sourcePath.lastIndexOf('/');
    final size = fs[sourcePath.substring(0, source)]!
        .firstWhere((item) => item.name == sourcePath.substring(source + 1))
        .size;
    final target = destinationPath.lastIndexOf('/');
    final name = destinationPath.substring(target + 1);
    final parent = (destination as FakeSftpSession)
        .fs[destinationPath.substring(0, target)]!;
    parent.removeWhere((entry) => entry.name == name);
    parent.add(SftpDirEntry(name: name, isDir: false, size: size));
    return Stream.value(
      SftpTransferProgress(
        transferred: size,
        total: size,
        route: relayOnly ? SftpCopyRoute.relayManual : route,
      ),
    );
  }
}
