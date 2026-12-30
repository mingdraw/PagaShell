import 'dart:async';

import '../entities/file_entry.dart';
import '../entities/forward_port.dart';
import '../entities/host.dart';
import '../entities/identity.dart';
import '../gateways/gateway_chain.dart';
import '../terminal/local_terminal.dart';
import 'host_key.dart';

/// 连接凭据（仅存在于内存，随会话生命周期结束而丢弃）。
///
/// 可来自用户即时输入，或由已保存凭证（Identity + SecretStore）解出。
class SshCredentials {
  const SshCredentials.password(
    String this.password, {
    this.username,
    this.rdpDomain,
  }) : authType = AuthType.password,
       privateKey = null,
       passphrase = null,
       agentFingerprint = null;

  const SshCredentials.privateKey(
    String this.privateKey, {
    this.passphrase,
    this.username,
  }) : authType = AuthType.privateKey,
       password = null,
       agentFingerprint = null,
       rdpDomain = null;

  const SshCredentials.agent({this.username, this.agentFingerprint})
    : authType = AuthType.agent,
      password = null,
      privateKey = null,
      passphrase = null,
      rdpDomain = null;

  final AuthType authType;
  final String? password;
  final String? privateKey;
  final String? passphrase;
  final String? agentFingerprint;

  /// 覆盖主机默认用户名（来自所选凭证）；null 表示使用主机配置的用户名。
  final String? username;

  /// 所选 RDP 凭证的 Windows 域；null 时沿用服务配置。
  final String? rdpDomain;
}

/// 每个目标会话独立建立 SSH 或 Page 网关连接，凭据只在内存中保留。
class SshGateway {
  const SshGateway({
    required this.host,
    required this.credentials,
    this.gateway,
  });

  SshGateway.page({required this.host, required String token})
    : credentials = SshCredentials.password(token),
      gateway = null;

  final Host host;
  final SshCredentials credentials;

  /// 上级跳板网关；null 表示直连此网关。
  final SshGateway? gateway;

  /// 按连接顺序返回完整跳板链路（最外层优先：`[firstHop, ..., this]`）。
  List<SshGateway> get chain {
    final reversed = <SshGateway>[];
    final visitedIds = <String>{};
    SshGateway? current = this;
    while (current != null) {
      if (!visitedIds.add(current.host.id)) {
        throw const SshEngineException('网关链路存在循环引用，请检查上级网关配置');
      }
      reversed.add(current);
      current = current.gateway;
    }
    if (reversed.length > maxGatewayChainLength) {
      throw const SshEngineException('跳板网关链路最多支持 5 级');
    }
    final ordered = reversed.reversed.toList(growable: false);
    for (var i = 1; i < ordered.length; i++) {
      if (ordered[i].host.gatewayType == GatewayType.page) {
        throw const SshEngineException('Page 网关不支持配置上级网关，仅可作为首跳使用');
      }
    }
    return ordered;
  }
}

/// 私钥解析与口令校验；验证时不连接服务器。
abstract interface class PrivateKeyValidator {
  Future<void> validatePrivateKey(String privateKey, {String? passphrase});
}

/// SSH 协议栈的抽象接口。
///
/// 当前实现为 Rust 引擎（russh + russh-sftp，经 flutter_rust_bridge FFI）。
/// 抽象的目的是隔离协议栈依赖、便于测试注入假引擎。
abstract interface class SshEngine {
  /// 建立到 [host] 的连接并完成认证，返回可用的会话句柄。
  ///
  /// 必须在发送凭据前通过 [verifyHostKey]；未提供核验器时拒绝真实连接。
  /// 失败时抛出 [SshEngineException]。
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  });
}

/// SSH is used only for trusted bootstrap. The terminal owns the UDP client.
abstract interface class MoshEngine {
  Future<LocalTerminalProcess> connectMosh(
    Host host,
    SshCredentials credentials, {
    required HostKeyVerifier verifyHostKey,
    required Future<void> cancelled,
    required int cols,
    required int rows,
  });
}

