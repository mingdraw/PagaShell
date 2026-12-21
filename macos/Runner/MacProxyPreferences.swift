import Foundation
import Security
import SystemConfiguration

/// SystemConfiguration serializes commits with other network preference writers.
/// Snapshots remain in memory and are restored only while our values still match.
final class MacProxyPreferences {
  enum Failure: Error { case conflict, pacUnsupported, chainLoop, permission, unavailable, upstreamChanged }
  private struct Snapshot {
    let serviceID: String
    let before: [String: Any]?
    let installed: [String: Any]
  }
  private var owner: String?
  private var snapshots: [Snapshot] = []
  private var authorization: AuthorizationRef?
  private var preferences: SCPreferences?
  private static let enableKeys = [
    "HTTPEnable", "HTTPSEnable", "SOCKSEnable", "FTPEnable", "GopherEnable", "RTSPEnable",
    "ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable",
  ]
  private static let managedGroups = [
    ["HTTPEnable", "HTTPProxy", "HTTPPort"],
    ["HTTPSEnable", "HTTPSProxy", "HTTPSPort"],
    ["SOCKSEnable", "SOCKSProxy", "SOCKSPort"],
    ["FTPEnable"], ["GopherEnable"], ["RTSPEnable"],
    ["ProxyAutoConfigEnable"], ["ProxyAutoDiscoveryEnable"],
    ["ExceptionsList"], ["ExcludeSimpleHostnames"],
  ]

  private func same(_ first: Any?, _ second: Any?) -> Bool {
    NSDictionary(dictionary: ["value": first ?? NSNull()]).isEqual(to: ["value": second ?? NSNull()])
  }

  static func errorCode(for error: Error) -> String {
    switch error {
    case Failure.conflict: return "proxy_conflict"
    case Failure.pacUnsupported: return "proxy_chain_pac_unsupported"
    case Failure.chainLoop: return "proxy_chain_loop"
    case Failure.permission: return "proxy_permission"
    case Failure.upstreamChanged: return "proxy_changed"
    default: return "proxy_failed"
    }
  }

  private func isEnabled(_ values: [String: Any], _ key: String) -> Bool {
    (values[key] as? NSNumber)?.boolValue == true
  }

  private func hasProxy(_ values: [String: Any]) -> Bool {
    if Self.enableKeys.contains(where: { isEnabled(values, $0) }) { return true }
    if let scoped = values["__SCOPED__"] as? [String: [String: Any]], scoped.values.contains(where: hasProxy) { return true }
    if let supplemental = values["__SUPPLEMENTAL__"] as? [[String: Any]], supplemental.contains(where: hasProxy) { return true }
    return false
  }

  private func isLoopbackHost(_ rawHost: String) -> Bool {
    var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if host.hasPrefix("["), host.hasSuffix("]") {
      host = String(host.dropFirst().dropLast())
    }
    while host.hasSuffix(".") { host.removeLast() }
    if host == "localhost" || host.hasSuffix(".localhost") || host == "::1" { return true }
    let parts = host.split(separator: ".", omittingEmptySubsequences: false)
    if parts.count == 4, parts.first == "127",
       parts.allSatisfy({ part in
         guard let value = Int(part), (0...255).contains(value) else { return false }
         return true
       }) {
      return true
    }
    return false
  }

  private func extractUpstream(from values: [String: Any], localPorts: Set<Int>, chainExisting: Bool) throws -> [String: Any]? {
    if !chainExisting {
      if hasProxy(values) { throw Failure.conflict }
      return nil
    }
    if isEnabled(values, "ProxyAutoConfigEnable") { throw Failure.pacUnsupported }
    for unsupported in ["FTPEnable", "GopherEnable", "RTSPEnable"] {
      if isEnabled(values, unsupported) { throw Failure.conflict }
    }
    var result: [String: Any] = [:]
    func capture(enableKey: String, hostKey: String, portKey: String, outputKey: String, protocolName: String) throws {
      guard isEnabled(values, enableKey) else { return }
      guard let rawHost = values[hostKey] as? String,
            let port = (values[portKey] as? NSNumber)?.intValue,
            (1...65535).contains(port) else {
        throw Failure.conflict
      }
      let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !host.isEmpty, !host.contains("@") else { throw Failure.conflict }
      if isLoopbackHost(host) && localPorts.contains(port) {
        throw Failure.chainLoop
      }
      result[outputKey] = ["protocol": protocolName, "host": host, "port": port]
    }
    try capture(enableKey: "HTTPEnable", hostKey: "HTTPProxy", portKey: "HTTPPort", outputKey: "http", protocolName: "http")
    try capture(enableKey: "HTTPSEnable", hostKey: "HTTPSProxy", portKey: "HTTPSPort", outputKey: "https", protocolName: "http")
    try capture(enableKey: "SOCKSEnable", hostKey: "SOCKSProxy", portKey: "SOCKSPort", outputKey: "socks5", protocolName: "socks5")
    if result.isEmpty { return nil }
    let exceptions = (values["ExceptionsList"] as? [String] ?? [])
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    result["bypass"] = exceptions
    result["excludeSimpleHostnames"] = isEnabled(values, "ExcludeSimpleHostnames")
    return result
  }

