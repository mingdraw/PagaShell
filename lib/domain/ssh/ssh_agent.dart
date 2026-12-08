final _agentFingerprint = RegExp(r'^SHA256:[A-Za-z0-9+/]{43}$');

/// OpenSSH displays SHA-256 fingerprints without base64 padding.
bool isSshAgentFingerprint(String value) => _agentFingerprint.hasMatch(value);

class SshAgentKey {
  const SshAgentKey({
    required this.fingerprint,
    required this.algorithm,
    required this.comment,
  });

  final String fingerprint;
  final String algorithm;
  final String comment;
}

/// Reads public Agent metadata without signing or contacting a remote host.
abstract interface class SshAgentKeyProvider {
  Future<List<SshAgentKey>> listAgentKeys();
}
