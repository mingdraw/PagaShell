import '../../domain/entities/host.dart';
import '../../domain/ssh/host_key.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../../domain/ssh/ssh_public_key.dart';

/// 公钥来源模式：本地保存的 SSH 私钥凭证，或远端 SSH 服务（服务间免密互信）。
enum PublicKeySourceMode { localIdentity, remoteHost }

/// 打开「公钥部署」页签时的预设定位参数（不可变）。
class PublicKeyDeployPreset {
  const PublicKeyDeployPreset({this.mode, this.identityId, this.sourceHostId});

  final PublicKeySourceMode? mode;
  final String? identityId;
  final String? sourceHostId;

  @override
  bool operator ==(Object other) =>
      other is PublicKeyDeployPreset &&
      other.mode == mode &&
      other.identityId == identityId &&
      other.sourceHostId == sourceHostId;

  @override
  int get hashCode => Object.hash(mode, identityId, sourceHostId);
}

/// 单个目标 SSH 服务在公钥部署流程中的阶段状态。
enum TargetDeployPhase {
  pending,
  connecting,
  deploying,
  verifying,
  switchingIdentity,
  deployed,
  alreadyPresent,
  failed,
  cancelled;

  bool get isSuccess => this == deployed || this == alreadyPresent;

  bool get isFinished =>
      this == deployed ||
      this == alreadyPresent ||
      this == failed ||
      this == cancelled;

  bool get isRunning =>
      this == connecting ||
      this == deploying ||
      this == verifying ||
      this == switchingIdentity;
}

/// 单个目标 SSH 服务的公钥部署结果快照（不可变）。
class TargetDeployResult {
  const TargetDeployResult({
    required this.host,
    required this.phase,
    this.deployStatus,
    this.verificationPassed,
    this.verificationError,
    this.switchedToIdentity = false,
    this.switchError,
    this.errorMessage,
    this.effectiveUsername,
  });

  final Host host;
  final TargetDeployPhase phase;
  final PublicKeyDeployStatus? deployStatus;
  final bool? verificationPassed;
  final String? verificationError;
  final bool switchedToIdentity;
  final String? switchError;
  final String? errorMessage;
  final String? effectiveUsername;

  bool get isSuccess => phase.isSuccess;

  bool get isFinished => phase.isFinished;

  bool get hasPostDeployError =>
      verificationPassed == false || switchError != null;

  bool get needsRetry =>
      phase == TargetDeployPhase.failed ||
      phase == TargetDeployPhase.cancelled ||
      hasPostDeployError;

  static const Object _unset = Object();

  TargetDeployResult copyWith({
    Host? host,
    TargetDeployPhase? phase,
    Object? deployStatus = _unset,
    Object? verificationPassed = _unset,
    Object? verificationError = _unset,
    bool? switchedToIdentity,
    Object? switchError = _unset,
    Object? errorMessage = _unset,
    Object? effectiveUsername = _unset,
  }) => TargetDeployResult(
    host: host ?? this.host,
    phase: phase ?? this.phase,
    deployStatus: identical(deployStatus, _unset)
        ? this.deployStatus
        : deployStatus as PublicKeyDeployStatus?,
    verificationPassed: identical(verificationPassed, _unset)
        ? this.verificationPassed
        : verificationPassed as bool?,
    verificationError: identical(verificationError, _unset)
        ? this.verificationError
        : verificationError as String?,
    switchedToIdentity: switchedToIdentity ?? this.switchedToIdentity,
    switchError: identical(switchError, _unset)
        ? this.switchError
        : switchError as String?,
    errorMessage: identical(errorMessage, _unset)
        ? this.errorMessage
        : errorMessage as String?,
    effectiveUsername: identical(effectiveUsername, _unset)
        ? this.effectiveUsername
        : effectiveUsername as String?,
  );
}

/// 主机指纹确认回调：首次连接时由调用方展示核验界面，返回 true 表示信任。
typedef DeployHostKeyPrompter = Future<bool> Function(HostKeyReview review);

/// 缺失已保存凭据时的交互补充回调；返回 null 表示取消当前连接。
typedef DeployCredentialPrompter = Future<SshCredentials?> Function(
  Host host, {
  required bool isGateway,
});
