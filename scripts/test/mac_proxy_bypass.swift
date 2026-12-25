// Run with rust/virtual_adapter/src/mac_bypass.swift. This test supplies a
// synthetic CFNetwork dictionary and never writes network preferences.
import Foundation
import CFNetwork

@main
struct ProxyExceptionsTest {
  static func checkRecovery() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("lease.bypass")
    let journal = ProxyBypassJournal(file: file)
    let old = ["wifi": TunProxyExceptions(added: ["a.test"], originallyAbsent: true)]
    let new = ["wifi": TunProxyExceptions(added: ["b.test"], originallyAbsent: true)]
    let empty = try journal.load()
    try journal.publish(empty, next: old, changed: true, commit: { true }, apply: { true })
    let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
    precondition((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    let saved = try journal.load()
    precondition(saved.entries == old && !saved.needsApply)
    do {
      try journal.publish(saved, next: new, changed: true, commit: { true }, apply: { false })
      preconditionFailure("failed ApplyChanges must be reported")
    } catch {}
    let pending = try journal.load()
    precondition(pending.needsApply && Set(pending.entries["wifi"]!.added) == ["a.test", "b.test"])
    var applied = false
    try journal.publish(pending, next: new, changed: false, commit: { fatalError("unexpected commit") },
                        apply: { applied = true; return true })
    let current = try journal.load()
    precondition(applied && current.entries == new && !current.needsApply)
    do {
      try journal.publish(current, next: [:], changed: true, commit: { false },
                          apply: { fatalError("cannot apply failed commit") })
      preconditionFailure("failed commit must retain ownership")
    } catch {}
    let retry = try journal.load()
    precondition(retry.entries == new && retry.needsApply)
    try journal.publish(retry, next: [:], changed: true, commit: { true }, apply: { true })
    precondition(!FileManager.default.fileExists(atPath: file.path))
  }

  static func main() throws {
    try checkRecovery()
    let original = ["localhost", "*.private.test", "OFFICE.TEST"]
    let rules = ["office.test", "*.office.test", "10.108.0.3", "10.30.0.0/16", "2001:db8::a"]
    let (installed, owner) = TunProxyExceptions.merge(original, previous: nil, requested: rules)
    precondition(installed == original + Array(rules.dropFirst()))
    precondition(owner?.added == Array(rules.dropFirst()))
    let (again, sameOwner) = TunProxyExceptions.merge(installed, previous: owner, requested: rules)
    precondition(again == installed && owner == sameOwner)
    let edited = installed! + ["added-by-user.test"]
    let (kept, keptOwner) = TunProxyExceptions.merge(edited, previous: owner, requested: rules)
    precondition(kept == edited && keptOwner == owner)
    let reordered = Array(edited.reversed())
    precondition(TunProxyExceptions.merge(reordered, previous: owner, requested: rules).0 == reordered)
    let (reopened, reopenedOwner) = TunProxyExceptions.merge(original, previous: owner, requested: rules)
    precondition(reopened == installed && reopenedOwner == owner)
    let (withDuplicate, duplicateOwner) = TunProxyExceptions.merge(
      edited + ["*.office.test"], previous: owner, requested: rules)
    precondition(TunProxyExceptions.merge(withDuplicate, previous: duplicateOwner, requested: []).0
      == original + ["*.office.test", "added-by-user.test"])
    let (updated, secondOwner) = TunProxyExceptions.merge(
      edited, previous: owner, requested: ["*.other.test"])
    precondition(updated == original + ["added-by-user.test", "*.other.test"])
    let (restored, released) = TunProxyExceptions.merge(updated, previous: secondOwner, requested: [])
    precondition(restored == original + ["added-by-user.test"] && released == nil)
    let (initial, nilOwner) = TunProxyExceptions.merge(nil, previous: nil, requested: rules)
    precondition(TunProxyExceptions.merge(initial, previous: nilOwner, requested: []).0 == nil)
    let (fromEmpty, emptyOwner) = TunProxyExceptions.merge([], previous: nil, requested: rules)
    precondition(TunProxyExceptions.merge(fromEmpty, previous: emptyOwner, requested: []).0 == [])
    precondition(TunProxyExceptions.merge(["changed.test"], previous: owner, requested: []).0 == ["changed.test"])
    precondition(!TunProxyExceptions.manual(["HTTPEnable": 1, "ProxyAutoConfigEnable": 1]))
    precondition(!TunProxyExceptions.manual(["HTTPEnable": 1, "ProxyAutoDiscoveryEnable": 1]))
    precondition(!TunProxyExceptions.manual([:]))
    func direct(_ host: String, _ exceptions: [String]) -> Bool {
      let settings: [String: Any] = [
        "HTTPSProxy": "127.0.0.1", "HTTPSPort": 7897, "HTTPSEnable": 1,
        "HTTPProxy": "127.0.0.1", "HTTPPort": 7897, "HTTPEnable": 1,
        "SOCKSProxy": "127.0.0.1", "SOCKSPort": 7897, "SOCKSEnable": 1,
        "ExceptionsList": exceptions,
      ]
      precondition(TunProxyExceptions.manual(settings))
      let url = URL(string: "https://\(host)/")!
      let proxies = CFNetworkCopyProxiesForURL(url as CFURL, settings as CFDictionary)
        .takeRetainedValue() as! [[String: Any]]
      return proxies.first?[kCFProxyTypeKey as String] as? String == kCFProxyTypeNone as String
    }
    precondition(!direct("git.office.test", original))
    precondition(direct("git.office.test", installed!))
    precondition(direct("git.office.test.", installed!))
    precondition(direct("office.test", installed!))
    precondition(!direct("git.anotheroffice.test", installed!))
    precondition(!direct("git.other.test", installed!))
    precondition(direct("10.108.0.3", installed!))
    precondition(direct("10.30.20.1", installed!))
    precondition(!direct("10.31.20.1", installed!))
    precondition(direct("[2001:db8::a]", installed!))
    precondition(!direct("[2001:db8::b]", installed!))
    precondition(!direct("git.office.test", restored!))
    // Replay edits, global mode and a return to the original rule set. Use
    // CFNetwork's own decisions, including existing user/VPN exceptions.
    let (global, globalOwner) = TunProxyExceptions.merge(
      edited, previous: owner, requested: [])
    precondition(globalOwner == nil && global == original + ["added-by-user.test"])
    let (back, backOwner) = TunProxyExceptions.merge(
      global, previous: globalOwner, requested: rules)
    let (removed, _) = TunProxyExceptions.merge(back, previous: backOwner, requested: [])
    precondition(removed == global)
    let withdrawn = Set(owner!.added)
    precondition(!TunProxyExceptions.withdrawn(withdrawn, from: [
      "HTTPEnable": 1, "ExceptionsList": edited,
    ]))
    precondition(TunProxyExceptions.withdrawn(withdrawn, from: [
      "HTTPEnable": 1, "ExceptionsList": global!,
    ]))
    for address in ["git.other.test", "git.office.test", "10.108.0.3", "10.30.20.1", "[2001:db8::a]"] {
      precondition(direct(address, updated!) == (address == "git.other.test"))
      precondition(!direct(address, global!))
      precondition(direct(address, back!) == (address != "git.other.test"))
    }
    for list in [edited, updated!, global!, back!, removed!] {
      for outside in ["git.public.test", "10.31.0.1", "[2001:db8::b]", "vpn.private.test", "added-by-user.test"] {
        precondition(direct(outside, list) == direct(outside, global!))
      }
    }
    print("PASS macOS scoped exceptions, CFNetwork proxy choice, restoration and interrupted updates")
  }
}
