import '../../../domain/entities/host_tree_item.dart';

/// Still usable for sorting the service tree, but distinguish a dragged
/// service from a gateway or folder in the terminal workspace.
class ServiceTerminalDrag extends HostTreeItem {
  const ServiceTerminalDrag(super.id) : super.host();
}

/// Still usable for sorting the gateway tree, while distinguishing a dragged
/// gateway from a service or folder in the Dynamic Proxy Center.
class GatewayProxyDrag extends HostTreeItem {
  const GatewayProxyDrag(super.id) : super.host();
}
