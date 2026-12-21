import 'dart:collection';

import '../../domain/ssh/network_ports.dart';
import '../../domain/ssh/process_manager.dart';
import '../../src/rust/api/operation_rows.dart' show RowSelection;
import '../../src/rust/api/port_table.dart' as ports;
import '../../src/rust/api/processes.dart' as native;

/// Flutter only materializes the rows requested by the viewport. A small cache
/// avoids crossing the bridge for each cell and keeps scrolling memory bounded.
class _PagedRows<T> extends ListBase<T> {
  _PagedRows(this.length, this._load);

  // Matches OPERATION_PAGE_SIZE in rust/src/api/operation_rows.rs.
  static const _pageSize = 64;
  static const _maxPages = 4;

  final List<T> Function(int offset) _load;
  final _pages = <int, List<T>>{};

  @override
  final int length;

  @override
  set length(int value) => throw UnsupportedError('只读采样');

  @override
  void operator []=(int index, T value) => throw UnsupportedError('只读采样');

  @override
  T operator [](int index) {
    RangeError.checkValidIndex(index, this);
    final offset = index - index % _pageSize;
    var page = _pages[offset];
    if (page == null) {
      page = _load(offset);
      if (_pages.length >= _maxPages) _pages.remove(_pages.keys.first);
      _pages[offset] = page;
    }
    return page[index - offset];
  }
}

RemoteProcess _process(native.ProcessRecord row) => RemoteProcess(
  pid: row.pid,
  user: row.user,
  name: row.name,
  startedAt: row.startedAt,
  cpuSeconds: row.cpuSeconds,
  cpuPercent: row.cpuPercent,
  memoryBytes: row.memoryBytes,
);

ProcessDetails rustProcessDetails(native.ProcessInformation details) =>
    ProcessDetails(
      process: _process(details.process),
      parentPid: details.parentPid,
      state: details.state,
      nice: details.nice,
      elapsed: details.elapsed,
      memoryPercent: details.process.memoryPercent,
      virtualMemoryBytes: details.virtualMemoryBytes,
      executablePath: details.executablePath,
    );

class RustProcessSnapshot implements IndexedProcessSnapshot {
  RustProcessSnapshot(this.sample);
  final native.ProcessSample sample;

  @override
  double get sampledAtSeconds => sample.sampledAtSeconds;
  @override
  int get memoryTotal => sample.memoryTotal;

  @override
  late final List<RemoteProcess> processes = _PagedRows(
    sample.count,
    (offset) => [
      for (final row in native.processPage(table: sample.table, offset: offset))
        _process(row),
    ],
  );

  late final _original = _usageRows(null, null);
  late final _cpu = _usageRows(false, null);
  late final _memory = _usageRows(true, null);

  @override
  RemoteProcess? lookup(int pid) {
    final row = native.processByPid(table: sample.table, pid: pid);
    return row == null ? null : _process(row);
  }

  @override
  List<ProcessUsage> rows({ProcessSort? order}) => switch (order) {
    null => _original,
    ProcessSort.cpu => _cpu,
    ProcessSort.memory => _memory,
  };

  @override
  Future<List<ProcessUsage>> search(ProcessSort order, String term) async {
    if (term.isEmpty) return rows(order: order);
    final byMemory = order == ProcessSort.memory;
    final matches = await native.processMatches(
      table: sample.table,
      byMemory: byMemory,
      term: term,
    );
    return _usageRows(byMemory, matches);
  }

  List<ProcessUsage> _usageRows(bool? byMemory, RowSelection? matches) =>
      _PagedRows(
        matches?.count ?? sample.count,
        (offset) => [
          for (final row in native.processPage(
            table: sample.table,
            offset: offset,
            byMemory: byMemory,
            indices: matches?.indices,
          ))
            ProcessUsage(
              process: _process(row),
              cpuPercent: row.cpuPercent,
              memoryPercent: row.memoryPercent,
            ),
        ],
      );
}

ports.PortProtocol _protocol(NetworkPortProtocol protocol) =>
    switch (protocol) {
      NetworkPortProtocol.tcp => ports.PortProtocol.tcp,
      NetworkPortProtocol.udp => ports.PortProtocol.udp,
    };

ListeningNetworkPort _port(ports.PortRecord row) => ListeningNetworkPort(
  protocol: switch (row.protocol) {
    ports.PortProtocol.tcp => NetworkPortProtocol.tcp,
    ports.PortProtocol.udp => NetworkPortProtocol.udp,
  },
  port: row.port,
  ownersVerified: row.terminable,
  addresses: List.unmodifiable(
    row.addresses.map(
      (a) => NetworkPortAddress(address: a.address, ipv6: a.ipv6),
    ),
  ),
  processes: List.unmodifiable(
    row.processes.map((p) => NetworkPortProcess(pid: p.pid, name: p.name)),
  ),
);

NetworkPortsSnapshot rustNetworkPorts(ports.PortSample sample) =>
    NetworkPortsSnapshot(ports: _PortRows(sample), limited: sample.limited);

class _PortRows extends _PagedRows<ListeningNetworkPort>
    implements IndexedNetworkPorts {
  _PortRows(this._sample)
    : super(_sample.count, (offset) => _portPage(_sample, offset, null));

  final ports.PortSample _sample;

  @override
  bool get missingOwners => _sample.missingOwners;

  @override
  List<ListeningNetworkPort> group(NetworkPortProtocol protocol, int port) => [
    for (final row in ports.networkPortGroup(
      table: _sample.table,
      protocol: _protocol(protocol),
      port: port,
    ))
      _port(row),
  ];

  @override
  Future<List<ListeningNetworkPort>> select(
    NetworkPortProtocol? protocol,
    String term,
  ) async {
    if (protocol == null && term.isEmpty) return this;
    final matches = await ports.networkPortMatches(
      table: _sample.table,
      protocol: protocol == null ? null : _protocol(protocol),
      term: term,
    );
    return _PagedRows(
      matches.count,
      (offset) => _portPage(_sample, offset, matches),
    );
  }

  static List<ListeningNetworkPort> _portPage(
    ports.PortSample sample,
    int offset,
    RowSelection? selection,
  ) => [
    for (final row in ports.networkPortPage(
      table: sample.table,
      offset: offset,
      indices: selection?.indices,
    ))
      _port(row),
  ];
}
