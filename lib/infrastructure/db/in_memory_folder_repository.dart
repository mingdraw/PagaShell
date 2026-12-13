import '../../domain/entities/folder.dart';
import '../../domain/repositories/folder_repository.dart';
import 'in_memory_repository.dart';

class InMemoryFolderRepository extends InMemoryRepository<Folder>
    implements FolderRepository {
  @override
  Future<void> upsert(Folder folder) async => storeAll([folder]);
}
