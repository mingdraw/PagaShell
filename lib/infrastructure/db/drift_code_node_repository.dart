import 'dart:convert';

import '../../domain/projects/code_node.dart';
import 'app_database.dart';

class DriftCodeNodeRepository(final AppDatabase _db)
    implements CodeNodeRepository {
  static const key = 'pagacode_nodes_v1';

  @override
  Future<List<CodeNode>> read() async {
    final row = await (_db.select(
      _db.appSettings,
    )..where((s) => s.key.equals(key))).getSingleOrNull();
    if (row == null) return const [];
    final nodes = [
      for (final item in jsonDecode(row.value) as List<dynamic>)
        CodeNode.fromJson(item as Map<String, dynamic>),
    ];
    _validate(nodes);
    return nodes;
  }

  void _validate(List<CodeNode> nodes) {
    final ids = <String>{};
    for (final node in nodes) {
      node.validate();
      if (!ids.add(node.id)) {
        throw const FormatException('Duplicate PagaCode node');
      }
    }
  }

  @override
  Future<void> save(List<CodeNode> nodes) async {
    _validate(nodes);
    await _db
        .into(_db.appSettings)
        .insertOnConflictUpdate(
          AppSettingsCompanion.insert(key: key, value: jsonEncode(nodes)),
        );
  }
}
