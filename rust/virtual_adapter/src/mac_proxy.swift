import Foundation

// The helper owns at most one proxy lease. The Rust control task serializes
// all access and never exposes snapshots, credentials or an authorization ref.
private let settings = MacProxyPreferences()
private let owner = "pagashell-tun-helper"
private var prepared: (ports: [String: Int], chain: Bool, upstream: [String: Any])?

@_cdecl("pagashell_proxy_prepare")
func proxyPrepare(_ http: UInt16, _ https: UInt16, _ socks: UInt16, _ chain: UInt8) -> UnsafeMutablePointer<CChar>? {
  autoreleasepool {
    do {
      prepared = nil
      // A transient preferences lock failure must not discard the last
      // snapshot. Retry it before inspecting any new upstream.
      try settings.restore(owner)
      guard geteuid() == 0, http > 0 || https > 0 || socks > 0 else {
        throw MacProxyPreferences.Failure.permission
      }
      let ports = ["HTTP": Int(http), "HTTPS": Int(https), "SOCKS": Int(socks)]
      let upstream = try settings.inspectUpstream(ports: ports, chainExisting: chain != 0) ?? [:]
      let data = try JSONSerialization.data(withJSONObject: upstream)
      prepared = (ports, chain != 0, upstream)
      return strdup(String(decoding: data, as: UTF8.self))
    } catch {
      return strdup(MacProxyPreferences.errorCode(for: error))
    }
  }
}

@_cdecl("pagashell_proxy_apply")
func proxyApply(_ retry: UInt8) -> Int32 {
  autoreleasepool {
    guard let request = prepared else { return 1 }
    do {
      if retry == 0 {
        _ = try settings.enable(owner, ports: request.ports, chainExisting: request.chain,
                                expectedUpstream: request.upstream)
      } else {
        try settings.reapply(owner)
      }
      return 0
    } catch MacProxyPreferences.Failure.upstreamChanged {
      return 2
    } catch {
      return 1
    }
  }
}

@_cdecl("pagashell_proxy_effective")
func proxyEffective() -> Int32 {
  autoreleasepool {
    guard let request = prepared else { return 0 }
    return settings.isEffective(ports: request.ports) ? 1 : 0
  }
}

@_cdecl("pagashell_proxy_restore")
func proxyRestore() -> Int32 {
  autoreleasepool {
    prepared = nil
    do {
      try settings.restore(owner)
      return 0
    } catch {
      return 1
    }
  }
}
