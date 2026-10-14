/// Shared validation primitives of the Gantry config layer: file-anchored
/// issues, the result and exception wrappers, a tolerant typed field reader
/// that records issues instead of throwing, the duration and
/// format-version helpers and the binding decisions shared by run files,
/// plans and run state.
library;

/// The format version every Gantry config file declares as `gantry: 0`.
const int kConfigFormatVersion = 0;

/// Pattern for ids (providers, runners, projects, stacks, gate levels).
final RegExp kSimpleNamePattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9_.-]*$');

/// Pattern for environment variable names.
final RegExp kEnvNamePattern = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');

/// Pattern for decision ids (`d1`, `auth-mode`, `a3`).
final RegExp kDecisionIdPattern = RegExp(r'^[a-z][a-z0-9_-]{0,15}$');

/// Decision kind of a decision a work package must deliver (the default).
const String kDecisionKindDeliverable = 'deliverable';

/// Decision kind of a run-wide constraint: rendered in every prompt, exempt from coverage checks.
const String kDecisionKindConstraint = 'constraint';

/// Every decision kind.
const List<String> kDecisionKinds = [kDecisionKindDeliverable, kDecisionKindConstraint];

/// A deliverable decision text longer than this many chars counts as bundling several rules.
const int kDecisionBundleMaxChars = 300;

/// A deliverable decision text with more sentences than this counts as bundling several rules.
const int kDecisionBundleMaxSentences = 2;

final RegExp _sentenceEnd = RegExp(r'[.!?]+(?=\s|$)');
final RegExp _trailingSentenceEnd = RegExp(r'[.!?]$');

/// The number of sentences of [text]: sentence ends (`.`, `!`, `?` before whitespace or the end) plus an unterminated tail.
int decisionSentenceCount(String text) {
  final t = text.trim();
  if (t.isEmpty) return 0;
  final ends = _sentenceEnd.allMatches(t).length;
  return _trailingSentenceEnd.hasMatch(t) ? ends : ends + 1;
}

/// True when a decision [text] looks like several rules in one: longer than [kDecisionBundleMaxChars] or more than [kDecisionBundleMaxSentences] sentences.
bool decisionBundlesRules(String text) =>
    text.trim().length > kDecisionBundleMaxChars || decisionSentenceCount(text) > kDecisionBundleMaxSentences;

/// How bad a [ValidationIssue] is.
enum IssueSeverity {
  /// Blocks loading the bundle.
  error,

  /// Reported to the human, never blocks.
  warning,
}

/// One finding of config validation, anchored at a file and a key path.
class ValidationIssue {
  /// error or warning.
  final IssueSeverity severity;

  /// The file the finding is about (path as loaded).
  final String file;

  /// Dotted key path inside the file, e.g. `steps[2].implement.fixAttempts`.
  final String keyPath;

  /// What is wrong, written for a human or an AI fixing the file.
  final String message;

  /// Creates an issue.
  const ValidationIssue({
    required this.severity,
    required this.file,
    required this.keyPath,
    required this.message,
  });

  /// Creates an error issue.
  const ValidationIssue.error(this.file, this.keyPath, this.message) : severity = IssueSeverity.error;

  /// Creates a warning issue.
  const ValidationIssue.warning(this.file, this.keyPath, this.message) : severity = IssueSeverity.warning;

  /// True for errors.
  bool get isError => severity == IssueSeverity.error;

  /// `[error] file:keyPath: message`.
  String toLabeledString() => '[${severity.name}] $this';

  @override
  String toString() => keyPath.isEmpty ? '$file: $message' : '$file:$keyPath: $message';
}

/// All issues of one validation pass.
class ValidationResult {
  /// Every issue, in discovery order.
  final List<ValidationIssue> issues;

  /// Creates a result from [issues].
  ValidationResult(List<ValidationIssue> issues) : issues = List.unmodifiable(issues);

  /// Only the errors.
  List<ValidationIssue> get errors => issues.where((i) => i.isError).toList();

