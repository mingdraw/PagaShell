/// A keyboard binding serialized as a logical key and modifier mask.
class ShortcutChord {
  const ShortcutChord(this.keyId, this.modifiers, {this.physicalKey});

  static const control = 1;
  static const alt = 2;
  static const shift = 4;
  static const meta = 8;

  /// Explicitly disabled. An absent override restores the platform default.
  static const unbound = ShortcutChord(0, 0);
  bool get isUnbound => keyId == 0 && modifiers == 0 && physicalKey == null;

  final int keyId;
  final int modifiers;

  /// Used by the Windows full screen keyboard capture, which reports scan codes.
  final int? physicalKey;

  bool has(int modifier) => (modifiers & modifier) != 0;

  bool sameTrigger(ShortcutChord other) =>
      keyId == other.keyId && modifiers == other.modifiers;

  Map<String, Object> toJson() => isUnbound
      ? {'unbound': true}
      : {'key': keyId, 'modifiers': modifiers, 'physicalKey': ?physicalKey};

  static ShortcutChord? fromJson(Object? json) {
    if (json is! Map<String, dynamic>) return null;
    if (json.length == 1 && json['unbound'] == true) return unbound;
    final Object? key = json['key'];
    final Object? modifiers = json['modifiers'];
    final Object? physicalKey = json['physicalKey'];
    if (key is! int ||
        key <= 0 ||
        modifiers is! int ||
        modifiers < 0 ||
        modifiers > (control | alt | shift | meta) ||
        (physicalKey != null && (physicalKey is! int || physicalKey <= 0))) {
      return null;
    }
    return ShortcutChord(key, modifiers, physicalKey: physicalKey as int?);
  }
}
