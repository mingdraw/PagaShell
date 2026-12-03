/// Settings captured once when authenticating an RDP connection.
class RdpPreferences {
  const RdpPreferences({
    this.performanceMode = false,
    this.hardwareAcceleration = false,
  });

  final bool performanceMode;
  final bool hardwareAcceleration;
}