  /// Only the warnings.
  List<ValidationIssue> get warnings => issues.where((i) => !i.isError).toList();

  /// True when at least one error exists.
  bool get hasErrors => issues.any((i) => i.isError);

  /// One labeled line per issue.
  String format() => issues.map((i) => i.toLabeledString()).join('\n');

  @override
  String toString() => issues.isEmpty ? 'ValidationResult(clean)' : format();
}

/// Thrown when a config bundle has validation errors.
class ConfigException implements Exception {
  /// All issues of the failed pass (errors and warnings).
  final List<ValidationIssue> issues;

  /// Creates the exception.
  ConfigException(List<ValidationIssue> issues) : issues = List.unmodifiable(issues);

  /// Only the errors.
  List<ValidationIssue> get errors => issues.where((i) => i.isError).toList();

  @override
  String toString() {
    final errs = errors;
    return 'ConfigException: ${errs.length} error(s)\n${errs.map((i) => '  $i').join('\n')}';
  }
}

/// One binding decision: from the run file, the plan or a human answer.
class RunDecision {
  /// Creates a decision; [kind] is deliverable (default) or constraint.
  const RunDecision({required this.id, required this.text, this.source = '', this.kind = kDecisionKindDeliverable});

  /// Parses a stored decision; a missing or unknown kind becomes deliverable.
  factory RunDecision.fromJson(Map<String, dynamic> json) {
    final rawKind = '${json['kind'] ?? ''}'.trim().toLowerCase();
    return RunDecision(
      id: '${json['id'] ?? ''}',
      text: '${json['text'] ?? ''}',
      source: '${json['source'] ?? ''}',
      kind: rawKind == kDecisionKindConstraint ? kDecisionKindConstraint : kDecisionKindDeliverable,
    );
  }

  /// The decision id (see [kDecisionIdPattern]).
  final String id;

  /// What was decided.
  final String text;

  /// Where it came from: '' for the run file, `plan`, or the escalation id of a human answer.
  final String source;

  /// deliverable | constraint (see [kDecisionKinds]).
  final String kind;

  /// True when the decision was recorded from an escalation answer.
  bool get fromAnswer => source.isNotEmpty && source != 'plan';

  /// True for constraints: declared kind constraint, or recorded from an answer.
  bool get isConstraint => kind == kDecisionKindConstraint || fromAnswer;

  /// `- id: text`.
  String toLine() => '- $id: $text';

  /// JSON representation; `kind` only appears for constraints so existing files stay unchanged.
  Map<String, Object?> toJson() => {
    'id': id,
    'text': text,
    'source': source,
    if (kind == kDecisionKindConstraint) 'kind': kind,
  };
}

/// Parses the optional decision list at [key] of [r] (items `{id, text, kind}`);
/// invalid or duplicate ids are errors and the item is dropped, an unknown
/// kind is an error, a deliverable decision that bundles several rules (see
/// [decisionBundlesRules]) is a warning; constraints are exempt.
List<RunDecision> parseDecisionList(FieldReader r, String key, {String source = ''}) {
  final out = <RunDecision>[];
  final seen = <String>{};
  for (final dr in r.mapItems(key)) {
    dr.warnUnknownKeys(const ['id', 'text', 'kind']);
    final id = dr.str('id', required: true);
    final text = dr.str('text', required: true);
    final kind = dr.oneOf('kind', kDecisionKinds, fallback: kDecisionKindDeliverable) ?? kDecisionKindDeliverable;
    if (id == null) continue;
    if (!kDecisionIdPattern.hasMatch(id)) {
      dr.error('id', '"$id" is not a valid decision id (lower-case letter first, then up to 15 of a-z 0-9 _ -)');
      continue;
    }
    if (!seen.add(id)) {
      dr.error('id', 'duplicate decision id "$id"');
      continue;
    }
    if (text == null) continue;
    if (kind == kDecisionKindDeliverable && decisionBundlesRules(text)) {
      dr.warning('text', 'decision $id bundles several rules; one testable rule per decision gives clearer coverage');
    }
    out.add(RunDecision(id: id, text: text, source: source, kind: kind));
  }
  return out;
}

