import Foundation
import SystemConfiguration

// The adapter only owns entries appended to a manual proxy's exception list.
// Never copy the proxy endpoint, its credentials or the user's other exceptions.
struct TunProxyExceptions: Codable, Equatable {
  var added: [String]
  var originallyAbsent: Bool

  static func manual(_ values: [String: Any]) -> Bool {
    func enabled(_ key: String) -> Bool { (values[key] as? NSNumber)?.boolValue == true }
    return !enabled("ProxyAutoConfigEnable") && !enabled("ProxyAutoDiscoveryEnable")
      && ["HTTP", "HTTPS", "SOCKS"].contains { enabled("\($0)Enable") }
  }

  static func withdrawn(_ removed: Set<String>, from values: [String: Any]) -> Bool {
    if !manual(values) { return true }
    let published = (values["ExceptionsList"] as? [String] ?? []).map { $0.lowercased() }
    return removed.isDisjoint(with: published)
  }

  static func merge(_ current: [String]?, previous: Self?, requested: [String]) -> ([String]?, Self?) {
    var entries = current ?? []
    let wanted = Set(requested.map { $0.lowercased() })
    var added: [String] = []
    // Never reorder the user's list just because another app appended an entry.
    // Retain ownership only of exact entries we added and can still identify.
    for value in previous?.added ?? [] {
      guard let index = entries.lastIndex(of: value) else { continue }
      if wanted.contains(value.lowercased()) {
        added.append(value)
      } else {
        entries.remove(at: index)
      }
    }
    var present = Set(entries.map { $0.lowercased() })
    for value in requested where present.insert(value.lowercased()).inserted {
      entries.append(value)
      added.append(value)
    }
    let absent = current == nil || (previous?.originallyAbsent ?? false)
    let owned = added.isEmpty ? nil : Self(added: added, originallyAbsent: absent)
    return (entries.isEmpty && absent ? nil : entries, owned)
  }
}

private enum ProxyBypassError: Error { case unavailable }

// Keep the Darwin store alive for the single adapter process. The callback is
// a process-lifetime Rust function. All preference changes stay serialized on
// the control loop, never on SystemConfiguration's dispatch queue.
private var changeStore: SCDynamicStore?
private var onChange: (@convention(c) () -> Void)?

@_cdecl("pagashell_proxy_watch")
func watchProxies(_ callback: @escaping @convention(c) () -> Void) -> Int32 {
  if changeStore != nil { return 0 }
  let keys = ["State:/Network/Global/Proxies", "State:/Network/Global/IPv4", "State:/Network/Global/IPv6"]
  onChange = callback
  guard let store = SCDynamicStoreCreate(nil, "PagaShell TUN" as CFString,
                                        { _, _, _ in onChange?() }, nil),
        SCDynamicStoreSetNotificationKeys(store, keys as CFArray, nil),
        SCDynamicStoreSetDispatchQueue(store, DispatchQueue.global(qos: .utility)) else { return 1 }
  changeStore = store
  return 0
}

struct ProxyBypassJournal {
  typealias Ownership = [String: TunProxyExceptions]
  struct Record: Codable {
    let entries: Ownership
    let needsApply: Bool
  }
  let file: URL

  func load() throws -> Record {
    guard FileManager.default.fileExists(atPath: file.path) else {
      return Record(entries: [:], needsApply: false)
    }
    return try JSONDecoder().decode(Record.self, from: Data(contentsOf: file))
  }

  func publish(_ previous: Record, next: Ownership, changed: Bool,
               commit: () -> Bool, apply: () -> Bool) throws {
    if changed {
      // Cover both sides of a commit if the process exits before ApplyChanges.
      let pending = previous.entries.merging(next) { old, new in
        TunProxyExceptions(added: Array(Set(old.added + new.added)), originallyAbsent: old.originallyAbsent)
      }
      try save(pending, needsApply: true)
      guard commit() else { throw ProxyBypassError.unavailable }
    }
    // A successful commit can leave the disk configuration ahead of configd.
    // Retry publication even if the preferences no longer need editing.
    if changed || previous.needsApply {
      guard apply() else { throw ProxyBypassError.unavailable }
    }
    if changed || previous.needsApply || next != previous.entries { try save(next) }
  }

  // Proxy preferences survive reboot. Keep the recovery record in the
  // protected installation directory, independently of the installed version.
  private func save(_ entries: Ownership, needsApply: Bool = false) throws {
    let temporary = file.path + ".pending"
    _ = unlink(temporary)
    if entries.isEmpty && !needsApply {
      if unlink(file.path) != 0 && errno != ENOENT { throw ProxyBypassError.unavailable }
      return
    }
    let data = try JSONEncoder().encode(Record(entries: entries, needsApply: needsApply))
    let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw ProxyBypassError.unavailable }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { _ = unlink(temporary) }
    try handle.write(contentsOf: data)
    try handle.synchronize()
    try handle.close()
    guard rename(temporary, file.path) == 0 else { throw ProxyBypassError.unavailable }
  }
}

