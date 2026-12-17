import Foundation
import Security

// Release builds can be ad hoc signed. Never trust an application just for
// claiming our bundle ID. Pin the exact GUI CodeDirectory at installation.
private let clientIdentifier = "io.github.zhongxuming.pagashell"

// The user authorized the running installer. Check the protected copy before
// probing or registering it, even if the app bundle changed during the copy.
@_cdecl("pagashell_staged_matches")
func stagedMatches(_ path: UnsafePointer<CChar>) -> Int32 {
  autoreleasepool {
    let url = URL(fileURLWithPath: String(cString: path))
    var running: SecCode?
    var staged: SecStaticCode?
    var copied: CFDictionary?
    var requirement: SecRequirement?
    guard SecCodeCopySelf([], &running) == errSecSuccess, let running,
          SecStaticCodeCreateWithPath(url as CFURL, [], &staged) == errSecSuccess, let staged,
          SecStaticCodeCheckValidity(staged, [], nil) == errSecSuccess,
          SecCodeCopySigningInformation(staged, [], &copied) == errSecSuccess,
          let hash = (copied as? [String: Any])?[kSecCodeInfoUnique as String] as? Data,
          hash.count == 20
    else { return 0 }
    let rule = "cdhash H\"" + hash.map { String(format: "%02x", $0) }.joined() + "\""
    guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
          let requirement else { return 0 }
    return SecCodeCheckValidity(running, [], requirement) == errSecSuccess ? 1 : 0
  }
}

func signingHash(of url: URL, identifier: String, verify: Bool) -> String? {
  var code: SecStaticCode?
  var info: CFDictionary?
  guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
        let code,
        !verify || SecStaticCodeCheckValidity(code, [], nil) == errSecSuccess,
        SecCodeCopySigningInformation(code, [], &info) == errSecSuccess,
        let values = info as? [String: Any],
        values[kSecCodeInfoIdentifier as String] as? String == identifier,
        let hash = values[kSecCodeInfoUnique as String] as? Data, hash.count == 20
  else { return nil }
  return hash.map { String(format: "%02x", $0) }.joined()
}

@_cdecl("pagashell_client_hash")
func clientHash(_ path: UnsafePointer<CChar>, _ verify: UInt8) -> UnsafeMutablePointer<CChar>? {
  autoreleasepool {
    let url = URL(fileURLWithPath: String(cString: path), isDirectory: true)
    guard let hash = signingHash(of: url, identifier: clientIdentifier, verify: verify != 0)
    else { return nil }
    return strdup(hash)
  }
}

func verifyPeer(_ socket: Int32, identifier: String, hash: String) -> Bool {
  // The kernel supplies the audit token of the connecting process. A PID
  // lookup alone could race process exit and PID reuse.
  var token = audit_token_t()
  var size = socklen_t(MemoryLayout.size(ofValue: token))
  guard getsockopt(socket, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
        size == MemoryLayout.size(ofValue: token) else { return false }
  let attributes = [kSecGuestAttributeAudit as String: withUnsafeBytes(of: token) { Data($0) }]
  var guest: SecCode?
  var requirement: SecRequirement?
  let rule = "identifier \"\(identifier)\" and cdhash H\"\(hash)\""
  guard SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &guest) == errSecSuccess,
        let guest,
        SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
        let requirement else { return false }
  return SecCodeCheckValidity(guest, [], requirement) == errSecSuccess
}

@_cdecl("pagashell_client_allowed")
func clientAllowed(_ socket: Int32, _ hash: UnsafePointer<CChar>) -> Int32 {
  autoreleasepool {
    verifyPeer(socket, identifier: clientIdentifier, hash: String(cString: hash)) ? 1 : 0
  }
}
