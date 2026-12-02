import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/entities/forward_port.dart';
import 'package:pagashell/domain/forward/port_forward_conflict.dart';

void main() {
  test('检测跨服务本地端口冲突，包含 127.0.0.1 与 0.0.0.0 交叉占用，并忽略禁用项', () {
    final services = [
      const PortForwardServiceSnapshot(
        hostId: 'svc-a',
        hostName: '生产数据库跳板',
        ports: [
          ForwardPort(localPort: 3306, targetPort: 3306),
          ForwardPort(localPort: 6379, targetPort: 6379, enabled: false),
          ForwardPort(localPort: 8080, targetPort: 80),
        ],
      ),
      const PortForwardServiceSnapshot(
        hostId: 'svc-b',
        hostName: '测试应用机',
        ports: [
          ForwardPort(
            localPort: 3306,
            bindHost: ForwardPort.anyBindHost,
            targetPort: 3306,
          ),
          ForwardPort(localPort: 6379, targetPort: 6379),
          ForwardPort(localPort: 9000, targetPort: 9000),
        ],
      ),
    ];

    final conflicts = detectPortForwardConflicts(services);
    expect(conflicts, hasLength(2));
    expect(countConflictingLocalPorts(conflicts), 1);

    final aConflict = conflicts.singleWhere((c) => c.hostId == 'svc-a');
    expect(aConflict.portIndex, 0);
    expect(aConflict.localPort, 3306);
    expect(aConflict.conflictingHostIds, ['svc-b']);
    expect(aConflict.conflictingHostNames, ['测试应用机']);

    final bConflict = conflicts.singleWhere((c) => c.hostId == 'svc-b');
    expect(bConflict.portIndex, 0);
    expect(bConflict.localPort, 3306);
    expect(bConflict.conflictingHostIds, ['svc-a']);
    expect(bConflict.conflictingHostNames, ['生产数据库跳板']);
  });

  test('启动前检查仅拦截已被其他运行中服务占用的本地端口', () {
    final snapshots = [
      const PortForwardServiceSnapshot(
        hostId: 'svc-a',
        hostName: '生产数据库跳板',
        ports: [ForwardPort(localPort: 3306, targetPort: 3306)],
        active: true,
      ),
      const PortForwardServiceSnapshot(
        hostId: 'svc-b',
        hostName: '未启动服务',
        ports: [ForwardPort(localPort: 5432, targetPort: 5432)],
        active: false,
      ),
    ];

    final blocked = findRunningPortConflict(
      targetHostId: 'svc-c',
      targetPorts: const [ForwardPort(localPort: 3306, targetPort: 3306)],
      services: snapshots,
    );
    expect(blocked, isNotNull);
    expect(blocked!.localPort, 3306);
    expect(blocked.occupyingHostId, 'svc-a');
    expect(blocked.occupyingHostName, '生产数据库跳板');

    // 未启动服务的 5432 不阻止启动，禁用项的 3306 也不阻止启动。
    final allowed = findRunningPortConflict(
      targetHostId: 'svc-c',
      targetPorts: const [
        ForwardPort(localPort: 5432, targetPort: 5432),
        ForwardPort(localPort: 3306, targetPort: 3306, enabled: false),
      ],
      services: snapshots,
    );
    expect(allowed, isNull);
  });
}
