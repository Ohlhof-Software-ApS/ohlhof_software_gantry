export '../server/debug_log.dart';

/// Max chars of the error text in one voice-call log line.
const int kVoiceCallLogErrorChars = 300;

/// One voice-call log line: voice, route, input and output tokens, cost (or unknown), duration and error (or -), plus room, turn and model when given.
String voiceCallLogLine({
  required String voice,
  required String route,
  int inputTokens = 0,
  int outputTokens = 0,
  double? costUsd,
  int ms = 0,
  String error = '',
  String? room,
  int? turnId,
  String? model,
}) {
  var err = error.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (err.length > kVoiceCallLogErrorChars) err = err.substring(0, kVoiceCallLogErrorChars);
  final cost = costUsd == null ? 'unknown' : '\$${costUsd.toStringAsFixed(4)}';
  final extra = StringBuffer();
  if (room != null && room.isNotEmpty) extra.write(' room=$room');
  if (turnId != null) extra.write(' turn=$turnId');
  if (model != null && model.isNotEmpty) extra.write(' model=$model');
  return 'voice=$voice route=${route.isEmpty ? '-' : route} in=$inputTokens out=$outputTokens cost=$cost '
      'ms=$ms error=${err.isEmpty ? '-' : err}$extra';
}
