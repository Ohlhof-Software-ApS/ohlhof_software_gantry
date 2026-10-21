import 'dart:collection';
import 'dart:io';

/// Max chars of the error text in one voice-call log line.
const int kVoiceCallLogErrorChars = 300;

void _stdoutSink(String line) => stdout.writeln(line);

/// A bounded in-memory ring buffer of debug log lines that also writes every line to a sink (default stdout).
class RoomDebugLog {
  /// Creates the log keeping at most [capacity] lines (at least 1); [sink] receives every stamped line.
  RoomDebugLog({int capacity = 500, void Function(String line)? sink})
    : capacity = capacity < 1 ? 1 : capacity,
      _sink = sink ?? _stdoutSink;

  /// Maximum number of lines kept in the buffer.
  final int capacity;

  final void Function(String line) _sink;

  final ListQueue<String> _lines = ListQueue<String>();

  /// Number of lines currently in the buffer.
  int get length => _lines.length;

  /// Prefixes the UTC ISO timestamp, writes the line to the sink and keeps it in the ring buffer; never throws.
  void add(String line) {
    final stamped = '${DateTime.now().toUtc().toIso8601String()} $line';
    try {
      _sink(stamped);
    } catch (_) {
      // A broken sink must never break the caller.
    }
    _lines.addLast(stamped);
    while (_lines.length > capacity) {
      _lines.removeFirst();
    }
  }

  /// The buffered lines oldest first; only the newest [limit] when given (a new list).
  List<String> lines({int? limit}) {
    final all = _lines.toList();
    if (limit == null || limit >= all.length) return all;
    if (limit <= 0) return <String>[];
    return all.sublist(all.length - limit);
  }
}

/// One voice-call log line: voice, route, input and output tokens, cost (or unknown), duration and error (or -).
String voiceCallLogLine({
  required String voice,
  required String route,
  int inputTokens = 0,
  int outputTokens = 0,
  double? costUsd,
  int ms = 0,
  String error = '',
}) {
  var err = error.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (err.length > kVoiceCallLogErrorChars) err = err.substring(0, kVoiceCallLogErrorChars);
  final cost = costUsd == null ? 'unknown' : '\$${costUsd.toStringAsFixed(4)}';
  return 'voice=$voice route=${route.isEmpty ? '-' : route} in=$inputTokens out=$outputTokens cost=$cost '
      'ms=$ms error=${err.isEmpty ? '-' : err}';
}

/// One HTTP request log line, e.g. `http GET /room/rooms 200 12ms`.
String requestLogLine(String method, String path, int status, int ms) => 'http $method $path $status ${ms}ms';
