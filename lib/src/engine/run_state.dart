/// Run state (`state.json`) and the active-time clock of a run.
library;

/// `$1.23` for [usd] with [digits] decimals.
String formatUsd(double usd, {int digits = 2}) => '\$${usd.toStringAsFixed(digits)}';

int _intOf(Object? v, int fallback) => v is num ? v.toInt() : int.tryParse('${v ?? ''}') ?? fallback;

double _doubleOf(Object? v, double fallback) => v is num ? v.toDouble() : double.tryParse('${v ?? ''}') ?? fallback;

DateTime? _dateOf(Object? v) => v == null ? null : DateTime.tryParse('$v')?.toUtc();

String? _strOrNull(Object? v) => v == null || '$v'.isEmpty ? null : '$v';

/// The lifecycle status of a run.
enum RunStatus {
  /// Prepared, not executing yet.
  queued('queued'),

  /// Executing steps.
  running('running'),

  /// Blocked on a human answer to an escalation.
  waitingHuman('waiting_human'),

  /// All steps succeeded or were skipped and no final gate is red.
  succeeded('succeeded'),

  /// A step failed, a stop rule fired or a red outcome remained.
  failed('failed'),

  /// A human cancelled the run.
  cancelled('cancelled'),

  /// The executing process died; the run is resumable.
  interrupted('interrupted');

  const RunStatus(this.jsonName);

  /// The name used in state.json and events.
  final String jsonName;

  /// True for final statuses.
  bool get isTerminal => this == succeeded || this == failed || this == cancelled;

  /// Parses a json name (or enum name); unknown values become [interrupted].
  static RunStatus fromJson(Object? raw) {
    final s = '${raw ?? ''}';
    for (final v in values) {
      if (v.jsonName == s || v.name == s) return v;
    }
    return interrupted;
  }
}

/// The recorded result of one step.
class StepResult {
  /// Creates a step result.
  const StepResult({
    required this.index,
    required this.type,
    required this.status,
    this.startedAt,
    this.finishedAt,
    this.note = '',
  });

  /// Position in the run file's steps list.
  final int index;

  /// Step type.
  final String type;

  /// running | succeeded | red | failed | skipped.
  final String status;

  /// When the step started (null for skipped steps).
  final DateTime? startedAt;

  /// When the step finished.
  final DateTime? finishedAt;

  /// Short note from the step.
  final String note;

  /// Parses a state.json entry.
  factory StepResult.fromJson(Map<String, dynamic> json) => StepResult(
    index: _intOf(json['index'], 0),
    type: '${json['type'] ?? ''}',
    status: '${json['status'] ?? ''}',
    startedAt: _dateOf(json['startedAt']),
    finishedAt: _dateOf(json['finishedAt']),
    note: '${json['note'] ?? ''}',
  );

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'index': index,
    'type': type,
    'status': status,
    'startedAt': startedAt?.toUtc().toIso8601String(),
    'finishedAt': finishedAt?.toUtc().toIso8601String(),
    'note': note,
  };
}

/// The persisted, resumable state of a run (state.json). Mutable: the
/// engine updates it in place and persists it after every change.
class RunState {
  /// Creates a state.
  RunState({
    required this.runId,
    this.status = RunStatus.queued,
    this.currentStepIndex = 0,
    List<StepResult>? stepResults,
    this.spentUsd = 0,
    this.estimateUsd = 0,
    this.fuseMultiplier = 3,
    required this.createdAt,
    this.startedAt,
    required this.updatedAt,
    this.pid,
    this.waitingEscalationId,
    this.activeMillis = 0,
    List<String>? estimateNotes,
  }) : stepResults = stepResults ?? <StepResult>[],
       estimateNotes = estimateNotes ?? <String>[];

  /// A fresh queued state.
  factory RunState.fresh({
    required String runId,
    double estimateUsd = 0,
    double fuseMultiplier = 3,
    List<String> estimateNotes = const [],
    DateTime? now,
  }) {
    final t = (now ?? DateTime.now()).toUtc();
    return RunState(
      runId: runId,
      estimateUsd: estimateUsd,
      fuseMultiplier: fuseMultiplier,
      createdAt: t,
      updatedAt: t,
      estimateNotes: List.of(estimateNotes),
    );
  }

