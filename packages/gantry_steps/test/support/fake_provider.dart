import 'dart:convert';

import 'package:ohlhof_software_ai_core/call.dart';
import 'package:ohlhof_software_ai_core/providers.dart' show StructuredProvider;
import 'package:ohlhof_software_ai_core/usage.dart';

/// A provider that answers from a queue: a Map becomes the call's JSON, any
/// other object is thrown. Every request is recorded.
class FakeProvider implements StructuredProvider {
  /// Creates a fake provider with queued [responses].
  FakeProvider(this.id, List<Object> responses, {this.inputTokens = 1000, this.outputTokens = 100})
    : _queue = List<Object>.of(responses);

  @override
  final String id;

  /// Input tokens reported per call.
  final int inputTokens;

  /// Output tokens reported per call.
  final int outputTokens;

  final List<Object> _queue;

  /// Every request received, in order.
  final List<StructuredRequest> requests = [];

  /// Responses still queued.
  int get remaining => _queue.length;

  @override
  Future<StructuredResult> execute(StructuredRequest r) async {
    requests.add(r);
    if (_queue.isEmpty) {
      throw StateError('FakeProvider "$id": no response queued for model ${r.model}');
    }
    final next = _queue.removeAt(0);
    if (next is Map) {
      final json = Map<String, dynamic>.from(next);
      return StructuredResult(
        json: json,
        usage: CallUsage(
          provider: id,
          model: r.model,
          inputTokens: inputTokens,
          outputTokens: outputTokens,
          durationMs: 1,
        ),
        rawResponse: jsonEncode(json),
        providerId: id,
      );
    }
    throw next;
  }
}
