part of 'agent_api_codec.dart';

abstract final class _GeminiCodec {
  static final _tools = _toolList([
    {'functionDeclarations': _toolList(AgentApiCodec.tools.map(_declaration))},
  ]);
  static final _development = _toolList([
    {
      'functionDeclarations': _toolList(
        AgentApiCodec._withCode.map(_declaration),
      ),
    },
  ]);

  static Map<String, Object> request(
    String system,
    List<AgentTurn> turns,
    String scope,
    bool remoteCode,
    List<Map<String, Object>>? projectTools,
    AiReasoningEffort effort,
  ) {
    final contents = <Map<String, Object>>[];
    void addContent(String role, List<Map<String, dynamic>> parts) {
      if (parts.isEmpty) return;
      if (contents.isNotEmpty && contents.last['role'] == role) {
        (contents.last['parts']! as List<Map<String, dynamic>>).addAll(parts);
      } else {
        contents.add(_content(role, List<Map<String, dynamic>>.of(parts)));
      }
    }

    for (var i = 0; i < turns.length; i++) {
      final turn = turns[i];
      if (turn.role == 'user') {
        addContent('user', [
          {'text': turn.text},
        ]);
        continue;
      }
      if (turn.role != 'assistant') continue;

      final results = <String?, String>{};
      while (i + 1 < turns.length && turns[i + 1].role == 'tool') {
        final result = turns[++i];
        results[result.toolCallId] = result.text;
      }
      final nativeCalls = turn.geminiParts
          .map((part) => part['functionCall'])
          .whereType<Map<String, dynamic>>()
          .toList();
      if (turn.geminiParts.isNotEmpty &&
          turn.geminiScope == scope &&
          nativeCalls.length == turn.calls.length &&
          turn.calls.every((call) => results.containsKey(call.id))) {
        addContent('model', turn.geminiParts);
        if (turn.calls.isNotEmpty) {
          // Parallel calls are answered together, in the model's original order.
          addContent('user', [
            for (var index = 0; index < turn.calls.length; index++)
              {
                'functionResponse': {
                  'name': turn.calls[index].name,
                  if (nativeCalls[index]['id'] case final String id
                      when id.isNotEmpty)
                    'id': id,
                  'response': {'output': results[turn.calls[index].id]!},
                },
              },
          ]);
        }
      } else {
        // History from a different model has no valid Gemini signatures.
        final parts = [
          if (turn.text.isNotEmpty) {'text': turn.text},
          for (final call in turn.calls)
            if (results[call.id] case final String output)
              {'text': 'Tool result (${call.name}):\n$output'},
        ];
        addContent('model', parts);
      }
    }
    return {
      'systemInstruction': {
        'parts': [
          {'text': system},
        ],
      },
      'contents': contents,
      if (effort != AiReasoningEffort.auto)
        'generationConfig': {
          'thinkingConfig': {'thinkingLevel': effort.name.toUpperCase()},
        },
      'tools': projectTools != null
          ? [
              {
                'functionDeclarations': _toolList(
                  projectTools.map(_declaration),
                ),
              },
            ]
          : remoteCode
          ? _development
          : _tools,
    };
  }

  static Map<String, Object> _declaration(Map<String, Object> tool) {
    final schema = tool['parameters']! as Map<String, Object>;
    return {
      'name': tool['name']!,
      'description': tool['description']!,
      if ((schema['properties']! as Map<String, Object>).isNotEmpty)
        'parameters': _schema(schema),
    };
  }

  // Several compatible gateways accept the original Gemini Schema fields only.
  static Map<String, Object> _schema(Map<String, Object> schema) =>
      Map.unmodifiable({
        for (final entry in schema.entries)
          if (entry.key == 'properties')
            'properties': Map<String, Object>.unmodifiable({
              for (final property
                  in (entry.value as Map<String, Object>).entries)
                property.key: _schema(property.value as Map<String, Object>),
            })
          else if (entry.key == 'items')
            'items': _schema(entry.value as Map<String, Object>)
          else if (entry.key == 'type')
            'type': (entry.value as String).toUpperCase()
          else if (entry.key != 'additionalProperties')
            entry.key: entry.value,
      });

  static Map<String, Object> _content(
    String role,
    List<Map<String, dynamic>> parts,
  ) => {'role': role, 'parts': parts};

  static AgentReply parse(Map<String, dynamic> data, String? scope) {
    final candidate = (data['candidates'] as List<dynamic>)
        .cast<Map<String, dynamic>>()
        .firstWhere((candidate) => (candidate['index'] ?? 0) == 0);
    final reason = candidate['finishReason'];
    if (reason != null && reason != 'STOP' && reason != 'MAX_TOKENS') {
      throw const FormatException();
    }
    final content = candidate['content'] as Map<String, dynamic>;
    final parts = (content['parts'] as List<dynamic>)
        .cast<Map<String, dynamic>>();
    final text = StringBuffer();
    final reasoning = StringBuffer();
    final calls = <AgentToolCall>[];
    String? batch;
    for (final part in parts) {
      if (part['text'] case final String value) {
        (part['thought'] == true ? reasoning : text).write(value);
      }
      if (part['functionCall'] != null) {
        final function = part['functionCall'] as Map<String, dynamic>;
        if (function['willContinue'] == true ||
            function['partialArgs'] != null) {
          throw const FormatException();
        }
        final name = function['name'] as String;
        if (name.isEmpty) throw const FormatException();
        final id = function['id'] as String?;
        calls.add(
          AgentToolCall(
            // The native ID is optional. An internal ID pairs results when absent.
            id: id != null && id.isNotEmpty
                ? id
                : 'gemini_${batch ??= _newBatchId()}_${calls.length}',
            name: name,
            arguments: function['args'] as Map<String, dynamic>? ?? const {},
          ),
        );
      }
    }
    AgentApiCodec._validateReply(text, calls);
    final usage = AgentInputUsage.parse(AiApiFormat.gemini, data);
    return AgentReply(
      AgentTurn(
        'assistant',
        text.toString(),
        calls: calls,
        geminiParts: List.unmodifiable(parts),
        geminiScope: scope,
      ),
      truncated: reason == 'MAX_TOKENS',
      reasoning: reasoning.toString(),
      usage: usage,
      contextTokens: AgentContextSample.responseTokens(
        AiApiFormat.gemini,
        data,
        usage,
      ),
    );
  }

  static String _newBatchId() {
    final random = Random.secure();
    return base64UrlEncode(List.generate(12, (_) => random.nextInt(256)));
  }
}
