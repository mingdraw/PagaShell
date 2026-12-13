/// Built-in default host icon / label palette (opaque ARGB values).
const List<int> defaultHostColorValues = <int>[
  0xFFDC2626,
  0xFFEA580C,
  0xFF2563EB,
  0xFF059669,
  0xFF7C3AED,
];

/// Normalizes an ARGB integer into an opaque color (`0xFFRRGGBB`).
int normalizeOpaqueArgb(int value) => 0xFF000000 | (value & 0x00FFFFFF);

final _tagLineBreaks = RegExp(r'[\r\n]+');

/// Normalizes a host tag name by collapsing newlines and trimming whitespace.
String normalizeHostTagName(String raw) =>
    raw.contains('\n') || raw.contains('\r')
    ? raw.replaceAll(_tagLineBreaks, ' ').trim()
    : raw.trim();

/// Formats an opaque ARGB integer as `#RRGGBB`.
String formatHexColor(int argb) =>
    '#${(argb & 0x00FFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';

/// Metadata for a single tag stored in the unified label catalog.
///
/// The optional [colorValue] is strictly a soft pill tint for rendering the
/// tag itself and never affects any host's icon color.
class HostTagMeta {
  const HostTagMeta({required this.name, this.colorValue});

  final String name;
  final int? colorValue;

  static const _unset = Object();

  HostTagMeta copyWith({String? name, Object? colorValue = _unset}) =>
      HostTagMeta(
        name: name ?? this.name,
        colorValue: identical(colorValue, _unset)
            ? this.colorValue
            : colorValue as int?,
      );

  Map<String, Object?> toJson() => {
    'name': name,
    if (colorValue != null) 'colorValue': normalizeOpaqueArgb(colorValue!),
  };

  static HostTagMeta? fromJson(Object? json) {
    if (json is! Map) return null;
    final rawName = json['name'];
    if (rawName is! String) return null;
    final name = normalizeHostTagName(rawName);
    if (name.isEmpty) return null;
    final rawColor = json['colorValue'];
    final int? colorValue = rawColor is int
        ? normalizeOpaqueArgb(rawColor)
        : rawColor is num
        ? normalizeOpaqueArgb(rawColor.toInt())
        : null;
    return HostTagMeta(name: name, colorValue: colorValue);
  }

  @override
  bool operator ==(Object other) =>
      other is HostTagMeta &&
      other.name == name &&
      other.colorValue == colorValue;

  @override
  int get hashCode => Object.hash(name, colorValue);
}

/// Unified catalog of custom host colors and tag metadata persisted in settings.
class HostLabelCatalog {
  factory HostLabelCatalog({
    List<int> customColors = const <int>[],
    List<HostTagMeta> tags = const <HostTagMeta>[],
  }) {
    final colors = customColors.map(normalizeOpaqueArgb).toSet()
      ..removeAll(defaultHostColorValues);
    final byName = <String, HostTagMeta>{};
    for (final entry in tags) {
      final name = normalizeHostTagName(entry.name);
      if (name.isEmpty) continue;
      final color = entry.colorValue;
      byName[name] ??= HostTagMeta(
        name: name,
        colorValue: color == null ? null : normalizeOpaqueArgb(color),
      );
    }
    return HostLabelCatalog._(List.unmodifiable(colors), byName);
  }

  // 插入顺序也是界面与序列化的顺序。只读索引可在仅修改色板时共享。
  HostLabelCatalog._(this.customColors, this._byName)
    : tags = List.unmodifiable(_byName.values);

  /// Creates an empty catalog safely as a const expression.
  const HostLabelCatalog.empty()
    : customColors = const <int>[],
      tags = const <HostTagMeta>[],
      _byName = const {};

  final List<int> customColors;
  final List<HostTagMeta> tags;
  final Map<String, HostTagMeta> _byName;
  Iterable<String> get tagNames => _byName.keys;

  /// All available palette colors: built-in defaults followed by custom colors.
  List<int> get allColors =>
      List.unmodifiable([...defaultHostColorValues, ...customColors]);

  bool containsColor(int colorValue) {
    final normalized = normalizeOpaqueArgb(colorValue);
    return defaultHostColorValues.contains(normalized) ||
        customColors.contains(normalized);
  }

  /// Returns the optional soft pill tint configured for [name], or null.
  int? tagColorOf(String name) =>
      _byName[normalizeHostTagName(name)]?.colorValue;

