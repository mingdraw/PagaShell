// Compile with rust/virtual_adapter/src/mac_proxy.swift, without the real
// SystemConfiguration implementation. No system preferences are accessed.
import Foundation

final class MacProxyPreferences {
  enum Failure: Error { case permission, unavailable, upstreamChanged }
  static var restorations = 0
  private var attempts = 0

  func restore(_ id: String) throws {
    // The original object alone owns the snapshot. Two simulated lock
    // failures must leave it available for a subsequent restore.
    attempts += 1
    guard attempts > 2 else { throw Failure.unavailable }
    Self.restorations += 1
  }

  static func errorCode(for error: Error) -> String { "proxy_failed" }
  func inspectUpstream(ports: [String: Int], chainExisting: Bool) throws -> [String: Any]? {
    fatalError("must restore the previous lease first")
  }
  func enable(_ id: String, ports: [String: Int], chainExisting: Bool,
              expectedUpstream: [String: Any]?) throws -> [String: Any]? {
    fatalError("no proxy was prepared")
  }
  func reapply(_ id: String) throws { fatalError("no proxy was prepared") }
  func isEffective(ports: [String: Int]) -> Bool { false }
}

@main
struct ProxyLeaseTest {
  static func main() {
    precondition(proxyRestore() == 1)
    let result = proxyPrepare(8080, 8080, 0, 0)!
    defer { free(result) }
    precondition(String(cString: result) == "proxy_failed")
    precondition(proxyApply(0) == 1)
    precondition(proxyRestore() == 0)
    precondition(MacProxyPreferences.restorations == 1)
    print("PASS macOS proxy lease retained through restore failures")
  }
}
