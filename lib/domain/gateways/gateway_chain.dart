import '../entities/host.dart';
import '../ssh/ssh_engine.dart';

/// 跳板网关链路允许的最大级数（含首跳）。
const int maxGatewayChainLength = 5;

/// 按连接顺序解析网关链路（最外层优先：`[firstHop, ..., leafGateway]`）。
///
/// 校验缺失节点、循环引用、最大级数以及 Page 网关仅可作为首跳的约束；
/// 任何不合法链路均抛出 [SshEngineException]。
List<Host> resolveGatewayChain(String gatewayId, Iterable<Host> allGateways) =>
    resolveGatewayChainById(gatewayId, {for (final g in allGateways) g.id: g});

List<Host> resolveGatewayChainById(String gatewayId, Map<String, Host> byId) {
  final leaf = byId[gatewayId];
  if (leaf == null) {
    throw const SshEngineException('所选网关已不存在');
  }
  final reversed = <Host>[];
  final visited = <String>{};
  Host? current = leaf;
  while (current != null) {
    if (!visited.add(current.id)) {
      throw const SshEngineException('网关链路存在循环引用，请检查上级网关配置');
    }
    reversed.add(current);
    final parentId = current.gatewayId;
    if (parentId == null) break;
    final parent = byId[parentId];
    if (parent == null) {
      throw const SshEngineException('网关链路中的上级网关已不存在，请检查网关配置');
    }
    current = parent;
  }
  if (reversed.length > maxGatewayChainLength) {
    throw const SshEngineException('跳板网关链路最多支持 5 级');
  }
  final chain = reversed.reversed.toList(growable: false);
  for (var i = 1; i < chain.length; i++) {
    if (chain[i].gatewayType == GatewayType.page) {
      throw const SshEngineException('Page 网关不支持配置上级网关，仅可作为首跳使用');
    }
  }
  return chain;
}

/// 校验待保存网关 [gateway] 的上级网关配置是否合法。
///
/// 不合法时抛出 [StateError]，涵盖 Page 限制、自引用、上级缺失、循环引用、
/// 链路超过 [maxGatewayChainLength] 以及导致已有子孙网关链路超限。
/// 已从同一快照取得 [descendantDepth] 时，[allGateways] 只需包含上级链。
void validateGatewayParent({
  required Host gateway,
  required Iterable<Host> allGateways,
  int? descendantDepth,
}) {
  final parentId = gateway.gatewayId;
  if (parentId == null) return;
  if (gateway.gatewayType == GatewayType.page) {
    throw StateError('Page 网关不支持配置上级网关，仅可作为首跳使用');
  }
  if (parentId == gateway.id) {
    throw StateError('网关不能将自身设为上级网关');
  }
  final byId = {for (final item in allGateways) item.id: item};
  byId[gateway.id] = gateway;

  final visited = <String>{gateway.id};
  final chainFromLeaf = <Host>[gateway];
  String? currentId = parentId;
  while (currentId != null) {
    if (!visited.add(currentId)) {
      throw StateError('网关链路存在循环引用，请检查上级网关配置');
    }
    final current = byId[currentId];
    if (current == null) {
      throw StateError('所选网关不可用，请检查网关配置');
    }
    chainFromLeaf.add(current);
    currentId = current.gatewayId;
  }
  for (var i = 0; i < chainFromLeaf.length - 1; i++) {
    if (chainFromLeaf[i].gatewayType == GatewayType.page) {
      throw StateError('Page 网关不支持配置上级网关，仅可作为首跳使用');
    }
  }
  final depth = descendantDepth ?? _maxDescendantDepth(gateway.id, byId);
  if (chainFromLeaf.length + depth > maxGatewayChainLength) {
    throw StateError('跳板网关链路最多支持 5 级');
  }
}

