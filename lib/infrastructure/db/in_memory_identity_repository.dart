import '../../domain/entities/identity.dart';
import '../../domain/repositories/host_repository.dart';
import '../../domain/repositories/identity_repository.dart';
import 'in_memory_repository.dart';

class InMemoryIdentityRepository extends InMemoryRepository<Identity>
    implements IdentityRepository {
  InMemoryIdentityRepository({this._services, this._gateways});

  final HostRepository? _services;
  final HostRepository? _gateways;

  @override
  Future<void> upsert(Identity identity) async => storeAll([identity]);

  @override
  Future<bool> isReferenced(String id) async {
    for (final repository in [_services, _gateways]) {
      if (repository != null &&
          (await repository.getAll()).any((host) => host.identityId == id)) {
        return true;
      }
    }
    return false;
  }

  @override
  Future<void> remove(String id) async {
    if (await isReferenced(id)) {
      throw StateError('凭证正在被网关或服务使用，请先修改对应的凭证配置');
    }
    await super.remove(id);
  }
}