/// 一条已建立的 SSH 会话（同一连接上可承载 shell 与 SFTP）。
abstract interface class SshEngineSession {
  /// 向远端写入用户输入。
  void write(String data);

  /// 通知远端终端尺寸变化。
  void resizeTerminal(int width, int height);

  /// 列出远程目录（SFTP）。
  Future<List<SftpDirEntry>> listDir(String path);

  /// 规范化远程路径（解析 `.`/`..`/符号链接）；传 `.` 可取得家目录。
  Future<String> canonicalize(String path);

  /// 下载远程文件到本地路径，流式返回进度。
  ///
  /// 取消订阅即停止传输；失败或中断保留目标端已写入的文件，失败以错误结束流。
  Stream<SftpTransferProgress> download(String remotePath, String localPath);

  /// 上传本地文件到远程路径，流式返回进度。语义同 [download]。
  Stream<SftpTransferProgress> upload(String localPath, String remotePath);

  /// 创建远程目录。
  Future<void> createDir(String path);

  /// 重命名/移动远程文件或目录。
  Future<void> rename(String oldPath, String newPath);

  /// 删除远程文件或目录（目录递归删除）。
  Future<void> remove(String path, {required bool isDir});

  Future<void> close();
}

/// 可选能力：通过当前 SSH 连接读取交互 shell 的远程目录。
abstract interface class TerminalDirectorySource {
  Future<String?> readTerminalDirectory();
}

/// 可安全续传的 SFTP 引擎；续传前必须校验目标文件已有内容。
abstract interface class ResumableSftpSession {
  Stream<SftpTransferProgress> downloadResuming(
    String remotePath,
    String localPath,
  );

  Stream<SftpTransferProgress> uploadResuming(
    String localPath,
    String remotePath,
  );
}

/// 服务间复制的实际数据路径，直连的发起方向不改变文件的复制方向。
enum SftpCopyRoute {
  directPush,
  directPull,
  relayUnsupported,
  relayUnreachable,
  relayInterrupted,
  relayManual;

  bool get direct => this == directPush || this == directPull;
}

/// 单批复制的单向授权。只绑定当前两条连接，不保留登录秘密或延长会话寿命。
final class SftpPasswordGrant {
  SftpPasswordGrant({
    required SshEngineSession owner,
    required SshEngineSession recipient,
  }) : _owner = WeakReference(owner),
       _recipient = WeakReference(recipient);

  final WeakReference<SshEngineSession> _owner;
  final WeakReference<SshEngineSession> _recipient;

  bool permits(SshEngineSession owner, SshEngineSession recipient) =>
      !identical(owner, recipient) &&
      identical(_owner.target, owner) &&
      identical(_recipient.target, recipient);
}

/// 同一文件任务重连时保留此标识。断点由引擎维护，不使用界面进度或文件长度。
final class SftpCopyCheckpoint {
  SftpCopyCheckpoint({this.publishReplace});

  /// null 保留普通复制。临时文件发布时仅明确选择覆盖才能替换旧文件。
  final bool? publishReplace;
}

abstract interface class RemoteCopySession {
  /// 仅可显式授权的密码登录返回实际用户名。私钥口令不参与密码传递。
  String? get passwordUsername;

  /// 两栏建立后主动登录。方向相对于当前会话，后续断线会通知观察者。
  /// 取消观察不打断正在复制的文件，闲置或任一 SSH 会话关闭时释放直连。
  Stream<SftpCopyRoute> prepareCopyTo(
    SshEngineSession destination, {
    bool refresh = false,
  });

  /// 复用两条已验证的连接，取消订阅时等待写入端收尾。
  Stream<SftpTransferProgress> copyTo(
    SshEngineSession destination,
    String sourcePath,
    String destinationPath, {
    required bool resume,
    bool relayOnly = false,
    SftpPasswordGrant? passwordGrant,
    SftpCopyCheckpoint? checkpoint,
  });
}

