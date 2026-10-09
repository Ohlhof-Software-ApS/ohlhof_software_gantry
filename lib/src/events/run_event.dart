/// Run events: the append-only, AI-readable trail of a run
/// (`events.jsonl`) and the one-line rendering used for `run.log`.
library;

/// The event type vocabulary of `events.jsonl`.
abstract final class RunEventType {
  /// The engine started or resumed executing the run.
  static const String runStarted = 'run_started';

  /// A step started.
  static const String stepStarted = 'step_started';

  /// A step finished (or was skipped).
  static const String stepFinished = 'step_finished';

  /// An AI call was dispatched.
  static const String callStarted = 'call_started';

  /// An AI call failed retryably and waits for the next attempt.
  static const String callRetry = 'call_retry';

  /// An AI call finished (ok or failed).
  static const String callFinished = 'call_finished';

  /// Generated files were written into a workspace.
  static const String filesApplied = 'files_applied';

  /// A gate ran on the unchanged baseline.
  static const String gateBaseline = 'gate_baseline';

  /// A gate ran on the changed code.
  static const String gateResult = 'gate_result';

  /// A gate failure was classified.
  static const String classification = 'classification';

  /// A triage or review finding.
  static const String finding = 'finding';

  /// A decision was escalated to a human.
  static const String escalation = 'escalation';

  /// A human (or a stored answer) answered an escalation.
  static const String answer = 'answer';

  /// A stop rule (wall time, cost fuse, loop rules) fired.
  static const String stopRule = 'stop_rule';

  /// The run's cost changed.
  static const String costUpdate = 'cost_update';

  /// Cancellation was requested.
  static const String cancelRequested = 'cancel_requested';

  /// The run reached its final status.
  static const String runFinished = 'run_finished';

  /// Informational note.
  static const String info = 'info';

  /// Something worth a human's attention that did not stop the run.
  static const String warning = 'warning';

  /// Every known event type.
  static const List<String> all = [
    runStarted,
    stepStarted,
    stepFinished,
    callStarted,
    callRetry,
    callFinished,
    filesApplied,
    gateBaseline,
    gateResult,
    classification,
    finding,
    escalation,
    answer,
    stopRule,
    costUpdate,
    cancelRequested,
    runFinished,
    info,
    warning,
  ];
}

/// One line of `events.jsonl`.
class RunEvent {
  /// Creates an event.
  const RunEvent({
    required this.ts,
    required this.seq,
    required this.runId,
    required this.type,
    this.step,
    this.data = const {},
  });

  /// When the event happened (UTC).
  final DateTime ts;

  /// Monotonic sequence number within the run (survives resume).
  final int seq;

  /// The run id.
  final String runId;

  /// One of [RunEventType].
  final String type;

  /// The step type the event belongs to, or null for run-level events.
  final String? step;

  /// Event payload (already redacted when written by a run folder).
  final Map<String, Object?> data;

  /// Parses one events.jsonl line.
  factory RunEvent.fromJson(Map<String, dynamic> json) {
    final raw = json['data'];
    final rawSeq = json['seq'];
    return RunEvent(
      ts:
          DateTime.tryParse('${json['ts'] ?? ''}')?.toUtc() ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      seq: rawSeq is num ? rawSeq.toInt() : int.tryParse('${rawSeq ?? ''}') ?? 0,
      runId: '${json['runId'] ?? ''}',
      type: '${json['type'] ?? ''}',
      step: json['step'] == null ? null : '${json['step']}',
      data: raw is Map ? raw.map((k, v) => MapEntry('$k', v)) : const {},
    );
  }

  /// JSON representation (the events.jsonl line).
  Map<String, Object?> toJson() => {
    'ts': ts.toUtc().toIso8601String(),
    'seq': seq,
    'runId': runId,
    'type': type,
    'step': step,
    'data': data,
  };

  static const List<String> _textKeys = ['message', 'question', 'summary', 'note', 'reason', 'error'];

  /// A short one-line summary of [data] for run.log.
  String summary({int maxChars = 240}) {
    String? text;
    String? textKey;
    for (final key in _textKeys) {
      final value = data[key];
      if (value is String && value.trim().isNotEmpty) {
        text = value;
        textKey = key;
        break;
      }
    }
    final scalars = <String>[];
    for (final entry in data.entries) {
      if (entry.key == textKey) continue;
      final v = entry.value;
      if (v is num || v is bool || (v is String && v.length <= 80)) scalars.add('${entry.key}=$v');
    }
    final parts = <String>[?text, if (scalars.isNotEmpty) scalars.join(' ')];
    var line = parts.join(' | ').replaceAll(RegExp(r'\s+'), ' ').trim();
    if (line.length > maxChars) line = '${line.substring(0, maxChars)}...';
    return line;
  }

  /// `HH:MM:SS [step] type: short summary` (local time).
  String toLogLine() {
    final t = ts.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(t.hour)}:${two(t.minute)}:${two(t.second)} [${step ?? '-'}] $type: ${summary()}';
  }
}
