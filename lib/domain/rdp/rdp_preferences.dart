/// Settings captured once per connection. VNC also uses [audioPlayback].
class RdpPreferences {
  const RdpPreferences({
    this.performanceMode = false,
    this.hardwareAcceleration = false,
    this.audioPlayback = true,
  });

  final bool performanceMode;
  final bool hardwareAcceleration;
  final bool audioPlayback;
}