  private func activeServices(_ prefs: SCPreferences, chainExisting: Bool) throws -> [SCNetworkService] {
    guard let store = SCDynamicStoreCreate(nil, "PagaShell" as CFString, nil, nil),
          let all = SCNetworkServiceCopyAll(prefs) as? [SCNetworkService] else { throw Failure.unavailable }
    var primary = Set<String>()
    var primaryInterfaces = Set<String>()
    for family in ["IPv4", "IPv6"] {
      if let state = SCDynamicStoreCopyValue(store, "State:/Network/Global/\(family)" as CFString) as? [String: Any] {
        if let id = state["PrimaryService"] as? String { primary.insert(id) }
        if let iface = state["PrimaryInterface"] as? String { primaryInterfaces.insert(iface) }
      }
    }
    let services = all.filter { service in
      guard SCNetworkServiceGetEnabled(service), let id = SCNetworkServiceGetServiceID(service) else { return false }
      return primary.contains(id as String)
    }
    guard !services.isEmpty else { throw Failure.unavailable }
    if let effective = SCDynamicStoreCopyProxies(store) as? [String: Any] {
      if !chainExisting {
        if hasProxy(effective) { throw Failure.conflict }
      } else {
        if isEnabled(effective, "ProxyAutoConfigEnable") { throw Failure.pacUnsupported }
        if let supplemental = effective["__SUPPLEMENTAL__"] as? [[String: Any]],
           supplemental.contains(where: hasProxy) {
          throw Failure.conflict
        }
        if let scoped = effective["__SCOPED__"] as? [String: [String: Any]] {
          for (iface, dict) in scoped {
            if isEnabled(dict, "ProxyAutoConfigEnable") { throw Failure.pacUnsupported }
            if !primaryInterfaces.contains(iface) && hasProxy(dict) {
              throw Failure.conflict
            }
          }
        }
      }
    }
    return services
  }

