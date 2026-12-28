import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../domain/ai/ai_model.dart';
import 'agent_api_codec.dart';

const _invalid = AgentApiException('AI 响应格式无效，请检查接口协议与模型');
const _interrupted = AgentApiException('AI 回复流意外中断，请重试');
typedef _SseEvent = ({String name, String data});

class AgentStreamReader {
  StreamIterator<_SseEvent>? _iterator;
  bool _cancelled = false;

  bool get cancelled => _cancelled;

  void cancel() {
    _cancelled = true;
    unawaited(_iterator?.cancel().catchError((Object _) {}));
  }

  Future<AgentReply> read(
    AiApiFormat format,
    Stream<List<int>> bytes, {
    required String responsesScope,
    required String? anthropicScope,
    String? geminiScope,
    required void Function(String text, bool reasoning) onDelta,
    void Function(Map<String, dynamic> body)? onResult,
    void Function(Map<String, dynamic> event)? onStreamError,
  }) async {
    final iterator = StreamIterator(_events(bytes));
    _iterator = iterator;
    final decoder = _Decoder(format, onDelta, onStreamError);
    try {
      if (cancelled) {
        // Start and cancel the subscription even if cancellation preceded headers.
        unawaited(
          iterator.moveNext().then<void>((_) {}, onError: (Object _) {}),
        );
        throw _interrupted;
      }
      while (!decoder.done) {
        // Chat may report usage in a separate choices: [] event after the
        // finish reason. Gateways may also close without a [DONE] event.
        final next = iterator.moveNext();
        final available = decoder.chatFinished
            ? await next.timeout(
                const Duration(seconds: 2),
                onTimeout: () => false,
              )
            : await next;
        if (!available) break;
        final event = iterator.current;
        decoder.add(event.name, event.data);
      }
      if (cancelled || (!decoder.done && !decoder.chatFinished)) {
        throw _interrupted;
      }
      final body = {...decoder.metadata, ...decoder.result()};
      onResult?.call(body);
      final reply = AgentApiCodec.parse(
        format,
        body,
        responsesScope: responsesScope,
        anthropicScope: anthropicScope,
        geminiScope: geminiScope,
      );
      return AgentReply(
        reply.turn,
        usage: reply.usage,
        contextTokens: reply.contextTokens,
        truncated: reply.truncated || decoder.incomplete,
        reasoning: reply.reasoning.isNotEmpty
            ? reply.reasoning
            : decoder.thought.toString(),
      );
    } on FormatException {
      throw _invalid;
    } on TypeError {
      throw _invalid;
    } on IOException {
      throw _interrupted;
    } finally {
      await iterator.cancel();
      _iterator = null;
    }
  }
}

Stream<_SseEvent> _events(Stream<List<int>> bytes) {
  var received = 0;
  var name = '';
  final data = <String>[];
  void flush(EventSink<_SseEvent> sink) {
    if (data.isNotEmpty) sink.add((name: name, data: data.join('\n')));
    data.clear();
    name = '';
  }

  // Transform the HTTP subscription directly so stopping an idle response
  // propagates cancellation without waiting for another event to arrive.
  return bytes
      .timeout(const Duration(seconds: 120))
      .map((chunk) {
        received += chunk.length;
        if (received > 12 * 1024 * 1024) throw _invalid;
        return chunk;
      })
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .transform(
        StreamTransformer<String, _SseEvent>.fromHandlers(
          handleData: (line, sink) {
            if (line.isEmpty) {
              flush(sink);
            } else if (line.startsWith('data:')) {
              data.add(_field(line, 5));
            } else if (line.startsWith('event:')) {
              name = _field(line, 6);
            }
          },
          handleDone: (sink) {
            flush(sink);
            sink.close();
          },
        ),
      );
}

String _field(String line, int start) =>
    line.substring(line.startsWith(' ', start) ? start + 1 : start);

class _ToolFragment {
  String? id;
  String name = '';
  final arguments = StringBuffer();
}

