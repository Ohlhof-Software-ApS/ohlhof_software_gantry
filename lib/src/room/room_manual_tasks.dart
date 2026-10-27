import 'dart:convert';
import 'dart:io';

import 'package:gantry_steps/gantry_steps.dart' show ManualTask;

import '../server/run_queue.dart';
import 'room_store.dart';

/// The states a room manual task can have.
abstract final class ManualTaskState {
  /// Still waiting for Frank.
  static const String open = 'open';

  /// Frank did it.
  static const String done = 'done';

  /// Frank decided it is not needed.
  static const String dismissed = 'dismissed';

  /// Every manual task state.
  static const List<String> all = [open, done, dismissed];
}

/// The kind of every task collected from `derived.plan.json` (plain strings carry no kind).
const String kRoomManualTaskKind = 'other';

/// The run-folder file the manual tasks are read from.
const String kDerivedPlanFile = 'derived.plan.json';

final DateTime _epoch = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

int _intOf(Object? v) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v.trim()) ?? 0;
  return 0;
}

String _strOf(Object? v) => v == null ? '' : '$v';

DateTime _timeOf(Object? v) {
  if (v is DateTime) return v.toUtc();
  if (v is String) {
    final d = DateTime.tryParse(v.trim());
    if (d != null) return d.toUtc();
  }
  return _epoch;
}

/// One manual task of a finished run kept in the room until Frank resolves or dismisses it.
class RoomManualTask {
  /// Creates a task; id 0 means not stored yet, an epoch created or updated lets the store assign now.
  const RoomManualTask({
    this.id = 0,
    required this.runId,
    this.kind = kRoomManualTaskKind,
    this.target = '',
    required this.text,
    this.state = ManualTaskState.open,
    required this.created,
    required this.updated,
  });

  /// Id assigned by the store (0 = not stored yet).
  final int id;

  /// The run that reported the task.
  final String runId;

  /// The task kind (always `other` for tasks from derived.plan.json).
  final String kind;

  /// What the task is about ('' when unknown).
  final String target;

  /// What Frank has to do.
  final String text;

  /// A `ManualTaskState` value.
  final String state;

  /// When the task was stored (UTC).
  final DateTime created;

  /// When the task last changed (UTC).
  final DateTime updated;

  /// A copy with the given fields replaced (null keeps the current value).
  RoomManualTask copyWith({int? id, String? state, DateTime? created, DateTime? updated}) => RoomManualTask(
    id: id ?? this.id,
    runId: runId,
    kind: kind,
    target: target,
    text: text,
    state: state ?? this.state,
    created: created ?? this.created,
    updated: updated ?? this.updated,
  );

  /// The dedupe identity: run id, kind, target and trimmed text.
  String get key => '$runId\u0000$kind\u0000$target\u0000${text.trim()}';

  /// JSON representation (times as ISO-8601 UTC).
  Map<String, Object?> toJson() => {
    'id': id,
    'runId': runId,
    'kind': kind,
    'target': target,
    'text': text,
    'state': state,
    'created': created.toUtc().toIso8601String(),
    'updated': updated.toUtc().toIso8601String(),
  };

  /// Parses a task tolerantly: missing strings become '', a missing state becomes open, bad times become epoch.
  factory RoomManualTask.fromJson(Map<String, dynamic> json) {
    final state = _strOf(json['state']).trim();
    return RoomManualTask(
      id: _intOf(json['id']),
      runId: _strOf(json['runId']),
      kind: _strOf(json['kind']),
      target: _strOf(json['target']),
      text: _strOf(json['text']),
      state: state.isEmpty ? ManualTaskState.open : state,
      created: _timeOf(json['created']),
      updated: _timeOf(json['updated']),
    );
  }
}

/// The single run-folder reader: the manual task strings of `derived.plan.json` in [runFolderPath] as tasks of [runId] (kind other, empty target, deduped, placeholders skipped); never throws.
List<RoomManualTask> readRunManualTasks(String runFolderPath, String runId, {DateTime? now}) {
  final at = now ?? _epoch;
  Object? decoded;
  try {
    final file = File('$runFolderPath/$kDerivedPlanFile');
    if (!file.existsSync()) return <RoomManualTask>[];
    decoded = jsonDecode(file.readAsStringSync());
  } catch (_) {
    return <RoomManualTask>[];
  }
  if (decoded is! Map) return <RoomManualTask>[];
  final wps = decoded['workPackages'];
  if (wps is! List) return <RoomManualTask>[];
  final seen = <String>{};
  final out = <RoomManualTask>[];
  for (final wp in wps) {
    if (wp is! Map) continue;
    final tasks = wp['manualTasks'];
    if (tasks is! List) continue;
    for (final raw in tasks) {
      if (raw is! String) continue;
      final text = raw.trim();
      if (text.isEmpty || ManualTask.isPlaceholderText(text)) continue;
      final task = RoomManualTask(runId: runId, text: text, created: at, updated: at);
      if (seen.add(task.key)) out.add(task);
    }
  }
  return out;
}

/// Collects the manual tasks of every finished run below [home] into [store] (idempotent, states are never reset) and returns the stored tasks.
Future<List<RoomManualTask>> collectManualTasks(RoomStore store, {required String home, RunQueue? queue}) async {
  final q = queue ?? RunQueue(home: home);
  final out = <RoomManualTask>[];
  for (final s in q.list()) {
    if (!s.status.isTerminal) continue;
    for (final task in readRunManualTasks(q.pathOf(s.runId), s.runId)) {
      out.add(await store.upsertManualTask(task));
    }
  }
  return out;
}
