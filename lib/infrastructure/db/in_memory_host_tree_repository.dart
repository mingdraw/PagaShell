import '../../domain/repositories/host_repository.dart';
import 'in_memory_repository.dart';
import 'stored_host_tree_repository.dart';

class InMemoryHostTreeRepository extends StoredHostTreeRepository
    with InMemoryTreeTransactions {
  InMemoryHostTreeRepository({required super.folders, required this.hosts});

  @override
  final HostRepository hosts;
}
