import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:collection/collection.dart' show IterableExtension;
import 'package:path/path.dart' as p;

import '../../domain/entities/file_entry.dart';
import '../../domain/entities/local_file_entry.dart';
import '../../domain/repositories/local_file_repository.dart';
import '../../domain/ssh/ssh_engine.dart';
import 'transfer_limiter.dart';

enum DirectoryConflictAction { overwrite, skip, cancel }

typedef DirectoryConflictResolver = Future<DirectoryConflictAction> Function(
  String name,
);
typedef DirectoryAccessRequest = Future<bool> Function(String path);
typedef DirectoryFileScheduler = Stream<SftpTransferProgress> Function(
  Stream<SftpTransferProgress> Function() open,
);

/// 记录目录任务已启动的目标以及实际写入情况，供重试和完成处理使用。
class DirectoryTransferState {
  final Set<String> _started = {};
  final _checkpoints = <String, SftpCopyCheckpoint>{};
  bool _hasCopiedEntries = false;

  bool get hasCopiedEntries => _hasCopiedEntries;
}

Stream<SftpTransferProgress> openSftpFile({
  required SshEngineSession? source,
  required SshEngineSession? destination,
  SftpPasswordGrant? passwordGrant,
  SftpCopyCheckpoint? checkpoint,
  bool relayOnly = false,
  required String sourcePath,
  required String destinationPath,
  required bool resume,
}) {
  if (source != null && destination != null) {
    if (source case final RemoteCopySession peer) {
      return peer.copyTo(
        destination,
        sourcePath,
        destinationPath,
        resume: resume,
        checkpoint: checkpoint,
        passwordGrant: passwordGrant,
        relayOnly: relayOnly,
      );
    }
    return Stream.error(const SshEngineException('当前连接不支持服务间传输'));
  }
  final engine = source ?? destination!;
  if (!resume) {
    return source == null
        ? engine.upload(sourcePath, destinationPath)
        : engine.download(sourcePath, destinationPath);
  }
  if (engine case final ResumableSftpSession resumable) {
    return source == null
        ? resumable.uploadResuming(sourcePath, destinationPath)
        : resumable.downloadResuming(sourcePath, destinationPath);
  }
  return Stream.error(const SshEngineException('当前引擎不支持断点续传，请重新发起传输'));
}

const _remoteScanConcurrency = 8;
const _remoteMkdirConcurrency = 8;

class DirectoryTransferCancelled implements Exception {
  const DirectoryTransferCancelled();
}

class _DirectoryCancellation {
  bool cancelled = false;
  Object? failure;
  StackTrace? failureStack;
  // 值为空表示正在传输，取消时登记同一个清理 Future，防止重入。
  final files = <StreamIterator<SftpTransferProgress>, Future<void>?>{};
  Completer<Never>? _interrupt;

  bool get stopped => cancelled || failure != null;

  void _signal() {
    final pending = _interrupt;
    _interrupt = null;
    pending?.completeError(
      failure ?? const DirectoryTransferCancelled(),
      failureStack,
    );
  }

  void cancel() {
    if (cancelled) return;
    cancelled = true;
    _signal();
  }

  void fail(Object error, StackTrace stack) {
    if (stopped) return;
    failure = error;
    failureStack = stack;
    _signal();
    unawaited(stopFiles());
  }

  void check() {
    if (failure case final error?) {
      Error.throwWithStackTrace(error, failureStack!);
    }
    if (cancelled) throw const DirectoryTransferCancelled();
  }

  Future<void> cancelFile(StreamIterator<SftpTransferProgress> file) {
    if (files[file] case final pending?) return pending;
    final completed = Completer<void>();
    files[file] = completed.future;
    completed.complete(Future<void>.sync(file.cancel));
    return completed.future;
  }

  Future<void> stopFiles() async {
    // 关闭其他传输时保留最初的错误。
    await Future.wait([
      for (final file in files.keys.toList())
        cancelFile(file).catchError((Object _) {}),
    ]);
  }

  /// 只有串行的目录读取和交互请求需要提前唤醒，已结束的请求不再监听取消。
  Future<T> wait<T>(Future<T> operation) async {
    assert(_interrupt == null);
    final interrupt = _interrupt = Completer<Never>();
    try {
      final result = Future.any<T>([operation, interrupt.future]);
      if (stopped) _signal();
      final value = await result;
      check();
      return value;
    } finally {
      _interrupt = null;
    }
  }

  Future<void> writeDirectory(Future<void> Function() write) async {
    check();
    await write();
    check();
  }
}

class const _Entry(
  final String sourcePath,
  final String destinationPath, [
  final int size = 0,
  final int depth = 0,
]);

