import '../../config/plan_config.dart';

/// The kinds a parked manual task can have.
const List<String> kManualTaskKinds = ['env', 'package', 'server', 'asset', 'test', 'other'];

String _s(Object? v) => v == null || v is Map || v is List ? '' : '$v'.trim();

/// One manual step Gantry never does itself (env vars, packages, servers,
/// assets, tests); parked for Frank after the run.
class ManualTask {
  /// Creates a task; unknown kinds become `other`, sources are sorted and unique.
  ManualTask({required String kind, this.target = '', required this.text, List<int> sources = const []})
    : kind = normalizeKind(kind),
      sources = List.unmodifiable({...sources}.toList()..sort());

  /// env | package | server | asset | test | other.
  final String kind;

  /// What the task is about (env name, package, server, path); may be empty.
  final String target;

  /// What Frank has to do.
  final String text;

  /// The work packages that produced the task.
  final List<int> sources;

  /// [raw] as a known kind (`other` when unknown).
  static String normalizeKind(String raw) {
    final k = raw.trim().toLowerCase();
    return kManualTaskKinds.contains(k) ? k : 'other';
  }

  /// Lowercase trimmed target; the normalized text when the target is empty.
  String get normalizedTarget {
    final t = target.trim().toLowerCase();
    return t.isEmpty ? text.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ') : t;
  }

  /// The dedupe key: kind + normalized target.
  String get key => '$kind|$normalizedTarget';

  /// This task merged with [other] (same key): sources united.
  ManualTask mergedWith(ManualTask other) => ManualTask(
    kind: kind,
    target: target.isEmpty ? other.target : target,
    text: text.isEmpty ? other.text : text,
    sources: [...sources, ...other.sources],
  );

  /// Parses a stored task.
  factory ManualTask.fromJson(Map<String, dynamic> json) {
    final raw = json['sources'];
    return ManualTask(
      kind: _s(json['kind']),
      target: _s(json['target']),
      text: _s(json['text']),
      sources: [
        if (raw is List)
          for (final s in raw)
            if (s is num) s.toInt(),
      ],
    );
  }

  /// JSON representation.
  Map<String, Object?> toJson() => {'kind': kind, 'target': target, 'text': text, 'sources': sources};

  /// `- [kind] target: text (WP 1, 2)`.
  String toLine() {
    final t = target.isEmpty ? '' : '$target: ';
    final s = sources.isEmpty ? '' : ' (WP ${sources.join(', ')})';
    return '- [$kind] $t$text$s';
  }
}

/// Collecting, parsing and deduplicating parked manual tasks.
abstract final class ManualTasks {
  /// Blackboard key of the deduped task list.
  static const String blackboardKey = 'manualTasks';

  /// Structural dedupe by kind + normalized target, merging sources; order kept.
  static List<ManualTask> dedupe(Iterable<ManualTask> tasks) {
    final byKey = <String, ManualTask>{};
    for (final t in tasks) {
      if (t.text.isEmpty && t.target.isEmpty) continue;
      final existing = byKey[t.key];
      byKey[t.key] = existing == null ? t : existing.mergedWith(t);
    }
    return byKey.values.toList();
  }

  /// The `manualTasks` array of a model output (objects or plain strings).
  static List<ManualTask> parseModelTasks(Object? raw, {int? wp}) {
    if (raw is! List) return const <ManualTask>[];
    final sources = [?wp];
    final out = <ManualTask>[];
    for (final item in raw) {
      if (item is String) {
        final t = item.trim();
        if (t.isNotEmpty) out.add(ManualTask(kind: 'other', text: t, sources: sources));
        continue;
      }
      if (item is! Map) continue;
      final text = _s(item['text']);
      final target = _s(item['target']);
      if (text.isEmpty && target.isEmpty) continue;
      out.add(ManualTask(kind: _s(item['kind']), target: target, text: text, sources: sources));
    }
    return out;
  }

  /// The manual task strings of one plan work package (kind other).
  static List<ManualTask> fromPlanWorkPackage(PlanWorkPackage wp) => [
    for (final t in wp.manualTasks)
      if (t.trim().isNotEmpty) ManualTask(kind: 'other', text: t.trim(), sources: [wp.index]),
  ];

  /// The manual task strings of every work package of [plan].
  static List<ManualTask> fromPlan(PlanConfig? plan) => [
    for (final wp in plan?.workPackages ?? const <PlanWorkPackage>[]) ...fromPlanWorkPackage(wp),
  ];

  /// The tasks stored under [blackboardKey].
  static List<ManualTask> fromBlackboard(Object? raw) => [
    if (raw is List)
      for (final item in raw)
        if (item is Map) ManualTask.fromJson(Map<String, dynamic>.from(item)),
  ];

  /// Merges [tasks] into the blackboard list and returns the deduped result.
  static List<ManualTask> addToBlackboard(Map<String, Object?> blackboard, Iterable<ManualTask> tasks) {
    final merged = dedupe([...fromBlackboard(blackboard[blackboardKey]), ...tasks]);
    blackboard[blackboardKey] = [for (final t in merged) t.toJson()];
    return merged;
  }
}
