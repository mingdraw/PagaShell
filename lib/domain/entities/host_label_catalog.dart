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

/// Normalizes a host tag name by collapsing newlines and trimming whitespace.
String normalizeHostTagName(String raw) =>
    raw.replaceAll(RegExp(r'[\r\n]+'), ' ').trim();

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
    final defaults = {for (final c in defaultHostColorValues) c};
    final seenColors = <int>{};
    final normalizedColors = <int>[];
    for (final raw in customColors) {
      final color = normalizeOpaqueArgb(raw);
      if (defaults.contains(color)) continue;
      if (seenColors.add(color)) normalizedColors.add(color);
    }

    final seenTags = <String>{};
    final normalizedTags = <HostTagMeta>[];
    for (final entry in tags) {
      final name = normalizeHostTagName(entry.name);
      if (name.isEmpty || !seenTags.add(name)) continue;
      final color = entry.colorValue == null
          ? null
          : normalizeOpaqueArgb(entry.colorValue!);
      normalizedTags.add(HostTagMeta(name: name, colorValue: color));
    }

    return HostLabelCatalog._(
      customColors: List.unmodifiable(normalizedColors),
      tags: List.unmodifiable(normalizedTags),
    );
  }

  const HostLabelCatalog._({required this.customColors, required this.tags})
    : _byConst = true;

  /// Creates an empty catalog safely as a const expression.
  const HostLabelCatalog.empty()
    : customColors = const <int>[],
      tags = const <HostTagMeta>[],
      _byConst = true;

  final List<int> customColors;
  final List<HostTagMeta> tags;
  // Keeps const constructor usable as default field/param value.
  // ignore: unused_field
  final bool _byConst;

  /// All available palette colors: built-in defaults followed by custom colors.
  List<int> get allColors =>
      List.unmodifiable([...defaultHostColorValues, ...customColors]);

  bool containsColor(int colorValue) {
    final normalized = normalizeOpaqueArgb(colorValue);
    return defaultHostColorValues.contains(normalized) ||
        customColors.contains(normalized);
  }

  /// Returns the optional soft pill tint configured for [name], or null.
  int? tagColorOf(String name) {
    final normalized = normalizeHostTagName(name);
    if (normalized.isEmpty) return null;
    for (final entry in tags) {
      if (entry.name == normalized) return entry.colorValue;
    }
    return null;
  }

  HostLabelCatalog withCustomColorAdded(int colorValue) {
    final normalized = normalizeOpaqueArgb(colorValue);
    if (containsColor(normalized)) return this;
    return HostLabelCatalog(
      customColors: [...customColors, normalized],
      tags: tags,
    );
  }

  /// Replaces [oldColor] in [customColors] with [newColor] and updates any
  /// tag references from [oldColor] to [newColor].
  HostLabelCatalog withCustomColorUpdated(int oldColor, int newColor) {
    final normalizedOld = normalizeOpaqueArgb(oldColor);
    final normalizedNew = normalizeOpaqueArgb(newColor);
    if (defaultHostColorValues.contains(normalizedOld)) return this;
    if (normalizedOld == normalizedNew) return this;
    final index = customColors.indexOf(normalizedOld);
    if (index < 0) return this;

    final nextColors = <int>[];
    final seen = <int>{};
    for (var i = 0; i < customColors.length; i++) {
      final candidate = i == index ? normalizedNew : customColors[i];
      if (!defaultHostColorValues.contains(candidate) && seen.add(candidate)) {
        nextColors.add(candidate);
      }
    }

    final nextTags = [
      for (final tag in tags)
        tag.colorValue == normalizedOld
            ? tag.copyWith(colorValue: normalizedNew)
            : tag,
    ];
    return HostLabelCatalog(customColors: nextColors, tags: nextTags);
  }

  /// Removes [colorValue] from [customColors] and clears tag references to it.
  HostLabelCatalog withCustomColorRemoved(int colorValue) {
    final normalized = normalizeOpaqueArgb(colorValue);
    if (!customColors.contains(normalized)) return this;
    final nextColors = [
      for (final color in customColors)
        if (color != normalized) color,
    ];
    final nextTags = [
      for (final tag in tags)
        tag.colorValue == normalized ? tag.copyWith(colorValue: null) : tag,
    ];
    return HostLabelCatalog(customColors: nextColors, tags: nextTags);
  }

  HostLabelCatalog withTagsEnsured(Iterable<String> names) {
    final existing = {for (final t in tags) t.name};
    final added = <HostTagMeta>[];
    for (final raw in names) {
      final name = normalizeHostTagName(raw);
      if (name.isEmpty || existing.contains(name)) continue;
      existing.add(name);
      added.add(HostTagMeta(name: name));
    }
    if (added.isEmpty) return this;
    return HostLabelCatalog(
      customColors: customColors,
      tags: [...tags, ...added],
    );
  }

  HostLabelCatalog withTagColor(String name, int? colorValue) {
    final normalizedName = normalizeHostTagName(name);
    if (normalizedName.isEmpty) return this;
    final normalizedColor = colorValue == null
        ? null
        : normalizeOpaqueArgb(colorValue);
    final index = tags.indexWhere((t) => t.name == normalizedName);
    if (index < 0) {
      return HostLabelCatalog(
        customColors: customColors,
        tags: [
          ...tags,
          HostTagMeta(name: normalizedName, colorValue: normalizedColor),
        ],
      );
    }
    if (tags[index].colorValue == normalizedColor) return this;
    final nextTags = [...tags];
    nextTags[index] = HostTagMeta(
      name: normalizedName,
      colorValue: normalizedColor,
    );
    return HostLabelCatalog(customColors: customColors, tags: nextTags);
  }

  /// Renames [oldName] to [newName]. If [newName] already exists, merges them:
  /// keeps [newName]'s existing color when set, otherwise inherits [oldName]'s color.
  HostLabelCatalog withTagRenamed(String oldName, String newName) {
    final from = normalizeHostTagName(oldName);
    final to = normalizeHostTagName(newName);
    if (from.isEmpty || to.isEmpty || from == to) return this;

    final fromIndex = tags.indexWhere((t) => t.name == from);
    final toIndex = tags.indexWhere((t) => t.name == to);
    if (fromIndex < 0 && toIndex < 0) {
      return HostLabelCatalog(
        customColors: customColors,
        tags: [
          ...tags,
          HostTagMeta(name: to),
        ],
      );
    }
    if (fromIndex < 0) return this;

    final fromMeta = tags[fromIndex];
    final nextTags = <HostTagMeta>[];
    if (toIndex < 0) {
      for (var i = 0; i < tags.length; i++) {
        nextTags.add(i == fromIndex ? fromMeta.copyWith(name: to) : tags[i]);
      }
    } else {
      final toMeta = tags[toIndex];
      final mergedColor = toMeta.colorValue ?? fromMeta.colorValue;
      for (var i = 0; i < tags.length; i++) {
        if (i == fromIndex) continue;
        nextTags.add(
          i == toIndex
              ? HostTagMeta(name: to, colorValue: mergedColor)
              : tags[i],
        );
      }
    }
    return HostLabelCatalog(customColors: customColors, tags: nextTags);
  }

  HostLabelCatalog withTagRemoved(String name) {
    final normalized = normalizeHostTagName(name);
    if (normalized.isEmpty) return this;
    final nextTags = [
      for (final tag in tags)
        if (tag.name != normalized) tag,
    ];
    if (nextTags.length == tags.length) return this;
    return HostLabelCatalog(customColors: customColors, tags: nextTags);
  }

  Map<String, Object?> toJson() => {
    'customColors': customColors,
    'tags': [for (final tag in tags) tag.toJson()],
  };

  static HostLabelCatalog fromJson(Object? json) {
    if (json is! Map) return const HostLabelCatalog.empty();
    final rawColors = json['customColors'];
    final parsedColors = <int>[];
    if (rawColors is List) {
      for (final item in rawColors) {
        if (item is int) {
          parsedColors.add(item);
        } else if (item is num) {
          parsedColors.add(item.toInt());
        }
      }
    }
    final rawTags = json['tags'];
    final parsedTags = <HostTagMeta>[];
    if (rawTags is List) {
      for (final item in rawTags) {
        final meta = HostTagMeta.fromJson(item);
        if (meta != null) parsedTags.add(meta);
      }
    }
    return HostLabelCatalog(customColors: parsedColors, tags: parsedTags);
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