  /// The run id.
  final String runId;

  /// Current status.
  RunStatus status;

  /// Index of the next step to execute (resume point).
  int currentStepIndex;

  /// Results by step index.
  final List<StepResult> stepResults;

  /// Money spent so far.
  double spentUsd;

  /// The cost estimate of the run.
  double estimateUsd;

  /// Current cost fuse multiple of the estimate.
  double fuseMultiplier;

  /// When the run folder was prepared.
  final DateTime createdAt;

  /// When execution first started.
  DateTime? startedAt;

  /// Last state change.
  DateTime updatedAt;

  /// Pid of the executing process.
  int? pid;

  /// The escalation the run waits on (waiting_human only).
  String? waitingEscalationId;

  /// Wall time spent executing, excluding time in waiting_human.
  int activeMillis;

  /// How the estimate was computed (printed in the report).
  final List<String> estimateNotes;

  /// Parses state.json.
  factory RunState.fromJson(Map<String, dynamic> json) {
    final now = DateTime.now().toUtc();
    final rawResults = json['stepResults'];
    final rawNotes = json['estimateNotes'];
    return RunState(
      runId: '${json['runId'] ?? ''}',
      status: RunStatus.fromJson(json['status']),
      currentStepIndex: _intOf(json['currentStepIndex'], 0),
      stepResults: [
        if (rawResults is List)
          for (final r in rawResults)
            if (r is Map) StepResult.fromJson(Map<String, dynamic>.from(r)),
      ],
      spentUsd: _doubleOf(json['spentUsd'], 0),
      estimateUsd: _doubleOf(json['estimateUsd'], 0),
      fuseMultiplier: _doubleOf(json['fuseMultiplier'], 3),
      createdAt: _dateOf(json['createdAt']) ?? now,
      startedAt: _dateOf(json['startedAt']),
      updatedAt: _dateOf(json['updatedAt']) ?? now,
      pid: json['pid'] == null ? null : _intOf(json['pid'], 0),
      waitingEscalationId: _strOrNull(json['waitingEscalationId']),
      activeMillis: _intOf(json['activeMillis'], 0),
      estimateNotes: [
        if (rawNotes is List)
          for (final n in rawNotes) '$n',
      ],
    );
  }

  /// JSON representation (state.json).
  Map<String, Object?> toJson() => {
    'runId': runId,
    'status': status.jsonName,
    'currentStepIndex': currentStepIndex,
    'stepResults': [for (final r in stepResults) r.toJson()],
    'spentUsd': spentUsd,
    'estimateUsd': estimateUsd,
    'fuseMultiplier': fuseMultiplier,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'startedAt': startedAt?.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    'pid': pid,
    'waitingEscalationId': waitingEscalationId,
    'activeMillis': activeMillis,
    'estimateNotes': estimateNotes,
  };

  /// Replaces (or adds) the result of step [StepResult.index].
  void putStepResult(StepResult result) {
    stepResults.removeWhere((r) => r.index == result.index);
    stepResults.add(result);
    stepResults.sort((a, b) => a.index.compareTo(b.index));
  }

  /// The result of step [index], or null.
  StepResult? resultAt(int index) {
    for (final r in stepResults) {
      if (r.index == index) return r;
    }
    return null;
  }
}

/// Measures active run time: a base (from state.json) plus a stopwatch that
/// is paused while the run waits for a human.
class RunClock {
  /// Creates a paused clock starting at [baseMillis].
  RunClock(this.baseMillis);

  /// Active millis carried over from earlier executions.
  final int baseMillis;

  final Stopwatch _stopwatch = Stopwatch();

  /// Starts or continues measuring.
  void resume() => _stopwatch.start();

  /// Stops measuring (waiting for a human).
  void pause() => _stopwatch.stop();

  /// True while measuring.
  bool get isRunning => _stopwatch.isRunning;

  /// Total active millis.
  int get activeMillis => baseMillis + _stopwatch.elapsedMilliseconds;
}
