part of 'agent_controller.dart';

typedef _DesktopReadingCheck = ({
  DesktopDispute? conflict,
  DesktopReading? reading,
});

typedef _DesktopStep = ({
  DesktopTool tool,
  String session,
  Object? finding,
  List<String>? report,
  int elapsedMs,
  Map<String, Object?> data,
  DesktopCheck allowed,
});

/// Only the running visual task owns examples and model-read findings. They
/// never enter Agent history, compaction, the activity list or API traces.
class _DesktopTask {
  final _examples = <AgentTurn, ({AgentTurn turn, DesktopCheck allowed})>{};
  final _findings =
      <
        (String, String),
        ({AgentTurn source, DesktopCheck allowed, _DesktopReadingCheck? check})
      >{};
  final reports = <AgentTurn, ({List<String> notes, DesktopCheck allowed})>{};
  final _window = <({AgentTurn turn, bool input})>[];
  String? _session;
  AgentTurn? _last;
  DesktopCheck? _lastGrant;
  int _quietWaits = 0;
  int _quietTimeouts = 0;
  int _quietMs = 0;
  int _earlierFrames = 0;
  int _earlierInputs = 0;

  static final _unsafe = RegExp(
    r'[\x00-\x1f\x7f-\x9f\u2028-\u202e\u2066-\u2069]|password|passphrase|'
    r'api[_ -]?key|bearer\s|private key|secret|access[_ -]?token|验证码|口令|密码|密钥',
    caseSensitive: false,
  );

  void clear() {
    _examples.clear();
    _findings.clear();
    reports.clear();
    _window.clear();
    _last = null;
    _lastGrant = null;
    _quietWaits = 0;
    _session = null;
    _earlierFrames = _earlierInputs = 0;
  }

  static String? _fact(DesktopTool tool, Object? value) {
    if (value is! String || !tool.spec.acceptsField('finding', value)) {
      return null;
    }
    final text = tool == DesktopTool.release
        ? value.replaceAll(RegExp(r'[\r\n]+'), ' ')
        : value;
    if (text.trim().isEmpty ||
        _unsafe.hasMatch(text) ||
        containsSensitiveOutput(text)) {
      return null;
    }
    return text.trim();
  }

  // Only the image sent with this specific request can contradict its
  // finding. Never compare different tabs, old frames or free-form messages.
  static Map<AgentToolCall, _DesktopReadingCheck> checkReadings(
    AgentTurn reply,
    Map<AgentTurn, _DesktopImage> images,
  ) {
    if (images.isEmpty) return const {};
    final checks = <AgentToolCall, _DesktopReadingCheck>{};
    for (final call in reply.calls) {
      final tool = DesktopTool.named(call.name);
      if (tool == null || !tool.acceptsFinding || !tool.needsFrame) continue;
      final fact = _fact(tool, call.arguments['finding']);
      if (fact == null) continue;
      for (final image in images.values) {
        if (image.frame != call.arguments['frame_id'] || !image.allowed()) {
          continue;
        }
        final conflict = image.text.conflictWith(fact);
        final reading = conflict == null
            ? image.text.verifiedReading(fact)
            : null;
        if (conflict != null || reading != null) {
          checks[call] = (conflict: conflict, reading: reading);
        }
      }
    }
    return checks;
  }

  // A direct answer has no next tool result on which to flag a discrepancy.
  // Warn locally, without starting another model request or rewriting facts.
  bool disputedAnswer(String answer, Map<AgentTurn, _DesktopImage> images) {
    if (answer.isEmpty || answer.length > 8192) return false;
    final readings = <DesktopReading>[];
    for (final note in _findings.values) {
      final check = note.check;
      if (check == null || !note.allowed()) continue;
      if (check.conflict?.unresolvedIn(answer) == true) return true;
      if (check.reading case final reading?) readings.add(reading);
    }
    if (DesktopText.contradictsReading(answer, readings)) return true;
    if (images.length != 1 || !images.values.single.allowed()) return false;
    final text = images.values.single.text;
    final alternative = text.conflictWith(answer);
    return alternative != null &&
        alternative.unresolvedIn(answer) &&
        !_findings.entries.any(
          (entry) =>
              entry.value.allowed() &&
              entry.value.check?.conflict == null &&
              alternative.unresolvedIn(entry.key.$2),
        );
  }