private struct ProxyBypass {
  let journal: ProxyBypassJournal

  func update(_ requested: [String]) throws -> (verify: Bool, removed: Set<String>) {
    let record = try journal.load()
    let previous = record.entries
    if requested.isEmpty && previous.isEmpty && !record.needsApply {
      _ = unlink(journal.file.path + ".pending")
      return (false, [])
    }
    guard let prefs = SCPreferencesCreate(nil, "PagaShell TUN" as CFString, nil),
          SCPreferencesLock(prefs, false) else { throw ProxyBypassError.unavailable }
    defer { SCPreferencesUnlock(prefs) }
    SCPreferencesSynchronize(prefs)
    var active = Set<String>()
    if !requested.isEmpty || !previous.isEmpty {
      guard let store = SCDynamicStoreCreate(nil, "PagaShell TUN" as CFString, nil, nil) else {
        throw ProxyBypassError.unavailable
      }
      for family in ["IPv4", "IPv6"] {
        let key = "State:/Network/Global/\(family)" as CFString
        if let state = SCDynamicStoreCopyValue(store, key) as? [String: Any],
           let primary = state["PrimaryService"] as? String { active.insert(primary) }
      }
    }
    // A VPN or primary service can disappear while configd is switching
    // networks. Keep its ownership until we can inspect its preferences again.
    var next = previous
    var changed = false
    var verify = false
    var removed = Set<String>()
    var retained = Set<String>()
    for id in active.union(previous.keys) {
      guard let service = SCNetworkServiceCopy(prefs, id as CFString),
            let proto = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies),
            var values = SCNetworkProtocolGetConfiguration(proto) as? [String: Any] else { continue }
      guard values["ExceptionsList"] == nil || values["ExceptionsList"] is [String] else {
        throw ProxyBypassError.unavailable
      }
      let applies = active.contains(id) && SCNetworkServiceGetEnabled(service)
        && SCNetworkProtocolGetEnabled(proto) && TunProxyExceptions.manual(values)
      verify = verify || (applies && !requested.isEmpty)
      let current = values["ExceptionsList"] as? [String]
      let (entries, owned) = TunProxyExceptions.merge(
        current, previous: previous[id], requested: applies ? requested : [])
      if applies {
        removed.formUnion((previous[id]?.added ?? []).map { $0.lowercased() })
        retained.formUnion((entries ?? []).map { $0.lowercased() })
      }
      next[id] = owned
      if current != entries {
        values["ExceptionsList"] = entries
        guard SCNetworkProtocolSetConfiguration(proto, values as CFDictionary) else {
          throw ProxyBypassError.unavailable
        }
        changed = true
      }
    }
    try journal.publish(record, next: next, changed: changed,
                        commit: { SCPreferencesCommitChanges(prefs) },
                        apply: { SCPreferencesApplyChanges(prefs) })
    // A manual proxy reported only by the dynamic store must not silently
    // succeed if we could not find the corresponding primary service.
    let check = verify || (!requested.isEmpty && TunProxyExceptions.manual(
      SCDynamicStoreCopyProxies(nil) as? [String: Any] ?? [:]))
    return (check, removed.subtracting(retained))
  }
}

@_cdecl("pagashell_proxy_exceptions")
func proxyExceptions(_ path: UnsafePointer<CChar>, _ json: UnsafePointer<CChar>) -> Int32 {
  autoreleasepool {
    do {
      guard geteuid() == 0 else { throw ProxyBypassError.unavailable }
      // Rust derives this path from the verified installation root. It is
      // never taken from the adapter request or the GUI process.
      let file = URL(fileURLWithPath: String(cString: path))
      let bypass = ProxyBypass(journal: ProxyBypassJournal(file: file))
      let entries = try JSONDecoder().decode([String].self, from: Data(String(cString: json).utf8))
      let result = try bypass.update(entries)
      // The preferences lock is released. Wait for configd to publish
      // withdrawals too, even when the new exception list is empty.
      if !result.removed.isEmpty {
        for _ in 0..<15 {
          if let values = SCDynamicStoreCopyProxies(nil) as? [String: Any],
             TunProxyExceptions.withdrawn(result.removed, from: values) {
            return result.verify ? 2 : 0
          }
          Thread.sleep(forTimeInterval: 0.1)
        }
        return 3
      }
      return result.verify ? 2 : 0
    } catch { return 1 }
  }
}

@_cdecl("pagashell_proxy_exceptions_effective")
func exceptionsEffective(_ json: UnsafePointer<CChar>) -> Int32 {
  autoreleasepool {
    guard let expected = try? JSONDecoder().decode([String].self, from: Data(String(cString: json).utf8)),
          let values = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { return 0 }
    if !TunProxyExceptions.manual(values) { return 1 }
    let active = Set((values["ExceptionsList"] as? [String] ?? []).map { $0.lowercased() })
    return expected.allSatisfy({ active.contains($0.lowercased()) }) ? 1 : 0
  }
}
