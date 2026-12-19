import 'dart:convert';

import '../../domain/projects/code_project.dart';
import 'app_database.dart';

class DriftCodeProjectRepository implements CodeProjectRepository {
  DriftCodeProjectRepository(this._db);

  final AppDatabase _db;
  static const key = 'pagacode_projects_v1';

  @override
  Future<List<CodeProject>> read() async {
    final row = await (_db.select(
      _db.appSettings,
    )..where((s) => s.key.equals(key))).getSingleOrNull();
    if (row == null) return const [];
    final data = jsonDecode(row.value) as List<dynamic>;
    final projects = [
      for (final item in data)
        CodeProject.fromJson(item as Map<String, dynamic>),
    ];
    _validate(projects);
    return projects;
  }

  void _validate(List<CodeProject> projects) {
    final ids = <String>{};
    for (final p in projects) {
      p.validate();
      if (!ids.add(p.id)) throw const FormatException('Duplicate project');
    }
  }

  @override
  Future<void> save(List<CodeProject> projects) async {
    _validate(projects);
    await _db
        .into(_db.appSettings)
        .insertOnConflictUpdate(
          AppSettingsCompanion.insert(key: key, value: jsonEncode(projects)),
        );
  }
}