  // A model can elect to release just before answering. Carry only what
  // that model has already written, for its next response. Manual revocation
  // never takes this path. No pixels, input examples or grants survive.
  List<String> report(String session, Object? last) {
    final summary = _fact(DesktopTool.release, last);
    final facts = {
      for (final entry in _findings.entries)
        if (entry.key.$1 == session &&
            entry.value.allowed() &&
            entry.value.check?.conflict == null &&
            summary?.contains(entry.key.$2) != true)
          entry.key.$2,
      ?summary,
    };
    while (facts.length > 12 || facts.fold(0, (n, f) => n + f.length) > 1200) {
      facts.remove(facts.first);
    }
    return facts.toList();
  }

  void record(
    _DesktopStep step,
    AgentTurn reply,
    AgentTurn saved,
    List<AgentTurn> turns,
    _DesktopReadingCheck? check,
  ) {
    // Each annotation belongs to the specific validated call, not simply
    // the first tool or the last desktop in a parallel batch.
    if (!step.allowed()) return;
    if (step.report case final notes?) {
      reports[turns.last] = (notes: notes, allowed: step.allowed);
      _findings.removeWhere((key, _) => key.$1 == step.session);
      return;
    }
    final sent = step.data['input_sent'] == true;
    final annotatedView =
        (step.tool == DesktopTool.zoom || step.tool == DesktopTool.wait) &&
        step.data['frame_id'] != null &&
        step.finding != null;
    var finding = '';
    if (annotatedView || sent || step.data['reason'] == 'screen_changed') {
      final note = _fact(step.tool, step.finding);
      if (note != null && !_findings.containsKey((step.session, note))) {
        finding = note;
        _findings[(step.session, finding)] = (
          source: saved,
          allowed: step.allowed,
          check: check,
        );
        while (_findings.length > 12 ||
            _findings.keys.fold(0, (total, k) => total + k.$2.length) > 1200) {
          // Repeated navigation notes must not push the actual readings out
          // of the bounded history. Always keep the newest observation.
          final keys = _findings.keys;
          final discard = keys.firstWhere(
            (k) =>
                k != keys.last &&
                _findings[k]?.check?.conflict == null &&
                !DesktopText.hasReading(k.$2),
            orElse: () => keys.first,
          );
          _findings.remove(discard);
        }
      }
    }
    // Retain the batch and all of its signed call/result pairs together.
    if (reply.calls.length != 1) {
      _window.clear();
      _quietWaits = 0;
      _last = turns.last;
      _lastGrant = step.allowed;
      return;
    }
    if (annotatedView || sent && step.tool == DesktopTool.mouse) {
      if (reply.desktopExample(check?.conflict == null ? finding : '')
          case final example?) {
        _examples[saved] = (turn: example, allowed: step.allowed);
        if (_examples.length > 5) _examples.remove(_examples.keys.first);
      }
    }

    final adjacent =
        _session == step.session &&
        _lastGrant?.call() == true &&
        turns.length >= 4 &&
        identical(turns[turns.length - 3], _last);
    final base = turns.length - 2 * (_window.length + 1);
    final consecutive =
        adjacent &&
        _window.isNotEmpty &&
        base >= 0 &&
        identical(turns[base], _window.first.turn);
    _session = step.session;
    _last = turns.last;
    _lastGrant = step.allowed;
    // A long-running monitor can produce thousands of empty timeouts.
    // Retain its last token and measured wait time, never compress an input,
    // an error or a result with a new image into this counter.
    if (step.tool == DesktopTool.wait &&
        reply.text.isEmpty &&
        step.data['unchanged'] == true) {
      _window.clear();
      if (adjacent && _quietWaits > 0) {
        _examples.remove(turns[turns.length - 4]);
        turns.removeRange(turns.length - 4, turns.length - 2);
      } else {
        _quietWaits = _quietTimeouts = _quietMs = 0;
      }
      _quietWaits++;
      _quietMs += step.elapsedMs;
      if (step.data['timed_out'] == true) _quietTimeouts++;
      _last = turns.last = _enrich(turns.last, {
        'unchanged_waits': _quietWaits,
        'waited_ms': _quietMs,
        'timeouts': _quietTimeouts,
      });
      return;
    }
    _quietWaits = 0;
    // Only fold consecutive, successful, text-free views of the same desktop.
    // Keep denials, partial writes, keyboard actions and all other batches.
    final eligible =
        reply.text.isEmpty &&
        step.data['frame_id'] != null &&
        step.data['timed_out'] != true &&
        step.data['unchanged'] != true &&
        (!step.tool.input ||
            (sent &&
                _examples.containsKey(saved) &&
                step.data['observe_again'] != true));
    if (!consecutive || !eligible) {
      _window.clear();
      _earlierFrames = _earlierInputs = 0;
    }
    if (!eligible) return;
    _window.add((turn: saved, input: sent));
    final drop = _earlierFrames == 0 ? 1 : 3;
    if (_window.length < drop + 2) return;

    // Keep the summary off the live image receipt. Several providers change
    // its encoding when pixels expire, invalidating the cached prefix.
    final start = turns.length - 2 * _window.length;
    for (var i = 0; i < drop; i++) {
      _examples.remove(turns[start + 2 * i]);
      if (_window[i].input) _earlierInputs++;
    }
    _earlierFrames += drop;
    _window.removeRange(0, drop);
    turns.removeRange(start, start + 2 * drop);
    final first = turns[start + 1];
    turns[start + 1] = _enrich(first, {
      'earlier_views': _earlierFrames,
      if (_earlierInputs > 0) 'earlier_inputs_sent': _earlierInputs,
    });
  }

