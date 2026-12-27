/// Settings captured once per connection. VNC also uses [audioPlayback].
class const RdpPreferences({
  final bool performanceMode = false,
  final bool hardwareAcceleration = false,
  final bool audioPlayback = true,
});