/// Short type label for messages.
String describeType(Object? value) {
  if (value == null) return 'nothing';
  if (value is Map) return 'a map';
  if (value is List) return 'a list';
  if (value is String) return 'the string "$value"';
  if (value is bool) return 'the boolean $value';
  if (value is num) return 'the number $value';
  return value.runtimeType.toString();
}

/// [value] as a string-keyed map, or null with an error at [keyPath].
Map<String, dynamic>? asStringMap(
  Object? value,
  String file,
  String keyPath,
  List<ValidationIssue> issues, {
  String expected = 'a map',
}) {
  if (value is Map) return value.map((k, v) => MapEntry(k.toString(), v));
  issues.add(ValidationIssue.error(file, keyPath, 'must be $expected, got ${describeType(value)}'));
  return null;
}

/// Records an issue when [data] does not declare `gantry: 0`. With
/// [optional] (plans) a missing key is only a warning.
void checkFormatVersion(
  Map<String, dynamic> data,
  String file,
  List<ValidationIssue> issues, {
  bool optional = false,
}) {
  if (!data.containsKey('gantry')) {
    if (optional) {
      issues.add(
        ValidationIssue.warning(
          file,
          'gantry',
          'missing "gantry": 0 (accepted for Mega Shaper plans; add it to pin the format)',
        ),
      );
    } else {
      issues.add(
        ValidationIssue.error(
          file,
          'gantry',
          'missing `gantry: 0` - every Gantry config file declares its format version',
        ),
      );
    }
    return;
  }
  final raw = data['gantry'];
  final version = raw is int ? raw : int.tryParse('$raw'.trim());
  if (version != kConfigFormatVersion) {
    issues.add(
      ValidationIssue.error(
        file,
        'gantry',
        'unsupported format version ${describeType(raw)} (this Gantry reads gantry: $kConfigFormatVersion)',
      ),
    );
  }
}

/// Parses durations like `6h`, `90m`, `30s`, `500ms`, `2d` or `1h30m`;
/// null when [raw] is not a duration.
Duration? parseDuration(String raw) {
  final s = raw.trim().toLowerCase().replaceAll(' ', '');
  if (s.isEmpty) return null;
  final part = RegExp(r'(\d+)(ms|s|m|h|d)');
  var pos = 0;
  var total = Duration.zero;
  for (final m in part.allMatches(s)) {
    if (m.start != pos) return null;
    final n = int.parse(m.group(1)!);
    total += switch (m.group(2)) {
      'ms' => Duration(milliseconds: n),
      's' => Duration(seconds: n),
      'm' => Duration(minutes: n),
      'h' => Duration(hours: n),
      _ => Duration(days: n),
    };
    pos = m.end;
  }
  if (pos == 0 || pos != s.length) return null;
  return total;
}

/// [d] in the config notation (`6h`, `90m`, `30s`, `500ms`).
String formatDuration(Duration d) {
  final ms = d.inMilliseconds;
  if (ms % 1000 != 0) return '${ms}ms';
  final s = d.inSeconds;
  if (s % 3600 == 0) return '${s ~/ 3600}h';
  if (s % 60 == 0) return '${s ~/ 60}m';
  return '${s}s';
}

/// Typed, tolerant access to one map of a config file. Every getter records
/// a [ValidationIssue] (anchored at [file] and the key path below
/// [pathPrefix]) instead of throwing and returns null or the fallback.
class FieldReader {
  /// The map being read.
  final Map<String, dynamic> data;

  /// The file the map comes from.
  final String file;

  /// Key path of [data] inside the file ('' for the root).
  final String pathPrefix;

  /// The issue sink.
  final List<ValidationIssue> issues;