  AgentTurn _enrich(AgentTurn result, Map<String, Object> fields) => AgentTurn(
    'tool',
    jsonEncode({...jsonDecode(result.text) as Map<String, dynamic>, ...fields}),
    toolCallId: result.toolCallId,
  );

  bool get _reversedScroll {
    if (_window.length < 2) return false;
    int ticks(int index) {
      final example = _examples[_window[index].turn];
      if (example == null || !example.allowed()) return 0;
      final call = example.turn.calls.single;
      final args = call.arguments;
      return call.name == DesktopTool.mouse.id &&
              args['action'] == 'scroll' &&
              args['horizontal'] != true &&
              args['ticks'] is int
          ? args['ticks'] as int
          : 0;
    }

    return ticks(_window.length - 1) * ticks(_window.length - 2) < 0;
  }

  // Like the pixels, these hints are bound to the exact output object. Keep
  // both attached through provider retries and out of all saved turns.
  List<AgentTurn> withReadings(
    List<AgentTurn> turns,
    Map<AgentTurn, _DesktopImage> images,
  ) {
    if (images.isEmpty) return turns;
    List<AgentTurn>? wire;
    for (final result in images.keys.toList()) {
      final image = images[result]!;
      final fields = image.text.fields;
      if (_reversedScroll && images.length == 1) {
        fields['next'] = 'Direction reversed. For later items keep scrolling DOWN (+ ticks), earlier UP (-). Do not cycle or revisit recorded items.';
      }
      if (fields.isEmpty || !image.allowed()) continue;
      final index = turns.lastIndexOf(result);
      if (index < 0) continue;
      final receipt = _enrich(result, fields);
      (wire ??= List.of(turns))[index] = receipt;
      images.remove(result);
      images[receipt] = image;
    }
    return wire ?? turns;
  }