/// 一个目录对应一个进度流；重试时重新扫描，保留空目录并合并已有目录。
Stream<SftpTransferProgress> transferDirectory({
  required SshEngineSession engine,
  required LocalFileRepository localFiles,
  required String localPath,
  required String remotePath,
  required bool upload,
  DirectoryConflictResolver? onConflict,
  DirectoryAccessRequest? authorizeLocalDirectory,
  DirectoryTransferState? state,
  bool resume = false,
  DirectoryFileScheduler? scheduleFile,
  int maxPendingFiles = 12,
}) => copyDirectory(
  source: upload ? null : engine,
  destination: upload ? engine : null,
  localFiles: localFiles,
  sourcePath: upload ? localPath : remotePath,
  destinationPath: upload ? remotePath : localPath,
  onConflict: onConflict,
  authorizeLocalDirectory: authorizeLocalDirectory,
  state: state,
  resume: resume,
  scheduleFile: scheduleFile,
  maxPendingFiles: maxPendingFiles,
);

/// null 端点表示本机。两端都是远程时，所有路径都使用 POSIX 语义。
Stream<SftpTransferProgress> copyDirectory({
  required SshEngineSession? source,
  required SshEngineSession? destination,
  SftpPasswordGrant? passwordGrant,
  bool relayOnly = false,
  bool staged = false,
  required LocalFileRepository? localFiles,
  required String sourcePath,
  required String destinationPath,
  DirectoryConflictResolver? onConflict,
  DirectoryAccessRequest? authorizeLocalDirectory,
  DirectoryTransferState? state,
  bool resume = false,
  DirectoryFileScheduler? scheduleFile,
  int maxPendingFiles = 12,
}) {
  assert(source != null || destination != null);
  assert(localFiles != null || (source != null && destination != null));
  if (staged &&
      (source == null ||
          destination == null ||
          state == null ||
          passwordGrant != null ||
          !relayOnly)) {
    return Stream.error(const SshEngineException('PagaLink 文件会话不支持服务器间直连'));
  }
  final recovering = resume && source != null && destination != null;
  final scanLimit = recovering ? 1 : _remoteScanConcurrency;
  final mkdirLimit = recovering ? 1 : _remoteMkdirConcurrency;
  final fileLimit = recovering ? 1 : maxPendingFiles;
  final cancellation = _DirectoryCancellation();
  final output = StreamController<SftpTransferProgress>();
  Future<void> run() async {
    Future<List<LocalFileEntry>> listLocal(String path) async {
      try {
        return await cancellation.wait(localFiles!.listDirectory(path));
      } on LocalDirectoryAccessDenied {
        if (authorizeLocalDirectory == null ||
            !await cancellation.wait(authorizeLocalDirectory(path))) {
          rethrow;
        }
        return cancellation.wait(localFiles!.listDirectory(path));
      }
    }

    void validateName(String name) {
      if (name.isEmpty ||
          name == '.' ||
          name == '..' ||
          name.contains('/') ||
          (destination == null && Platform.isWindows && name.contains('\\'))) {
        throw const SshEngineException('文件传输路径无效');
      }
    }

    String targetNameKey(String name) =>
        destination == null && Platform.isWindows ? name.toLowerCase() : name;

    final root = _Entry(sourcePath, destinationPath);
    final directories = <_Entry>[root];
    final files = <_Entry>[];
    var total = 0;
    var transferred = 0;
    SftpCopyRoute? lastRoute;
    SftpTransferProgress progress(String path) => SftpTransferProgress(
      route: lastRoute,
      transferred: transferred,
      total: total,
      currentPath: path,
    );

    // 与文件分块不同，扫描和建目录的进度也是允许订阅者取消的检查点。
    Future<void> report(SftpTransferProgress event) async {
      output.add(event);
      await Future<void>.value();
      cancellation.check();
    }

    await report(progress(root.sourcePath));
    void collectEntries(_Entry directory, List<DirectoryEntry> entries) {
      for (final entry in entries) {
        if (source == null
            ? entry.isSymlink && entry.isDir
            : entry.name == '.' || entry.name == '..') {
          continue;
        }
        if (entry.isSymlink && source != null && destination != null) {
          throw const SshEngineException('服务间传输不支持符号链接');
        }
        validateName(entry.name);
        final _Entry child;
        try {
          child = _Entry(
            source == null
                ? localFiles!.pathOf(directory.sourcePath, entry.name)
                : p.posix.join(directory.sourcePath, entry.name),
            destination == null
                ? localFiles!.pathOf(directory.destinationPath, entry.name)
                : p.posix.join(directory.destinationPath, entry.name),
            math.max(0, entry.size),
            directory.depth + 1,
          );
        } on ArgumentError {
          throw const SshEngineException('文件名包含当前系统不支持的字符');
        }
        if (entry.isDir) {
          directories.add(child);
        } else {
          files.add(child);
          total += child.size;
        }
      }
    }

    // 目录按发现顺序追加，未扫描的尾部就是广度优先队列。
    var cursor = 0;
    while (cursor < directories.length) {
      if (source == null) {
        final directory = directories[cursor++];
        collectEntries(directory, await listLocal(directory.sourcePath));
      } else {
        final end = math.min(cursor + scanLimit, directories.length);
        final batch = directories.sublist(cursor, end);
        cursor = end;
        final results = await cancellation.wait(
          Future.wait([
            for (final directory in batch) source.listDir(directory.sourcePath),
          ]),
        );
        for (var i = 0; i < batch.length; i++) {
          collectEntries(batch[i], results[i]);
        }
      }
      // 大小扫描结束前保持不定进度，并给取消订阅一个检查点。
      await report(
        SftpTransferProgress(
          transferred: 0,
          total: 0,
          currentPath: root.sourcePath,
        ),
      );
    }
    await report(progress(root.sourcePath));

    final targetDirectories = <String, Map<String, bool>>{};
    Future<Map<String, bool>> targetEntries(String directory) async {
      if (targetDirectories[directory] case final entries?) return entries;
      final children = destination == null
          ? await listLocal(directory)
          : await cancellation.wait(destination.listDir(directory));
      return targetDirectories[directory] = {
        for (final entry in children) targetNameKey(entry.name): entry.isDir,
      };
    }

    if (destination == null) {
      final local = localFiles!;
      for (final directory in directories) {
        final target = directory.destinationPath;
        final parent = local.parentOf(target);
        final name = p.basename(target);
        final nameKey = targetNameKey(name);
        final entries = await targetEntries(parent);
        await report(progress(directory.sourcePath));
        if (entries.containsKey(nameKey)) {
          if (!entries[nameKey]!) {
            throw const SshEngineException('目标文件与目录类型不一致');
          }
        } else {
          try {
            await cancellation.writeDirectory(
              () => local.createDirectory(target),
            );
          } on LocalDirectoryAccessDenied catch (error) {
            cancellation.check();
            if (authorizeLocalDirectory == null ||
                !await cancellation.wait(authorizeLocalDirectory(error.path))) {
              rethrow;
            }
            await cancellation.writeDirectory(
              () => local.createDirectory(target),
            );
          }
          state?._hasCopiedEntries = true;
          entries[nameKey] = true;
          targetDirectories[target] = <String, bool>{};
        }
        await report(progress(directory.sourcePath));
      }
    } else {
      // 同级目录共用父目录快照。文件预取失败时留给逐文件检查报告错误。
      Future<void> prefetch(
        Iterable<_Entry> items, {
        bool optional = false,
      }) async {
        final missing = items
            .map((item) => p.posix.dirname(item.destinationPath))
            .where((parent) => !targetDirectories.containsKey(parent))
            .toSet();
        for (final batch in missing.slices(scanLimit)) {
          cancellation.check();
          await cancellation.wait(
            Future.wait(
              batch.map((parent) async {
                try {
                  final entries = await destination.listDir(parent);
                  targetDirectories[parent] = {
                    for (final entry in entries) entry.name: entry.isDir,
                  };
                } on Object {
                  if (!optional) rethrow;
                }
              }),
            ),
          );
        }
      }

      for (final level in directories.splitBetween(
        (a, b) => a.depth != b.depth,
      )) {
        await prefetch(level);
        final missing = <String, _Entry>{};
        for (final directory in level) {
          final target = directory.destinationPath;
          final entries = targetDirectories[p.posix.dirname(target)]!;
          final isDir = entries[p.posix.basename(target)];
          if (isDir == false) throw const SshEngineException('目标文件与目录类型不一致');
          if (isDir == null) missing.putIfAbsent(target, () => directory);
        }
        for (final batch in missing.values.slices(mkdirLimit)) {
          cancellation.check();
          await report(progress(batch.first.sourcePath));
          await Future.wait([
            for (final dir in batch)
              cancellation.writeDirectory(() async {
                final target = dir.destinationPath;
                await destination.createDir(target);
                state?._hasCopiedEntries = true;
                final parent = p.posix.dirname(target);
                targetDirectories[parent]![p.posix.basename(target)] = true;
                targetDirectories[target] = {};
              }),
          ]);
          await report(progress(batch.last.sourcePath));
        }
        if (missing.isEmpty) await report(progress(level.last.sourcePath));
      }
      await prefetch(files, optional: true);
    }

    final schedule =
        scheduleFile ?? TransferLimiter(1).schedule<SftpTransferProgress>;
    final workers = <Future<void>>{};
    Completer<void>? vacancy;

    void emit(String path) {
      if (!cancellation.stopped) output.add(progress(path));
    }

    Future<void> transferOne(
      _Entry file,
      String name,
      Map<String, bool> entries,
      bool resumeFile,
    ) async {
      final target = file.destinationPath;
      var fileSize = file.size;
      int? fileTransferred;
      final current = StreamIterator(
        schedule(() {
          state?._started.add(target);
          return openSftpFile(
            source: source,
            destination: destination,
            checkpoint: source != null && destination != null
                ? state?._checkpoints.putIfAbsent(
                    target,
                    () => SftpCopyCheckpoint(
                      publishReplace: staged ? entries.containsKey(name) : null,
                    ),
                  )
                : null,
            passwordGrant: passwordGrant,
            relayOnly: relayOnly,
            sourcePath: file.sourcePath,
            destinationPath: target,
            resume: resumeFile,
          );
        }),
      );
      cancellation.files[current] = null;
      var ended = false;
      try {
        // StreamIterator.cancel 会让正在等待的 moveNext 返回 false。
        // 每块进度再监听一次取消会让回调一直累积到整个目录结束。
        while (await current.moveNext()) {
          cancellation.check();
          final event = current.current;
          lastRoute = event.route ?? lastRoute;
          if (event.verifying) {
            output.add(
              SftpTransferProgress(
                transferred: event.transferred,
                total: event.total,
                currentPath: file.sourcePath,
                verifying: true,
              ),
            );
            continue;
          }
          if (event.total != fileSize) {
            total += event.total - fileSize;
            fileSize = event.total;
          }
          transferred += event.transferred - (fileTransferred ?? 0);
          fileTransferred = event.transferred;
          emit(file.sourcePath);
        }
        cancellation.check();
        ended = true;
        if (fileTransferred == null || fileTransferred < fileSize) {
          throw const SshEngineException('传输未完成，请检查连接后重试');
        }
        state?._hasCopiedEntries = true;
        state?._checkpoints.remove(target);
        entries[name] = false;
        emit(file.sourcePath);
      } on Object catch (error, stack) {
        cancellation.fail(error, stack);
      } finally {
        if (!ended) {
          try {
            await cancellation.cancelFile(current);
          } on Object catch (error, stack) {
            cancellation.fail(error, stack);
          }
        }
        unawaited(cancellation.files.remove(current));
      }
    }

    try {
      for (final file in files) {
        cancellation.check();
        final target = file.destinationPath;
        final parent = destination != null
            ? p.posix.dirname(target)
            : localFiles!.parentOf(target);
        final name = destination != null
            ? p.posix.basename(target)
            : p.basename(target);
        final nameKey = targetNameKey(name);
        final entries = await targetEntries(parent);
        cancellation.check();
        final resumeFile =
            resume && (state?._started.contains(target) ?? false);
        // A completed publication no longer has a checkpoint. Never issue a
        // second write to its final name when resuming another file.
        if (staged && resumeFile && !state!._checkpoints.containsKey(target)) {
          if (entries[nameKey] != false) {
            throw const SshEngineException('请核对目标文件后重新发起传输');
          }
          transferred += file.size;
          emit(file.sourcePath);
          continue;
        }
        emit(file.sourcePath);
        if (entries.containsKey(nameKey)) {
          if (entries[nameKey]!) {
            throw const SshEngineException('目标文件与目录类型不一致');
          }
          if (!resumeFile) {
            if (onConflict == null) {
              throw const SshEngineException('目标文件已存在');
            }
            final decision = await cancellation.wait(onConflict(name));
            cancellation.check();
            emit(file.sourcePath);
            if (decision == DirectoryConflictAction.cancel) {
              throw const DirectoryTransferCancelled();
            }
            if (decision == DirectoryConflictAction.skip) {
              total -= file.size;
              emit(file.sourcePath);
              continue;
            }
          }
        }
        final worker = transferOne(
          file,
          nameKey,
          entries,
          resumeFile,
        ).catchError(cancellation.fail);
        workers.add(worker);
        unawaited(
          worker.whenComplete(() {
            workers.remove(worker);
            vacancy?.complete();
            vacancy = null;
          }),
        );
        // 只等待下一次空位，避免每个小文件都给尚未结束的大文件注册回调。
        if (workers.length >= fileLimit) {
          await (vacancy = Completer<void>()).future;
        }
      }
    } on Object catch (error, stack) {
      cancellation.fail(error, stack);
    }
    if (cancellation.stopped) await cancellation.stopFiles();
    await Future.wait(workers);
    cancellation.check();
  }

  // 扫描、建目录和并发传输只有一个订阅。取消能唤醒读取和交互，
  // 已发出的目录写入由 run 等待，全部结束后才能交还源目录权限。
  late final Future<void> work;
  output.onListen = () {
    work = run()
        .catchError((Object error, StackTrace stack) {
          if (!cancellation.cancelled) output.addError(error, stack);
        })
        .whenComplete(() => unawaited(output.close()));
  };
  output.onCancel = () async {
    cancellation.cancel();
    await cancellation.stopFiles();
    await work;
  };
  return output.stream;
}
