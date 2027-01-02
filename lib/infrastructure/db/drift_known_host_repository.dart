import 'package:drift/drift.dart';

import '../../domain/repositories/known_host_repository.dart';
import '../../domain/ssh/host_key.dart';
import 'app_database.dart';

class DriftKnownHostRepository(final AppDatabase _db)
    implements KnownHostRepository, KnownHostChangeSource {
  @override
  Stream<void> get changes =>
      _db.tableUpdates(TableUpdateQuery.onTable(_db.knownHosts)).map((_) {});

  static String _normalize(String hostname, ServerIdentityProtocol protocol) {
    final value = hostname.trim();
    // Node endpoints already normalize the DNS portion. Page Client IDs and
    // SSH gateway IDs before the separator are case-sensitive.
    if (protocol == ServerIdentityProtocol.pagacode &&
        (value.contains('@') || value.contains('/'))) {
      return value;
    }
    return value.toLowerCase();
  }

  static SshHostKey _toEntity(KnownHostRow row) => SshHostKey(
    hostname: row.hostname,
    port: row.port,
    keyType: row.keyType,
    fingerprint: row.fingerprint,
    protocol: ServerIdentityProtocol.values.byName(row.protocol),
  );

  @override
  Future<List<SshHostKey>> listAll() async {
    final rows =
        await (_db.select(_db.knownHosts)..orderBy([
              (row) => OrderingTerm.asc(row.protocol),
              (row) => OrderingTerm.asc(row.hostname),
              (row) => OrderingTerm.asc(row.port),
            ]))
            .get();
    return rows.map(_toEntity).toList(growable: false);
  }

  @override
  Future<SshHostKey?> find(
    String hostname,
    int port, {
    ServerIdentityProtocol protocol = ServerIdentityProtocol.ssh,
  }) async {
    final row =
        await (_db.select(_db.knownHosts)..where(
              (h) =>
                  h.hostname.equals(_normalize(hostname, protocol)) &
                  h.port.equals(port) &
                  h.protocol.equals(protocol.name),
            ))
            .getSingleOrNull();
    return row == null ? null : _toEntity(row);
  }

  @override
  Future<bool> trustIfAbsent(SshHostKey key) => _db.transaction(() async {
    await _db
        .into(_db.knownHosts)
        .insert(
          KnownHostsCompanion.insert(
            hostname: _normalize(key.hostname, key.protocol),
            port: key.port,
            keyType: key.keyType,
            fingerprint: key.fingerprint,
            protocol: Value(key.protocol.name),
          ),
          mode: InsertMode.insertOrIgnore,
        );
    return (await find(
      key.hostname,
      key.port,
      protocol: key.protocol,
    ))!.matches(key);
  });

  @override
  Future<bool> removeIfMatches(SshHostKey key) async =>
      await (_db.delete(_db.knownHosts)..where(
            (h) =>
                h.hostname.equals(_normalize(key.hostname, key.protocol)) &
                h.port.equals(key.port) &
                h.protocol.equals(key.protocol.name) &
                h.keyType.equals(key.keyType) &
                h.fingerprint.equals(key.fingerprint),
          ))
          .go() >
      0;
}