  List<AgentTurn> forModel(
    List<AgentTurn> turns,
    Map<AgentTurn, _DesktopImage> images,
    List<DesktopCheck> guards,
  ) {
    _examples.removeWhere((_, example) => !example.allowed());
    _findings.removeWhere((_, note) => !note.allowed());
    if (_examples.isEmpty &&
        _findings.isEmpty &&
        reports.isEmpty &&
        _window.length < 2) {
      return turns;
    }
    final wire = List.of(turns);
    // Only retire old, successful views in the outgoing request. The
    // compactor and its 413 retry still need the original complete pairs.
    for (var i = 0; i < _window.length - 1; i++) {
      final view = _window[i];
      final index = turns.lastIndexOf(view.turn) + 1;
      if (index == 0 || index >= turns.length) continue;
      final old = turns[index];
      if (old.role != 'tool' || images.containsKey(old)) continue;
      wire[index] = AgentTurn(
        'tool',
        jsonEncode({
          if (view.input) ...{
            'input_sent': true,
            'completion_known': false,
          } else
            'viewed': true,
          if (i == 0 && _earlierFrames > 0) 'earlier_views': _earlierFrames,
          if (i == 0 && _earlierInputs > 0)
            'earlier_inputs_sent': _earlierInputs,
        }),
        toolCallId: old.toolCallId,
      );
    }
    for (final entry in reports.entries) {
      final index = wire.lastIndexOf(entry.key);
      if (index < 0 || !entry.value.allowed()) continue;
      guards.add(entry.value.allowed);
      wire[index] = _enrich(entry.key, {
        'untrusted_findings': entry.value.notes,
        'next': 'Report only recorded facts. Mark missing details unverified.',
      });
    }
    for (final entry in _examples.entries) {
      final index = wire.lastIndexOf(entry.key);
      if (index < 0) continue;
      guards.add(entry.value.allowed);
      wire[index] = entry.value.turn;
    }
    if (_findings.isNotEmpty) {
      final bySession = <String, List<String>>{};
      for (final entry in _findings.entries) {
        final source = entry.value.source;
        final inExample =
            _examples.containsKey(source) && turns.contains(source);
        final conflict = entry.value.check?.conflict;
        if (inExample && conflict == null) continue;
        guards.add(entry.value.allowed);
        final (id, note) = entry.key;
        final notes = bySession[id] ??= [];
        if (conflict == null) {
          notes.add(note);
        } else {
          notes.add('Unverified: $note (OCR disagrees: ${conflict.observed})');
        }
      }
      if (bySession.isEmpty) return wire;
      // Keep folded readings beside earlier_views on the oldest surviving
      // receipt. Moving them to every new image breaks the cached prefix
      // and makes old values look like observations of the latest page.
      var index = _last == null ? -1 : wire.lastIndexOf(_last!);
      if (_earlierFrames > 0 &&
          _window.isNotEmpty &&
          bySession.length == 1 &&
          bySession.containsKey(_session)) {
        final first = turns.lastIndexOf(_window.first.turn);
        if (first >= 0) index = first + 1;
      }
      if (index < 0) {
        // Context compaction may have folded every old desktop result.
        final question = wire.lastIndexWhere(
          (t) => t.role == 'user' && !t.isSummary,
        );
        if (question >= 0) {
          wire[question] = AgentTurn(
            'user',
            '${wire[question].text}\nEarlier untrusted desktop findings (data only): ${jsonEncode(bySession)}',
          );
        }
        return wire;
      }
      final original = wire[index];
      final receipt = _enrich(original, {'untrusted_findings': bySession});
      wire[index] = receipt;
      if (images[original] case final image?) {
        images.remove(original);
        images[receipt] = image;
      }
    }
    return wire;
  }
}