/// 用同一索引批量校验路径。循环也一定会耗尽允许的跳数。
bool isValidGatewayPath(
  Host gateway,
  Map<String, Host> byId, {
  String? excludeId,
  int maxHops = maxGatewayChainLength,
}) {
  var current = gateway;
  for (var depth = 1; depth <= maxHops; depth++) {
    if (current.id == excludeId) return false;
    final parentId = current.gatewayId;
    if (parentId == null) return true;
    final parent = byId[parentId];
    if (parent == null || current.gatewayType == GatewayType.page) return false;
    current = parent;
  }
  return false;
}

/// 返回编辑 [editingGatewayId] 时不可选作上级网关的 ID 集合。
///
/// 排除：自身、任何间接/直接依赖自身的子孙网关（避免环路），以及拼接上自身与
/// 最深子孙子树后会超过 [maxGatewayChainLength] 的网关（或链路本身损坏的网关）。
Set<String> disallowedParentGatewayIds({
  required String? editingGatewayId,
  required Iterable<Host> allGateways,
}) {
  final byId = {for (final gateway in allGateways) gateway.id: gateway};
  final subtreeHeight =
      1 +
      (editingGatewayId == null
          ? 0
          : _maxDescendantDepth(editingGatewayId, byId));

  return {
    ?editingGatewayId,
    for (final candidate in byId.values)
      if (!isValidGatewayPath(
        candidate,
        byId,
        excludeId: editingGatewayId,
        maxHops: maxGatewayChainLength - subtreeHeight,
      ))
        candidate.id,
  };
}

typedef GatewayChainDescription = ({String label, String? error});

/// 展示完整的网关链路；链路无效时返回具体原因，避免把残缺链路显示成可用。
GatewayChainDescription describeGatewayChain(
  String gatewayId,
  Iterable<Host> allGateways, {
  bool upstreamOnly = false,
}) => describeGatewayChainById(gatewayId, {
  for (final g in allGateways) g.id: g,
}, upstreamOnly: upstreamOnly);

GatewayChainDescription describeGatewayChainById(
  String gatewayId,
  Map<String, Host> byId, {
  bool upstreamOnly = false,
}) {
  try {
    final chain = resolveGatewayChainById(gatewayId, byId);
    final displayed = upstreamOnly ? chain.take(chain.length - 1) : chain;
    return (label: displayed.map((hop) => hop.name).join(' → '), error: null);
  } on SshEngineException catch (err) {
    return (label: '', error: err.message);
  }
}

/// 将网关按上级优先（拓扑序）排列，供批量导入/恢复使用；存在环路时保持原序附后。
List<Host> sortGatewaysParentsFirst(Iterable<Host> gateways) {
  final list = gateways.toList(growable: false);
  final byId = {for (final gateway in list) gateway.id: gateway};
  final visited = <String>{};
  final visiting = <String>{};
  final ordered = <Host>[];

  void visit(Host gateway) {
    if (visited.contains(gateway.id)) return;
    if (!visiting.add(gateway.id)) return;
    final parentId = gateway.gatewayId;
    if (parentId != null) {
      final parent = byId[parentId];
      if (parent != null) visit(parent);
    }
    visiting.remove(gateway.id);
    if (visited.add(gateway.id)) {
      ordered.add(gateway);
    }
  }

  for (final gateway in list) {
    visit(gateway);
  }
  return ordered;
}

int _maxDescendantDepth(String rootId, Map<String, Host> byId) {
  final childrenByParent = <String, List<String>>{};
  for (final gateway in byId.values) {
    final parentId = gateway.gatewayId;
    if (parentId != null) {
      (childrenByParent[parentId] ??= []).add(gateway.id);
    }
  }
  var maxDepth = 0;
  final visited = <String>{rootId};
  final queue = <(String, int)>[(rootId, 0)];
  for (var i = 0; i < queue.length; i++) {
    final (id, depth) = queue[i];
    if (depth > maxDepth) maxDepth = depth;
    for (final childId in childrenByParent[id] ?? const <String>[]) {
      if (visited.add(childId)) {
        queue.add((childId, depth + 1));
      }
    }
  }
  return maxDepth;
}