class _Decoder(
  final AiApiFormat format,
  final void Function(String text, bool reasoning) onDelta,
  final void Function(Map<String, dynamic> event)? onStreamError,
) {
  final metadata = <String, dynamic>{};
  bool get chatFinished =>
      format == AiApiFormat.openai && _finishReason != null;
  StringBuffer? _chatReasoning;
  final text = StringBuffer();
  final thought = StringBuffer();
  final _chatTools = <int, _ToolFragment>{};
  final _blocks = <int, Map<String, dynamic>>{};
  final _blockText = <int, StringBuffer>{};
  final _blockThinking = <int, StringBuffer>{};
  final _blockSignature = <int, StringBuffer>{};
  final _toolJson = <int, StringBuffer>{};
  final _openBlocks = <int>{};
  final _geminiParts = <Map<String, dynamic>>[];
  String? _finishReason;
  Map<String, dynamic>? _response;
  bool done = false;
  bool incomplete = false;

  void _emit(Object? value, {bool reasoning = false}) {
    if (value is! String || value.isEmpty) return;
    if (reasoning) {
      thought.write(value);
    } else if (format != AiApiFormat.anthropic &&
        format != AiApiFormat.gemini) {
      text.write(value);
    }
    onDelta(value, reasoning);
  }

  void add(String name, String data) {
    if (data.isEmpty) return;
    if (data == '[DONE]') {
      if (format != AiApiFormat.openai || _finishReason == null) {
        throw _interrupted;
      }
      done = true;
      return;
    }
    final message = jsonDecode(data) as Map<String, dynamic>;
    final type = message['type'] ?? name;
    if (type == 'error' ||
        type == 'response.failed' ||
        message['error'] != null) {
      onStreamError?.call(message);
      throw _interrupted;
    }
    // Keep provider IDs and usage alongside the assembled answer. Persisting
    // individual chunks would expose secrets split across multiple deltas.
    final fields = type == 'message_start' && message['message'] is Map
        ? message['message'] as Map
        : message;
    for (final key in const [
      'id',
      'model',
      'created',
      'modelVersion',
      'responseId',
      'usageMetadata',
    ]) {
      if (fields[key] case final value?) metadata[key] = value;
    }
    if (fields['usage'] case final Map<String, dynamic> usage) {
      metadata['usage'] = {
        ...?metadata['usage'] as Map<String, dynamic>?,
        ...usage,
      };
    }
    switch (format) {
      case AiApiFormat.openai:
        _chat(message);
      case AiApiFormat.openaiResponses:
        switch (type) {
          case 'response.output_text.delta' || 'response.refusal.delta':
            _emit(message['delta']);
          case 'response.reasoning_summary_text.delta':
            _emit(message['delta'], reasoning: true);
          case 'response.completed' || 'response.incomplete':
            _response = message['response'] as Map<String, dynamic>;
            incomplete = type == 'response.incomplete';
            done = true;
        }
      case AiApiFormat.anthropic:
        _anthropic(type, message);
      case AiApiFormat.gemini:
        _gemini(message);
    }
  }

  void _gemini(Map<String, dynamic> message) {
    final feedback = message['promptFeedback'];
    if (feedback is Map && feedback['blockReason'] != null) throw _invalid;
    final candidates = message['candidates'] as List<dynamic>?;
    final candidate = candidates
        ?.cast<Map<String, dynamic>>()
        .where((candidate) => (candidate['index'] ?? 0) == 0)
        .firstOrNull;
    if (candidate == null) return;
    final content = candidate['content'] as Map<String, dynamic>?;
    final parts = content?['parts'] as List<dynamic>?;
    if (parts != null) {
      for (final part in parts.cast<Map<String, dynamic>>()) {
        _geminiParts.add(part);
        _emit(part['text'], reasoning: part['thought'] == true);
      }
    }
    if (candidate['finishReason'] case final String reason
        when reason.isNotEmpty && reason != 'FINISH_REASON_UNSPECIFIED') {
      _finishReason = reason;
      done = true;
    }
  }

  void _chat(Map<String, dynamic> message) {
    if (chatFinished) {
      if (message['usage'] case final Map<String, dynamic> usage
          when usage.isNotEmpty) {
        done = true;
      }
      return;
    }
    final choices = message['choices'];
    if (choices is! List || choices.isEmpty) return;
    final choice = choices
        .cast<Map<String, dynamic>>()
        .where((choice) => (choice['index'] ?? 0) == 0)
        .firstOrNull;
    if (choice == null) return;
    final delta = choice['delta'] as Map<String, dynamic>?;
    if (delta != null) {
      _emit(delta['content']);
      _emit(delta['refusal']);
      if (delta['reasoning_content'] case final String value) {
        (_chatReasoning ??= StringBuffer()).write(value);
      }
      _emit(delta['reasoning_content'] ?? delta['reasoning'], reasoning: true);
      if (delta['tool_calls'] case final List<dynamic> fragments) {
        for (final raw in fragments) {
          final fragment = raw as Map<String, dynamic>;
          final index = fragment['index'] as int;
          if (index < 0 || index >= 8) throw _invalid;
          final tool = _chatTools.putIfAbsent(index, _ToolFragment.new);
          if (fragment['id'] case final String id when id.isNotEmpty) {
            if (tool.id != null && tool.id != id) throw _invalid;
            tool.id = id;
          }
          if (fragment['function'] case final Map<String, dynamic> function) {
            if (function['name'] case final String name
                when name != tool.name) {
              tool.name += name;
            }
            if (function['arguments'] case final String arguments) {
              tool.arguments.write(arguments);
            }
          }
        }
      }
    }
    if (choice['finish_reason'] case final String reason
        when reason.isNotEmpty) {
      _finishReason = reason;
      incomplete = reason == 'length' || reason == 'content_filter';
      final usage = message['usage'];
      done = usage is Map && usage.isNotEmpty;
    }
  }

  void _anthropic(Object? type, Map<String, dynamic> message) {
    if (type == 'message_delta') {
      final delta = message['delta'] as Map<String, dynamic>;
      _finishReason = delta['stop_reason'] as String?;
      incomplete = _finishReason == 'max_tokens' || _finishReason == 'refusal';
      return;
    }
    if (type == 'message_stop') {
      if (_openBlocks.isNotEmpty || _finishReason == null) throw _interrupted;
      done = true;
      return;
    }
    if (type != 'content_block_start' &&
        type != 'content_block_delta' &&
        type != 'content_block_stop') {
      return;
    }
    final index = message['index'] as int;
    if (index < 0 || index >= 512) throw _invalid;
    if (type == 'content_block_start') {
      if (_blocks.containsKey(index)) throw _invalid;
      final block = Map<String, dynamic>.of(
        message['content_block'] as Map<String, dynamic>,
      );
      _blocks[index] = block;
      _openBlocks.add(index);
      if (block['type'] == 'text') {
        if (block['text'] case final String initial when initial.isNotEmpty) {
          _blockText.putIfAbsent(index, StringBuffer.new).write(initial);
          _emit(initial);
        }
      }
      if (block['type'] == 'thinking') {
        if (block['thinking'] case final String initial
            when initial.isNotEmpty) {
          _blockThinking.putIfAbsent(index, StringBuffer.new).write(initial);
          _emit(initial, reasoning: true);
        }
        if (block['signature'] case final String initial
            when initial.isNotEmpty) {
          _blockSignature.putIfAbsent(index, StringBuffer.new).write(initial);
        }
      }
      return;
    }
    if (!_openBlocks.contains(index)) throw _invalid;
    final block = _blocks[index]!;
    if (type == 'content_block_stop') {
      _openBlocks.remove(index);
      final textBuf = _blockText.remove(index);
      if (textBuf != null) block['text'] = textBuf.toString();
      final thinkingBuf = _blockThinking.remove(index);
      if (thinkingBuf != null) block['thinking'] = thinkingBuf.toString();
      final signatureBuf = _blockSignature.remove(index);
      if (signatureBuf != null) block['signature'] = signatureBuf.toString();
      final json = _toolJson.remove(index);
      if (json?.isNotEmpty == true) {
        block['input'] = jsonDecode(json.toString()) as Map<String, dynamic>;
      }
      return;
    }
    final delta = message['delta'] as Map<String, dynamic>;
    switch ((block['type'], delta['type'])) {
      case ('text', 'text_delta'):
        final part = delta['text'] as String;
        _blockText.putIfAbsent(index, StringBuffer.new).write(part);
        _emit(part);
      case ('thinking', 'thinking_delta'):
        final part = delta['thinking'] as String;
        _blockThinking.putIfAbsent(index, StringBuffer.new).write(part);
        _emit(part, reasoning: true);
      case ('thinking', 'signature_delta'):
        final part = delta['signature'] as String;
        _blockSignature.putIfAbsent(index, StringBuffer.new).write(part);
      case ('tool_use', 'input_json_delta'):
        _toolJson
            .putIfAbsent(index, StringBuffer.new)
            .write(delta['partial_json'] as String);
    }
  }

  Map<String, dynamic> result() => switch (format) {
    AiApiFormat.openaiResponses => _response ?? (throw _invalid),
    AiApiFormat.anthropic => {
      'stop_reason': _finishReason,
      'content': [
        for (final index in (_blocks.keys.toList()..sort())) _blocks[index]!,
      ],
    },
    AiApiFormat.gemini => {
      'candidates': [
        {
          'finishReason': _finishReason,
          'content': {'role': 'model', 'parts': _geminiParts},
        },
      ],
    },
    AiApiFormat.openai => {
      'choices': [
        {
          'finish_reason': _finishReason,
          'message': {
            'content': text.toString(),
            'reasoning_content': ?_chatReasoning?.toString(),
            if (_chatReasoning == null && thought.isNotEmpty)
              'reasoning': thought.toString(),
            'tool_calls': [
              for (final index in (_chatTools.keys.toList()..sort()))
                {
                  'id': _chatTools[index]!.id,
                  'function': {
                    'name': _chatTools[index]!.name,
                    'arguments': _chatTools[index]!.arguments.toString(),
                  },
                },
            ],
          },
        },
      ],
    },
  };
}