  /// Creates a reader.
  FieldReader(this.data, this.file, this.pathPrefix, this.issues);

  /// Full key path of [key].
  String path(String key) => pathPrefix.isEmpty ? key : '$pathPrefix.$key';

  /// True when [key] is present and not null.
  bool has(String key) => data[key] != null;

  /// Records an error at [key].
  void error(String key, String message) => issues.add(ValidationIssue.error(file, path(key), message));

  /// Records a warning at [key].
  void warning(String key, String message) => issues.add(ValidationIssue.warning(file, path(key), message));

  Object? _require(String key, bool required) {
    final raw = data[key];
    if (raw == null && required) error(key, 'is required');
    return raw;
  }

  /// Trimmed string at [key]; scalars are stringified, empty means absent.
  String? str(String key, {bool required = false}) {
    final raw = _require(key, required);
    if (raw == null) return null;
    if (raw is Map || raw is List) {
      error(key, 'must be a string, got ${describeType(raw)}');
      return null;
    }
    final s = raw.toString().trim();
    if (s.isEmpty) {
      if (required) error(key, 'must not be empty');
      return null;
    }
    return s;
  }

  /// [str] or [fallback].
  String strOr(String key, String fallback) => str(key) ?? fallback;

  /// Environment variable name at [key] (validated, never its value).
  String? envName(String key, {bool required = false}) {
    final value = str(key, required: required);
    if (value != null && !kEnvNamePattern.hasMatch(value)) {
      error(key, 'must be an environment variable NAME (e.g. CLAUDE_API_KEY), got "$value"');
      return null;
    }
    return value;
  }

  /// Integer at [key] (numeric strings accepted), at least [min].
  int? integer(String key, {bool required = false, int? min}) {
    final raw = _require(key, required);
    if (raw == null) return null;
    int? value;
    if (raw is int) {
      value = raw;
    } else if (raw is num && raw == raw.roundToDouble()) {
      value = raw.toInt();
    } else if (raw is String) {
      value = int.tryParse(raw.trim());
    }
    if (value == null) {
      error(key, 'must be an integer, got ${describeType(raw)}');
      return null;
    }
    if (min != null && value < min) {
      error(key, 'must be at least $min, got $value');
      return null;
    }
    return value;
  }

  /// [integer] or [fallback].
  int intOr(String key, int fallback, {int? min}) => integer(key, min: min) ?? fallback;

  /// Number at [key] (numeric strings accepted), at least [min].
  double? number(String key, {bool required = false, double? min}) {
    final raw = _require(key, required);
    if (raw == null) return null;
    double? value;
    if (raw is num) {
      value = raw.toDouble();
    } else if (raw is String) {
      value = double.tryParse(raw.trim());
    }
    if (value == null) {
      error(key, 'must be a number, got ${describeType(raw)}');
      return null;
    }
    if (min != null && value < min) {
      error(key, 'must be at least $min, got $value');
      return null;
    }
    return value;
  }

  /// Boolean at [key] (`true/false/yes/no` strings accepted).
  bool? boolean(String key) {
    final raw = data[key];
    if (raw == null) return null;
    if (raw is bool) return raw;
    final s = '$raw'.trim().toLowerCase();
    if (s == 'true' || s == 'yes') return true;
    if (s == 'false' || s == 'no') return false;
    error(key, 'must be true or false, got ${describeType(raw)}');
    return null;
  }

  /// [boolean] or [fallback].
  bool boolOr(String key, bool fallback) => boolean(key) ?? fallback;

  /// List at [key].
  List<dynamic>? list(String key, {bool required = false}) {
    final raw = _require(key, required);
    if (raw == null) return null;
    if (raw is! List) {
      error(key, 'must be a list, got ${describeType(raw)}');
      return null;
    }
    return raw;
  }

