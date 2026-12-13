/// 主机、凭证和目录以 ID 标识，重命名后 ID 保持不变。
abstract interface class NamedEntry {
  String get id;
  String get name;
  int get sortOrder;
}