  HostLabelCatalog withCustomColorAdded(int colorValue) {
    final normalized = normalizeOpaqueArgb(colorValue);
    if (containsColor(normalized)) return this;
    return HostLabelCatalog._(
      List.unmodifiable([...customColors, normalized]),
      _byName,
    );
  }

  /// Replaces [oldColor] in [customColors] with [newColor] and updates any
  /// tag references from [oldColor] to [newColor].
  HostLabelCatalog withCustomColorUpdated(int oldColor, int newColor) =>
      _replaceColor(
        normalizeOpaqueArgb(oldColor),
        normalizeOpaqueArgb(newColor),
      );

  /// Removes [colorValue] from [customColors] and clears tag references to it.
  HostLabelCatalog withCustomColorRemoved(int colorValue) =>
      _replaceColor(normalizeOpaqueArgb(colorValue), null);

  HostLabelCatalog _replaceColor(int old, int? replacement) {
    if (old == replacement || !customColors.contains(old)) return this;
    return HostLabelCatalog(
      customColors: [
        for (final color in customColors)
          if (color != old) color else ?replacement,
      ],
      tags: [
        for (final tag in tags)
          tag.colorValue == old ? tag.copyWith(colorValue: replacement) : tag,
      ],
    );
  }

  HostLabelCatalog withTagsEnsured(Iterable<String> names) {
    final added = <String, HostTagMeta>{};
    for (final raw in names) {
      final name = normalizeHostTagName(raw);
      if (name.isEmpty || _byName.containsKey(name)) continue;
      added[name] ??= HostTagMeta(name: name);
    }
    if (added.isEmpty) return this;
    return HostLabelCatalog._(customColors, {..._byName, ...added});
  }

  HostLabelCatalog withTagColor(String name, int? colorValue) {
    final normalizedName = normalizeHostTagName(name);
    if (normalizedName.isEmpty) return this;
    final normalizedColor = colorValue == null
        ? null
        : normalizeOpaqueArgb(colorValue);
    final tag = HostTagMeta(name: normalizedName, colorValue: normalizedColor);
    if (_byName[normalizedName] == tag) return this;
    return HostLabelCatalog._(customColors, {..._byName, normalizedName: tag});
  }

  /// Renames [oldName] to [newName]. If [newName] already exists, merges them:
  /// keeps [newName]'s existing color when set, otherwise inherits [oldName]'s color.
  HostLabelCatalog withTagRenamed(String oldName, String newName) {
    final from = normalizeHostTagName(oldName);
    final to = normalizeHostTagName(newName);
    if (from.isEmpty || to.isEmpty || from == to) return this;

    final source = _byName[from];
    if (source == null) return withTagsEnsured([to]);
    final target = _byName[to];
    final merged = HostTagMeta(
      name: to,
      colorValue: target?.colorValue ?? source.colorValue,
    );
    // 合并保留目标的位置，普通改名保留源的位置。
    final replace = target == null ? from : to;
    return HostLabelCatalog._(customColors, {
      for (final tag in tags)
        if (tag.name == replace)
          to: merged
        else if (tag.name != from)
          tag.name: tag,
    });
  }

  HostLabelCatalog withTagRemoved(String name) {
    final normalized = normalizeHostTagName(name);
    if (!_byName.containsKey(normalized)) return this;
    return HostLabelCatalog._(
      customColors,
      Map.of(_byName)..remove(normalized),
    );
  }

  Map<String, Object?> toJson() => {
    'customColors': customColors,
    'tags': [for (final tag in tags) tag.toJson()],
  };

  static HostLabelCatalog fromJson(Object? json) {
    if (json is! Map) return const HostLabelCatalog.empty();
    final rawColors = json['customColors'];
    final rawTags = json['tags'];
    return HostLabelCatalog(
      customColors: [
        if (rawColors is List)
          for (final color in rawColors.whereType<num>()) color.toInt(),
      ],
      tags: [
        if (rawTags is List)
          for (final item in rawTags) ?HostTagMeta.fromJson(item),
      ],
    );
  }

  static bool _listsEqual<T>(List<T> a, List<T> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  bool operator ==(Object other) =>
      other is HostLabelCatalog &&
      _listsEqual(other.customColors, customColors) &&
      _listsEqual(other.tags, tags);

  @override
  int get hashCode =>
      Object.hash(Object.hashAll(customColors), Object.hashAll(tags));
}
