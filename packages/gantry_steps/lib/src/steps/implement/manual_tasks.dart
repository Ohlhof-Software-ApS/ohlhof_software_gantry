import 'package:gantry_platform_base/gantry_platform_base.dart';

/// The kinds a parked manual task can have.
const List<String> kManualTaskKinds = ['env', 'package', 'server', 'asset', 'test', 'other'];

/// Chars of the normalized text that form the dedupe key.
const int kManualTaskKeyChars = 80;

/// Minimum key-word overlap (share of the smaller key-word set) for two tasks on the same target to count as one.
const double kManualTaskOverlap = 0.6;

/// Task texts that mean no task; dedupe drops them (compared trimmed, lowercased).
const Set<String> kManualTaskPlaceholderTexts = {'none', 'n/a', '-'};

const Set<String> _stopWords = {
  'the', 'and', 'for', 'with', 'into', 'from', 'this', 'that', 'then', 'than', 'are', 'its', 'has', 'have', 'will',
  'all', 'any', 'you', 'your', 'our', 'der', 'die', 'das', 'und', 'mit', 'fur', 'den', 'dem',
};

final RegExp _noise = RegExp(r'[\d\p{P}\p{S}]+', unicode: true);
final RegExp _spaces = RegExp(r'\s+');
final RegExp _quotes = RegExp("[`\"']");

String _s(Object? v) => v == null || v is Map || v is List ? '' : '$v'.trim();

String _cleanText(String raw) => raw.toLowerCase().replaceAll(_noise, ' ').replaceAll(_spaces, ' ').trim();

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

  /// True when [raw] (trimmed, lowercased) is a placeholder text such as `none`, `n/a` or `-`.
  static bool isPlaceholderText(String raw) => kManualTaskPlaceholderTexts.contains(raw.trim().toLowerCase());

  /// [raw] lowercased with digits and punctuation stripped, whitespace collapsed, cut to [kManualTaskKeyChars].
  static String normalizeText(String raw) {
    final t = _cleanText(raw);
    return t.length <= kManualTaskKeyChars ? t : t.substring(0, kManualTaskKeyChars).trim();
  }

  /// The key words of [raw]: normalized tokens of at least three letters that are no stop words.
  static Set<String> keyWords(String raw) => {
    for (final w in _cleanText(raw).split(' '))
      if (w.length >= 3 && !_stopWords.contains(w)) w,
  };

  /// Share of the smaller key-word set found in the other one (1.0 when one side has no key words).
  static double tokenOverlap(String a, String b) {
    final ka = keyWords(a);
    final kb = keyWords(b);
    if (ka.isEmpty || kb.isEmpty) return 1.0;
    final small = ka.length <= kb.length ? ka : kb;
    final large = identical(small, ka) ? kb : ka;
    final hits = small.where(large.contains).length;
    return hits / small.length;
  }

  /// Lowercase trimmed target; the normalized text when the target is empty.
  String get normalizedTarget {
    final t = target.trim().toLowerCase();
    return t.isEmpty ? text.trim().toLowerCase().replaceAll(_spaces, ' ') : t;
  }

  /// The structural key: kind plus normalized target.
  String get key => '$kind|$normalizedTarget';

  /// The target lowercased and trimmed, quotes and backticks removed ('' when none).
  String get targetKey => target.trim().toLowerCase().replaceAll(_quotes, '').trim();

  /// The normalized text (see [normalizeText]).
  String get textKey => normalizeText(text);

  /// The text dedupe key: target plus normalized text.
  String get dedupeKey => '$targetKey|$textKey';

  bool _kindsCompatible(ManualTask other) => kind == other.kind || kind == 'other' || other.kind == 'other';

  bool _overlaps(ManualTask other) => tokenOverlap(text, other.text) >= kManualTaskOverlap;

  /// True when [other] is the same task: same target and equal trimmed case-insensitive text, or same target,
  /// compatible kinds (equal or one is `other`) and either the same normalized text or (non-empty target) the same
  /// kind or a key-word overlap of at least [kManualTaskOverlap].
  bool isDuplicateOf(ManualTask other) {
    if (targetKey != other.targetKey) return false;
    if (text.trim().toLowerCase() == other.text.trim().toLowerCase()) return true;
    if (!_kindsCompatible(other)) return false;
    if (textKey == other.textKey) return true;
    if (targetKey.isEmpty) return false;
    if (kind == other.kind) return true;
    return _overlaps(other);
  }

  /// This task merged with [other] (a duplicate): a specific kind, the sources united and the text of this task,
  /// unless the texts overlap and the other one is longer (normalized).
  ManualTask mergedWith(ManualTask other) {
    final takeOther =
        textKey != other.textKey && other.textKey.length > textKey.length && _overlaps(other);
    return ManualTask(
      kind: kind == 'other' ? other.kind : kind,
      target: target.isEmpty ? other.target : target,
      text: takeOther ? other.text : text,
      sources: [...sources, ...other.sources],
    );
  }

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

  /// Dedupe dropping placeholder texts (none, n/a, -), merging tasks with equal trimmed case-insensitive text on the same target, by kind plus target, normalized text and key-word overlap; WP lists merged, order kept.
  static List<ManualTask> dedupe(Iterable<ManualTask> tasks) {
    final out = <ManualTask>[];
    for (final t in tasks) {
      if (ManualTask.isPlaceholderText(t.text)) continue;
      if (t.text.isEmpty && t.target.isEmpty) continue;
      final i = out.indexWhere((e) => e.isDuplicateOf(t));
      if (i < 0) {
        out.add(t);
      } else {
        out[i] = out[i].mergedWith(t);
      }
    }
    return out;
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