/// POSIX mode changes via SFTP SETSTAT, for a single file or directory.
abstract interface class SftpPermissionsSource {
  Future<void> changeMode(String path, int mode);
}

/// SSH 端口转发会话的可选能力，不要求纯终端/SFTP 测试替身实现。
abstract interface class PortForwardSession {
  Stream<PortForwardEvent> startPortForwards(List<ForwardPort> ports);
  Future<void> close();
}

class const PortForwardEvent({
  required final String kind,
  final ForwardPortDirection? direction,
  final int? listenPort,
  final String? message,
});

/// SFTP 传输进度（domain 层数据结构）。
class SftpTransferProgress {
  const SftpTransferProgress({
    required this.transferred,
    required this.total,
    this.currentPath,
    this.verifying = false,
    this.route,
  });

  /// 校验事件的 transferred / total 为已核对字节 / 断点，不能累加到传输进度。
  final bool verifying;
  final SftpCopyRoute? route;
  final int transferred;

  /// 总字节数；0 表示大小未知。
  final int total;

  /// 目录任务当前传输的源文件路径；单文件由任务本身提供固定路径。
  final String? currentPath;

  /// 完成比例（0~1）；大小未知时为 null。
  double? get fraction =>
      total <= 0 ? null : (transferred / total).clamp(0.0, 1.0).toDouble();
}

/// SFTP 目录条目（domain 层数据结构）。
typedef SftpDirEntry = DirectoryEntry;

/// Only these transport failures can resume a server-to-server transfer.
/// A file channel can fail while both authenticated SSH sessions are healthy.
enum SftpCopyInterruption {
  source('源端 SSH 连接已断开，请重试'),
  destination('目标端 SSH 连接已断开，请重试'),
  both('两端 SSH 连接均已断开，请重试'),
  targetUnconfirmed('目标端 SFTP 未确认关闭，请重试'),
  timeout('SFTP 中转等待响应超时，请重试'),
  channel('SFTP 传输通道已中断，请重试'),
  unknown(SshEngineException.connectionClosedMessage);

  const SftpCopyInterruption(this.message);
  final String message;

  bool get sourceClosed => this == source || this == both;
  bool get reconnectTarget =>
      this == destination || this == both || this == targetUnconfirmed;

  static bool temporaryLoginFailure(Object error) {
    if (error is TimeoutException) return true;
    if (error is! SshEngineException || error is HostKeyChangedException) {
      return false;
    }
    return error.isConnectionClosed ||
        error.message.startsWith('连接超时:') ||
        error.message.startsWith('无法连接 ') ||
        error.message == '网关隧道连接超时';
  }

  static SftpCopyInterruption? from(Object error) {
    if (error is! SshEngineException) return null;
    if (error.isConnectionClosed) return unknown;
    for (final cause in values) {
      if (error.message == cause.message) return cause;
    }
    return null;
  }
}

class SshEngineException implements Exception {
  const SshEngineException(this.message, [this.cause]);

  static const connectionClosedMessage = 'SSH连接已断开，请刷新重新连接';
  static const probeTimeoutMessage = 'SFTP 连接探测超时，请重试';
  static const moshChannelsMessage = 'Mosh 模式不支持端口转发、X11 转发和文件传输。';

  SshEngineException.unsupportedChannels(Host host)
    : this(host.moshEnabled ? moshChannelsMessage : '远程桌面服务不支持 SSH 文件传输或端口转发');

  final String message;
  final Object? cause;

  /// 连接句柄已失效；目录不存在或权限不足仍属于普通文件操作错误。
  bool get isConnectionClosed =>
      message == connectionClosedMessage ||
      message == 'Channel send error' ||
      message.startsWith('会话不存在: ');

  @override
  String toString() => 'SshEngineException: $message';
}

/// 连接被拒绝时保留实际变更的端点及旧记录，供用户明确清除后重新核验。
class HostKeyChangedException extends SshEngineException {
  const HostKeyChangedException(this.review, String message) : super(message);

  final HostKeyReview review;
}