  // If the helper died before acknowledging restore, don't close listeners
  // still referenced by the current network or a previously active service.
  func verifyReleased(ports: Set<Int>) throws -> Bool {
    guard let prefs = SCPreferencesCreate(nil, "PagaShell" as CFString, nil),
          let services = SCNetworkServiceCopyAll(prefs) as? [SCNetworkService],
          let store = SCDynamicStoreCreate(nil, "PagaShell" as CFString, nil, nil),
          let effective = SCDynamicStoreCopyProxies(store) as? [String: Any] else {
      throw Failure.unavailable
    }
    func referencesListener(_ values: [String: Any]) -> Bool {
      for scheme in ["HTTP", "HTTPS", "SOCKS"] where isEnabled(values, "\(scheme)Enable") {
        if let host = values["\(scheme)Proxy"] as? String, isLoopbackHost(host),
           let port = values["\(scheme)Port"] as? NSNumber, ports.contains(port.intValue) {
          return true
        }
      }
      return false
    }
    if referencesListener(effective) { return false }
    for service in services {
      if let proto = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies),
         let values = SCNetworkProtocolGetConfiguration(proto) as? [String: Any],
         referencesListener(values) { return false }
    }
    return true
  }

  func inspectUpstream(ports: [String: Int], chainExisting: Bool) throws -> [String: Any]? {
    guard owner == nil else { throw Failure.conflict }
    guard let readOnly = SCPreferencesCreate(nil, "PagaShell" as CFString, nil) else { throw Failure.unavailable }
    let localPorts = Set(ports.values.filter { $0 > 0 })
    let services = try activeServices(readOnly, chainExisting: chainExisting)
    var captured: [String: Any]?
    for service in services {
      if let proto = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies),
         let values = SCNetworkProtocolGetConfiguration(proto) as? [String: Any] {
        if let upstream = try extractUpstream(from: values, localPorts: localPorts, chainExisting: chainExisting),
           captured == nil {
          captured = upstream
        }
      }
    }
    return captured
  }

  private func authorizedPreferences() throws -> SCPreferences {
    #if PAGASHELL_TUN_HELPER
    // Only the installed, elevated adapter can use the combined path.
    guard geteuid() == 0,
          let prefs = SCPreferencesCreate(nil, "PagaShell" as CFString, nil) else {
      throw Failure.permission
    }
    return prefs
    #else
    var auth: AuthorizationRef?
    guard AuthorizationCreate(nil, nil, [], &auth) == errAuthorizationSuccess, let auth = auth else { throw Failure.permission }
    var status: OSStatus = errAuthorizationDenied
    "system.preferences.network".withCString { name in
      var item = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
      status = withUnsafeMutablePointer(to: &item) { pointer in
        var rights = AuthorizationRights(count: 1, items: pointer)
        return AuthorizationCopyRights(auth, &rights, nil, [.interactionAllowed, .extendRights, .preAuthorize], nil)
      }
    }
    guard status == errAuthorizationSuccess,
          let prefs = SCPreferencesCreateWithAuthorization(nil, "PagaShell" as CFString, nil, auth) else {
      AuthorizationFree(auth, [])
      throw Failure.permission
    }
    authorization = auth
    return prefs
    #endif
  }

  func enable(_ id: String, ports: [String: Int], chainExisting: Bool,
              expectedUpstream: [String: Any]? = nil) throws -> [String: Any]? {
    guard owner == nil else { throw Failure.conflict }
    let localPorts = Set(ports.values.filter { $0 > 0 })
    // Avoid prompting for authorization when an unsupported conflict exists.
    _ = try inspectUpstream(ports: ports, chainExisting: chainExisting)
    let prefs = try authorizedPreferences()
    preferences = prefs
    SCPreferencesSynchronize(prefs)
    guard SCPreferencesLock(prefs, false) else { clear(); throw Failure.unavailable }
    defer { SCPreferencesUnlock(prefs) }
    SCPreferencesSynchronize(prefs)
    let services: [SCNetworkService]
    do { services = try activeServices(prefs, chainExisting: chainExisting) } catch { clear(); throw error }
    var changes: [(SCNetworkProtocol, Snapshot)] = []
    var captured: [String: Any]?
    for service in services {
      guard let proto = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies),
            let serviceID = SCNetworkServiceGetServiceID(service) else { clear(); throw Failure.unavailable }
      let before = SCNetworkProtocolGetConfiguration(proto) as? [String: Any]
      if let before = before {
        do {
          if let upstream = try extractUpstream(from: before, localPorts: localPorts, chainExisting: chainExisting),
             captured == nil {
            captured = upstream
          }
        } catch {
          clear()
          throw error
        }
      }
      var installed = before ?? [:]
      for key in Self.enableKeys { installed[key] = 0 }
      installed["ExceptionsList"] = [String]()
      installed["ExcludeSimpleHostnames"] = 0
      for (scheme, port) in ports where port > 0 {
        installed["\(scheme)Enable"] = 1
        installed["\(scheme)Proxy"] = "127.0.0.1"
        installed["\(scheme)Port"] = port
      }
      changes.append((proto, Snapshot(serviceID: serviceID as String, before: before, installed: installed)))
    }
    // The adapter has already pinned the upstream that the helper previewed.
    // Recheck under the preferences lock, before touching any network service.
    if let expectedUpstream, !same(captured ?? [:], expectedUpstream) {
      clear()
      throw Failure.upstreamChanged
    }
    for (proto, snapshot) in changes {
      guard SCNetworkProtocolSetConfiguration(proto, snapshot.installed as CFDictionary) else {
        clear()
        throw Failure.unavailable
      }
    }
    guard SCPreferencesCommitChanges(prefs) else {
      clear()
      throw Failure.unavailable
    }
    owner = id
    snapshots = changes.map { $0.1 }
    guard SCPreferencesApplyChanges(prefs) else {
      // The commit already changed the stored preferences. Only release the
      // snapshot after rollback succeeds so the lease can retry a failed undo.
      try restoreLocked(prefs)
      throw Failure.unavailable
    }
    return captured
  }

  #if PAGASHELL_TUN_HELPER
  // A successful ApplyChanges only submits the change to configd. Check the
  // published settings used by clients, including disabled protocols and PAC.
  static func matchesProxy(_ values: [String: Any], ports: [String: Int]) -> Bool {
    func enabled(_ key: String) -> Bool { (values[key] as? NSNumber)?.boolValue == true }
    guard !enabled("ProxyAutoConfigEnable"), !enabled("ProxyAutoDiscoveryEnable"),
          !enabled("ExcludeSimpleHostnames"),
          (values["ExceptionsList"] as? [String] ?? []).isEmpty else { return false }
    for (scheme, port) in ports {
      guard enabled("\(scheme)Enable") == (port > 0) else { return false }
      if port > 0 {
        guard values["\(scheme)Proxy"] as? String == "127.0.0.1",
              (values["\(scheme)Port"] as? NSNumber)?.intValue == port else { return false }
      }
    }
    return true
  }

  func isEffective(ports: [String: Int]) -> Bool {
    guard let proxies = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { return false }
    return Self.matchesProxy(proxies, ports: ports)
  }

  // One bounded retry during startup. Never recapture the local listener as
  // upstream, or overwrite a third configuration chosen by another client.
  func reapply(_ id: String) throws {
    guard owner == id, let prefs = preferences else { throw Failure.unavailable }
    SCPreferencesSynchronize(prefs)
    guard SCPreferencesLock(prefs, false) else { throw Failure.unavailable }
    defer { SCPreferencesUnlock(prefs) }
    SCPreferencesSynchronize(prefs)
    let services = try activeServices(prefs, chainExisting: true)
    let activeIDs = Set(services.compactMap { SCNetworkServiceGetServiceID($0) as String? })
    guard activeIDs == Set(snapshots.map(\.serviceID)) else { throw Failure.upstreamChanged }
    var changes: [(SCNetworkProtocol, [String: Any])] = []
    for snapshot in snapshots {
      guard let service = SCNetworkServiceCopy(prefs, snapshot.serviceID as CFString),
            let proto = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies) else {
        throw Failure.unavailable
      }
      let current = SCNetworkProtocolGetConfiguration(proto) as? [String: Any] ?? [:]
      var next = current
      for group in Self.managedGroups {
        if group.allSatisfy({ same(current[$0], snapshot.installed[$0]) }) { continue }
        guard group.allSatisfy({ same(current[$0], snapshot.before?[$0]) }) else {
          throw Failure.upstreamChanged
        }
        for key in group { next[key] = snapshot.installed[key] }
      }
      changes.append((proto, next))
    }
    for (proto, next) in changes {
      guard SCNetworkProtocolSetConfiguration(proto, next as CFDictionary) else { throw Failure.unavailable }
    }
    guard SCPreferencesCommitChanges(prefs), SCPreferencesApplyChanges(prefs) else { throw Failure.unavailable }
  }
  #endif

  func restore(_ id: String) throws {
    guard owner == id, let prefs = preferences else { return }
    SCPreferencesSynchronize(prefs)
    guard SCPreferencesLock(prefs, false) else { throw Failure.unavailable }
    defer { SCPreferencesUnlock(prefs) }
    SCPreferencesSynchronize(prefs)
    try restoreLocked(prefs)
  }

  private func restoreLocked(_ prefs: SCPreferences) throws {
    var apply = false
    for snapshot in snapshots {
      // Deleted services need no restoration; switched networks retain their own settings.
      guard let service = SCNetworkServiceCopy(prefs, snapshot.serviceID as CFString),
            let proto = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies) else { continue }
      let current = SCNetworkProtocolGetConfiguration(proto) as? [String: Any]
      var restored = current ?? [:]
      for group in Self.managedGroups {
        if group.allSatisfy({ same(current?[$0], snapshot.installed[$0]) }) {
          for key in group where !same(snapshot.before?[key], snapshot.installed[key]) {
            restored[key] = snapshot.before?[key]
            apply = true
          }
        } else if group.allSatisfy({ same(current?[$0], snapshot.before?[$0]) }) {
          // Retry ApplyChanges after a previously failed restoration.
          apply = true
        }
      }
      if !NSDictionary(dictionary: restored).isEqual(to: current ?? [:]) {
        let configuration: CFDictionary? = restored.isEmpty && snapshot.before == nil ? nil : restored as CFDictionary
        guard SCNetworkProtocolSetConfiguration(proto, configuration) else { throw Failure.unavailable }
      }
      // A changed protocol belongs to the other app. Preserve it, along with
      // unrelated keys, while disabling only protocols that are still ours.
    }
    if apply && (!SCPreferencesCommitChanges(prefs) || !SCPreferencesApplyChanges(prefs)) { throw Failure.unavailable }
    clear()
  }

  private func clear() {
    owner = nil
    snapshots = []
    preferences = nil
    if let authorization = authorization { AuthorizationFree(authorization, []) }
    authorization = nil
  }
}
