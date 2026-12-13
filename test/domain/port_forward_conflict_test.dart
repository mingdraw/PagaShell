import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/entities/forward_port.dart';
import 'package:pagashell/domain/forward/port_forward_conflict.dart';

void main() {
  test('多方占用同一端口时按首次出现顺序去重，保留每个端口行且不能修改共享列表', () {
    final conflicts = detectPortForwardConflicts([
      for (final id in ['a', 'b', 'a', 'c', 'd'])
        PortForwardServiceSnapshot(
          hostId: id,
          hostName: 'server-$id',
          ports: const [ForwardPort.local(localPort: 22, targetPort: 22)],
        ),
    ]);
    expect(conflicts.map((c) => c.hostId), ['a', 'b', 'a', 'c', 'd']);
    for (final conflict in conflicts) {
      final other = ['a', 'b', 'c', 'd']..remove(conflict.hostId);
      expect(conflict.conflictingHostIds, other);
      expect(conflict.conflictingHostNames, other.map((id) => 'server-$id'));
      expect(
        () => conflict.conflictingHostIds[0] = 'x',
        throwsUnsupportedError,
      );
      expect(
        () => conflict.conflictingHostNames.clear(),
        throwsUnsupportedError,
      );
      expect(() => conflict.conflictingHostNames[3], throwsRangeError);
    }
  });

  test('检测跨服务本地端口冲突，包含 127.0.0.1 与 0.0.0.0 交叉占用，忽略禁用项与远程转发', () {
    final services = [
      const PortForwardServiceSnapshot(
        hostId: 'svc-a',
        hostName: '生产数据库跳板',
        ports: [
          ForwardPort.local(localPort: 3306, targetPort: 3306),
          ForwardPort.local(localPort: 6379, targetPort: 6379, enabled: false),
          ForwardPort.local(localPort: 8080, targetPort: 80),
          ForwardPort.remote(remotePort: 9000, targetPort: 9000),
        ],
      ),
      const PortForwardServiceSnapshot(
        hostId: 'svc-b',
        hostName: '测试应用机',
        ports: [
          ForwardPort.local(
            localPort: 3306,
            bindHost: ForwardPort.anyBindHost,
            targetPort: 3306,
          ),
          ForwardPort.local(localPort: 6379, targetPort: 6379),
          ForwardPort.local(localPort: 9000, targetPort: 9000),
          ForwardPort.remote(remotePort: 8080, targetPort: 8080),
          ForwardPort.remote(remotePort: 9000, targetPort: 9000),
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

  test('启动前检查仅拦截已被其他运行中服务占用的本地转发端口，远程转发不阻塞启动', () {
    final snapshots = [
      const PortForwardServiceSnapshot(
        hostId: 'svc-a',
        hostName: '生产数据库跳板',
        ports: [
          ForwardPort.local(localPort: 3306, targetPort: 3306),
          ForwardPort.remote(remotePort: 8080, targetPort: 8080),
        ],
        active: true,
      ),
      const PortForwardServiceSnapshot(
        hostId: 'svc-b',
        hostName: '未启动服务',
        ports: [ForwardPort.local(localPort: 5432, targetPort: 5432)],
        active: false,
      ),
    ];

    final blocked = findRunningPortConflict(
      targetHostId: 'svc-c',
      targetPorts: const [ForwardPort.local(localPort: 3306, targetPort: 3306)],
      services: snapshots,
    );
    expect(blocked, isNotNull);
    expect(blocked!.localPort, 3306);
    expect(blocked.occupyingHostId, 'svc-a');
    expect(blocked.occupyingHostName, '生产数据库跳板');

    // 未启动服务的 5432、禁用项的 3306，以及同端口的远程转发均不阻止启动。
    final allowed = findRunningPortConflict(
      targetHostId: 'svc-c',
      targetPorts: const [
        ForwardPort.local(localPort: 5432, targetPort: 5432),
        ForwardPort.local(localPort: 3306, targetPort: 3306, enabled: false),
        ForwardPort.remote(remotePort: 3306, targetPort: 3306),
        ForwardPort.remote(remotePort: 8080, targetPort: 8080),
      ],
      services: snapshots,
    );
    expect(allowed, isNull);
  });
}
