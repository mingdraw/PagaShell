/// Settings captured once when authenticating an RDP connection.
class RdpPreferences {
  const RdpPreferences({
    this.performanceMode = false,
    this.gpuAcceleration = false,
    this.h264HardwareDecoding = false,
  });

  final bool performanceMode;
  final bool gpuAcceleration;
  final bool h264HardwareDecoding;
}
