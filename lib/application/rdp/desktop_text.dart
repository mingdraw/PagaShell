import 'dart:math';
import 'dart:typed_data';

import '../../domain/rdp/desktop_text_recognizer.dart';
import '../ai/ssh_ops_tools.dart';

typedef DesktopReading = ({String code, String amount});

class const DesktopDispute(final String reported, final String observed) {
  bool unresolvedIn(String text) {
    final values = {
      ...DesktopText._identifiers(text),
      ...DesktopText._amounts(text),
    };
    return values.contains(reported) && !values.contains(observed);
  }
}

/// Small, untrusted hints accompanying one approved frame. Never expose a
/// full-screen transcript. A cropped view can also return short labels/values.
class const DesktopText({
  final List<String> matches = const [],
  // Local checks are separate from the few position-tagged fields sent with
  // an image. Do not export counters, complete rows, or a screen transcript.
  final List<String> measurements = const [],
  final bool conflict = false,
}) {
  Map<String, Object> get fields => {
    if (matches.isNotEmpty) 'untrusted_ocr': matches,
    if (conflict) 'ocr_conflict': true,
  };

  static final _sensitive = RegExp(
    r'password|passphrase|api[ _-]?key|bearer\b|private key|secret|token|'
    r'sign[ -]?in|log[ -]?in|one.time (code|pass)|\b(?:otp|mfa|pin|totp)\b|'
    r'密码|密碼|口令|验证码|驗證碼|密钥|金鑰|私钥|登录|登入|身份验证|身分驗證|'
    r'-----BEGIN|(?:sk|ghp|glpat)[-_][a-z0-9]{6,}',
    caseSensitive: false,
  );
  static final _unsafe = RegExp(
    r'[\x00-\x1f\x7f-\x9f\u200b-\u200f\u2028-\u202e\u2066-\u2069]|'
    r'@|://|\\|[<>{}\x60$=]|[A-Za-z0-9_-]{28,}|\d{12,}|'
    r'\b\d{6,8}\b|\b[A-Fa-f0-9]{16,}\b|^\s*[\d０-９][\d０-９ -]{3,}\s*$',
  );
  static final _words = RegExp(r'[a-zA-Z0-9_./-]+');
  static final _code = RegExp(r'^[A-Z0-9]+(?:[-_.][A-Z0-9]+)*$');
  static final _letters = RegExp('[A-Z]');
  static final _digits = RegExp('[0-9]');
  static final _suffix = RegExp(r'^[A-Z0-9-]{1,5}$');
  static final _clipped = RegExp(r'(?:…|\.\.\.|[-_/])$');
  static final _value = RegExp(r'[A-Za-z\u3400-\u9fff]');
  static final _quantity = RegExp(
    r'(?:^|[^a-z0-9.,])(\d{1,5}(?:\.\d{1,3})?)\s*([KMGT]i?B|MT/s|[KMGT]Hz)(?![a-z0-9/])',
    caseSensitive: false,
  );
  static final _ratio = RegExp(r'^\d+\s*/\s*\d+$');
  static final _standalone = RegExp(
    r'^\d{1,5}(?:\.\d{1,3})? (?:[KMGT]i?B|MT/s)$',
    caseSensitive: false,
  );
  static final _decimalZeros = RegExp(r'\.?0+$');
  static final _space = RegExp(r'\s+');

  static String _plain(String text) => text.trim().replaceAll(_space, ' ');

  static bool hasReading(String text) =>
      _identifiers(text).isNotEmpty || _quantity.hasMatch(text);

  static Iterable<String> _identifiers(String text) sync* {
    for (final m in _words.allMatches(text)) {
      final value = m[0]!;
      if (value.length >= 8 &&
          value.length <= 27 &&
          _code.hasMatch(value) &&
          _letters.allMatches(value).length >= 2 &&
          _digits.allMatches(value).length >= 3) {
        yield value;
      }
    }
  }

  static Iterable<String> _amounts(String text) sync* {
    for (final m in _quantity.allMatches(text)) {
      var number = m[1]!;
      if (number.contains('.')) number = number.replaceFirst(_decimalZeros, '');
      yield '$number ${m[2]!.toUpperCase()}';
    }
  }

  // Count candidates across the entire detected frame before ranking or
  // cropping. Never conflate, for example, shared and dedicated GPU memory.
  static Set<String> _uniqueAmounts(Iterable<String> lines) {
    final byUnit = <String, String?>{};
    for (final amount in lines.expand(_amounts)) {
      final unit = amount.split(' ').last;
      byUnit.update(
        unit,
        (old) => old == amount ? old : null,
        ifAbsent: () => amount,
      );
    }
    return byUnit.values.nonNulls.toSet();
  }

  // The model must have associated these two fields in its own note, and
  // both must have survived the two OCR passes on that very frame. Don't
  // derive a capacity from the digits in a model name or from a nearby row.
  DesktopReading? verifiedReading(String note) {
    final code = _identifiers(note).toSet().singleOrNull;
    final amount = _amounts(note).toSet().singleOrNull;
    if (code == null ||
        amount == null ||
        !matches.expand(_identifiers).contains(code)) {
      return null;
    }
    final values = matches
        .map((s) => s.split(' @').first)
        .where(_standalone.hasMatch)
        .expand(_amounts);
    return values.contains(amount) ? (code: code, amount: amount) : null;
  }

  /// A final summary may change a previously verified figure. Compare only
  /// unambiguous single-item rows with the same identifier and display unit.
  static bool contradictsReading(
    String answer,
    Iterable<DesktopReading> readings,
  ) {
    final values = <String, String?>{};
    for (final reading in readings) {
      values.update(
        reading.code,
        (old) => old == reading.amount ? old : null,
        ifAbsent: () => reading.amount,
      );
    }
    if (values.isEmpty) return false;
    for (final line in answer.split('\n')) {
      final code = _identifiers(line).toSet().singleOrNull;
      final expected = values[code];
      if (expected == null) continue;
      final amount = _amounts(line).toSet().singleOrNull;
      if (amount != null &&
          amount != expected &&
          amount.split(' ').last == expected.split(' ').last) {
        return true;
      }
    }
    return false;
  }

  /// A near match is a reason to check the source, never a replacement.
  DesktopDispute? conflictWith(String finding) {
    if (finding.isEmpty || (matches.isEmpty && measurements.isEmpty)) {
      return null;
    }
    final codes = matches.expand(_identifiers).toSet();
    for (final reported in _identifiers(finding)) {
      if (codes.contains(reported)) continue;
      final close = codes.where((code) => _oneEdit(code, reported));
      if (close.length == 1) return DesktopDispute(reported, close.first);
    }
    if (measurements.isEmpty) return null;
    for (final reported in _uniqueAmounts([finding])) {
      final parts = reported.split(' ');
      for (final observed in measurements) {
        if (observed == reported || !observed.endsWith(' ${parts.last}')) {
          continue;
        }
        final a = parts.first;
        final b = observed.split(' ').first;
        final digits = a.replaceAll('.', '');
        final other = b.replaceAll('.', '');
        if (min(digits.length, other.length) < 2) continue;
        final swapped = digits.length == 2 && other == digits[1] + digits[0];
        if (swapped || _oneEdit(a, b)) {
          return DesktopDispute(reported, observed);
        }
      }
    }
    return null;
  }

  static bool _oneEdit(String a, String b) {
    if ((a.length - b.length).abs() > 1) return false;
    var i = 0;
    while (i < min(a.length, b.length) && a[i] == b[i]) {
      i++;
    }
    return a.substring(i + (a.length >= b.length ? 1 : 0)) ==
        b.substring(i + (b.length >= a.length ? 1 : 0));
  }

  static Future<DesktopText> read(
    DesktopTextRecognizer recognizer,
    Uint8List png, {
    required int width,
    required int height,
    required bool detail,
    required bool Function() active,
  }) async {
    const empty = DesktopText();
    final lines = await recognizer.detect(
      png,
      width: width,
      height: height,
      detail: detail,
    );
    if (!active() || lines.isEmpty || lines.length > 256) return empty;
    if (lines.any(
      (l) => _sensitive.hasMatch(l.text) || containsSensitiveOutput(l.text),
    )) {
      return empty;
    }
    final candidates = <DesktopTextLine>[];
    final unique = _uniqueAmounts(lines.map((line) => line.text));
    final priorities = <DesktopTextLine, int>{};
    for (final l in lines) {
      if (l.x < 0 ||
          l.y < 0 ||
          l.width < 2 ||
          l.height < 2 ||
          l.x + l.width > width ||
          l.y + l.height > height ||
          l.text.length > 96 ||
          _unsafe.hasMatch(l.text)) {
        continue;
      }
      final value = _plain(l.text);
      if (value.isEmpty ||
          _clipped.hasMatch(value) ||
          l.x + l.width == width ||
          l.y + l.height == height) {
        continue;
      }
      final code = _identifiers(value).isNotEmpty;
      final measurement = _amounts(value).any(unique.contains);
      final standalone = _standalone.hasMatch(value);
      if (!detail && !code && !measurement && !standalone) continue;
      // A continuation on the next line can look like a valid but shorter
      // identifier on both OCR passes. Prefer the complete title elsewhere.
      if (code &&
          lines.any(
            (other) =>
                other.y >= l.y + l.height &&
                other.y <= l.y + 2 * l.height &&
                (other.x - l.x).abs() <= l.height &&
                _suffix.hasMatch(other.text.trim()),
          )) {
        continue;
      }
      candidates.add(l);
      priorities[l] = switch (value) {
        _ when code => 0,
        _ when standalone && measurement => 1,
        _ when standalone => 2,
        _ when measurement => 3,
        _ when value.contains('%') => 5,
        _ when _quantity.hasMatch(value) || _ratio.hasMatch(value) => 1,
        _ when _value.hasMatch(value) && _digits.hasMatch(value) => 2,
        _ when _value.hasMatch(value) => 3,
        _ => 4,
      };
    }
    if (candidates.isEmpty) return empty;
    // In a detailed crop prefer precise codes and complete label/value pairs
    // over stray axis ticks, toolbar labels, and rapidly changing percentages.
    candidates.sort((a, b) {
      final priority = priorities[a]!.compareTo(priorities[b]!);
      if (priority != 0) return priority;
      if (priorities[a]! < 3) {
        final bySize = b.height.compareTo(a.height);
        if (bySize != 0) return bySize;
        final byLength = b.text.length.compareTo(a.text.length);
        if (byLength != 0) return byLength;
      }
      final byRow = a.y.compareTo(b.y);
      return byRow == 0 ? a.x.compareTo(b.x) : byRow;
    });
    // A busy sidebar may contain many identifiers. Reserve bands for values
    // as well; the native recognizer still receives one bounded contact sheet.
    final selected = detail
        ? candidates.take(8).toList()
        : [
            ...candidates.where((l) => priorities[l] == 0).take(4),
            ...candidates.where((l) => priorities[l] != 0).take(4),
          ];
    if (!active()) return empty;
    final reads = await recognizer.reread(png, selected, detail: detail);
    if (!active() || reads.length != selected.length) return empty;
    if (reads.any(
      (r) => _sensitive.hasMatch(r) || containsSensitiveOutput(r),
    )) {
      return empty;
    }
    final confirmed = <String>{};
    final located = <String>{};
    final checkedAmounts = <String>{};
    final disputed = <String>{};
    for (var i = 0; i < selected.length; i++) {
      final original = _plain(selected[i].text);
      final check = _plain(reads[i]);
      if (check.isEmpty || _unsafe.hasMatch(reads[i])) continue;
      final reread = _uniqueAmounts([check]);
      // Keep a stand-alone value next to its actual image coordinates.
      // Competing values with the same unit are not interchangeable.
      if (!detail &&
          _standalone.hasMatch(original) &&
          reread.contains(_amounts(original).singleOrNull)) {
        located.add('$original @${selected[i].x},${selected[i].y}');
      }
      checkedAmounts.addAll(
        _amounts(original)
            .where((value) => unique.contains(value) && reread.contains(value)),
      );
      if (detail && original == check) {
        confirmed.add(check);
        continue;
      }
      final ids = _identifiers(check).toSet();
      for (final id in _identifiers(original)) {
        if (ids.contains(id)) {
          confirmed.add(id);
        } else if (ids.isNotEmpty) {
          disputed.add(id);
        }
      }
    }
    // Never join fragments or silently turn a disagreement into evidence.
    final values = <String>[];
    var remaining = detail ? 240 : 64;
    for (final item in confirmed) {
      if (item.length > remaining || values.length >= (detail ? 8 : 2)) {
        continue;
      }
      if (confirmed.any(
        (longer) =>
            longer.length > item.length &&
            longer.startsWith(item) &&
            _code.hasMatch(item),
      )) {
        continue;
      }
      values.add(item);
      remaining -= item.length;
    }
    for (final field in located.take(2)) {
      if (field.length > remaining) continue;
      values.add(field);
      remaining -= field.length;
    }
    return DesktopText(
      matches: List.unmodifiable(values),
      measurements: List.unmodifiable(checkedAmounts),
      conflict: disputed.difference(confirmed).isNotEmpty,
    );
  }
}
