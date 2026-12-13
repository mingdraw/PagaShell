import '../../domain/repositories/identity_repository.dart';
import 'in_memory_repository.dart';
import 'stored_identity_tree_repository.dart';

class InMemoryIdentityTreeRepository extends StoredIdentityTreeRepository
    with InMemoryTreeTransactions {
  InMemoryIdentityTreeRepository({
    required super.folders,
    required this.identities,
  });

  @override
  final IdentityRepository identities;
}