  /// Growable list of non-empty strings at [key]; a single string becomes a
  /// one-item list.
  List<String> stringList(String key, {bool required = false}) {
    final raw = _require(key, required);
    if (raw == null) return <String>[];
    if (raw is String) {
      final t = raw.trim();
      return t.isEmpty ? <String>[] : <String>[t];
    }
    if (raw is! List) {
      error(key, 'must be a list of strings, got ${describeType(raw)}');
      return <String>[];
    }
    final out = <String>[];
    for (var i = 0; i < raw.length; i++) {
      final item = raw[i];
      if (item == null || item is Map || item is List || '$item'.trim().isEmpty) {
        issues.add(
          ValidationIssue.error(file, '${path(key)}[$i]', 'must be a non-empty string, got ${describeType(item)}'),
        );
        continue;
      }
      out.add('$item'.trim());
    }
    return out;
  }

  /// String-keyed map at [key].
  Map<String, dynamic>? map(String key, {bool required = false}) {
    final raw = _require(key, required);
    if (raw == null) return null;
    return asStringMap(raw, file, path(key), issues);
  }

  /// Reader for the nested map at [key], or null when absent or invalid.
  FieldReader? child(String key, {bool required = false}) {
    final m = map(key, required: required);
    return m == null ? null : FieldReader(m, file, path(key), issues);
  }

  /// Readers for every map item of the list at [key]; non-map items are
  /// errors.
  List<FieldReader> mapItems(String key, {bool required = false}) {
    final items = list(key, required: required);
    if (items == null) return <FieldReader>[];
    final out = <FieldReader>[];
    for (var i = 0; i < items.length; i++) {
      final keyPath = '${path(key)}[$i]';
      final m = asStringMap(items[i], file, keyPath, issues);
      if (m != null) out.add(FieldReader(m, file, keyPath, issues));
    }
    return out;
  }

  /// The map at [key] parsed entry by entry with [parse] (null results are
  /// dropped). With [simpleKeys] every key must be a valid id.
  Map<String, T> mapOf<T>(
    String key,
    T? Function(String id, Object? value, String keyPath) parse, {
    bool required = false,
    bool simpleKeys = true,
  }) {
    final m = map(key, required: required);
    final out = <String, T>{};
    if (m == null) return out;
    for (final entry in m.entries) {
      final keyPath = '${path(key)}.${entry.key}';
      if (simpleKeys && !kSimpleNamePattern.hasMatch(entry.key)) {
        issues.add(ValidationIssue.error(file, keyPath, '"${entry.key}" is not a valid id (letters, digits, _ . -)'));
        continue;
      }
      final parsed = parse(entry.key, entry.value, keyPath);
      if (parsed != null) out[entry.key] = parsed;
    }
    return out;
  }

  /// Duration at [key] (`6h`, `90m`, `30s`).
  Duration? duration(String key, {bool required = false}) {
    final raw = _require(key, required);
    if (raw == null) return null;
    final parsed = raw is String ? parseDuration(raw) : null;
    if (parsed == null || parsed == Duration.zero) {
      error(key, 'must be a positive duration like "6h", "90m" or "30s", got ${describeType(raw)}');
      return null;
    }
    return parsed;
  }

  /// [duration] or [fallback].
  Duration durationOr(String key, Duration fallback) => duration(key) ?? fallback;

  /// String at [key] that must be one of [allowed]; [fallback] otherwise.
  String? oneOf(String key, List<String> allowed, {String? fallback, bool required = false}) {
    final value = str(key, required: required);
    if (value == null) return fallback;
    if (!allowed.contains(value)) {
      error(key, 'must be one of ${allowed.join(' | ')}, got "$value"');
      return fallback;
    }
    return value;
  }

  /// Warns about every key of [data] that is not in [known] (typo guard).
  void warnUnknownKeys(Iterable<String> known) {
    final knownSet = known.toSet();
    for (final key in data.keys) {
      if (!knownSet.contains(key)) {
        warning(key, 'unknown key (known keys: ${knownSet.join(', ')})');
      }
    }
  }
}
