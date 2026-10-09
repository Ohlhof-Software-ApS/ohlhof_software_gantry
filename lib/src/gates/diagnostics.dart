/// Normalized gate diagnostics: [Signature]s, the parsers for dart/flutter
/// analyze, dart/flutter test, tsc and vite build output, the baseline diff
/// and the environment classification ("gates inform, never mislead").
library;

import '../context/surface_map.dart' show normalizeRelPath;
import '../runners/runner.dart' show RunnerStatus;

/// One normalized diagnostic of a gate run. Line numbers are dropped, digits
/// in the message become `#`, absolute worktree paths become
/// project-relative, so the same problem has the same [key] in the baseline
/// worktree and in the run worktree.
class Signature {
  /// Creates a signature.
  const Signature({required this.tool, required this.file, required this.code, required this.message});

  /// analyze | test | tsc | build | import_check.
  final String tool;

  /// Project-prefixed path (or just the project when unknown).
  final String file;

  /// Diagnostic code (lint name, TS code, test_failure, load_error, ...).
  final String code;

  /// The normalized message.
  final String message;

  /// `tool|file|code|message`.
  String get key => '$tool|$file|$code|$message';

  /// Parses a JSON signature.
  factory Signature.fromJson(Map<String, dynamic> json) => Signature(
    tool: '${json['tool'] ?? ''}',
    file: '${json['file'] ?? ''}',
    code: '${json['code'] ?? ''}',
    message: '${json['message'] ?? ''}',
  );

  /// JSON representation (including the key).
  Map<String, Object?> toJson() => {'tool': tool, 'file': file, 'code': code, 'message': message, 'key': key};

  @override
  bool operator ==(Object other) => other is Signature && other.key == key;

  @override
  int get hashCode => key.hashCode;

  @override
  String toString() => key;
}

/// The signatures parsed from one gate output.
class ParsedGateOutput {
  /// Creates a parse result.
  const ParsedGateOutput({required this.signatures, required this.unparsed});

  /// Unique signatures in output order.
  final List<Signature> signatures;

  /// True when the command exited non-zero and nothing could be parsed.
  final bool unparsed;
}

String _trimSlashes(String raw) {
  var s = raw.replaceAll('\\', '/').trim();
  while (s.length > 1 && s.endsWith('/')) {
    s = s.substring(0, s.length - 1);
  }
  return s;
}

/// [text] with every occurrence of the absolute [roots] removed: `root/x`
/// becomes `x`, a bare root becomes `.`; `file://` prefixes are dropped.
String stripRoots(String text, Iterable<String> roots) {
  final sorted = <String>{for (final r in roots) _trimSlashes(r)}.where((r) => r.length > 1).toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  var s = text.replaceAll('file://', '');
  for (final r in sorted) {
    s = s.replaceAll('$r/', '');
    s = s.replaceAll(RegExp('${RegExp.escape(r)}(?![A-Za-z0-9_.-])'), '.');
  }
  return s;
}

/// A diagnostic message normalized for diffing: roots stripped, digits
/// replaced by `#`, whitespace collapsed.
String normalizeDiagnosticMessage(String raw, {Iterable<String> roots = const []}) {
  final stripped = stripRoots(raw, roots);
  return stripped.replaceAll(RegExp(r'\d+'), '#').replaceAll(RegExp(r'\s+'), ' ').trim();
}

/// The project-prefixed form of a file path from tool output (roots
/// stripped, no line numbers); just [project] when the path is empty.
String projectPathOf(String project, String raw, {Iterable<String> roots = const []}) {
  final p = normalizeRelPath(stripRoots(raw.trim(), roots).replaceAll('\\', '/'));
  if (p.isEmpty || p == '.') return project;
  return '$project/$p';
}

/// Parsers by output shape; each returns normalized signatures.
abstract final class GateOutputParser {
  static final RegExp _analyzeFileFirst = RegExp(
    r'^\s*(error|warning|info)\s+(?:•|-)\s+(\S+?):\d+:\d+\s+(?:•|-)\s+(.+?)\s+(?:•|-)\s+([A-Za-z0-9_]+)\s*$',
  );
  static final RegExp _analyzeMessageFirst = RegExp(
    r'^\s*(error|warning|info)\s+(?:•|-)\s+(.+?)\s+(?:•|-)\s+(\S+?):\d+:\d+\s+(?:•|-)\s+([A-Za-z0-9_]+)\s*$',
  );
  static final RegExp _testError = RegExp(r'^\s*\d+:\d+\s+\+\d+(?:\s+~\d+)?(?:\s+-\d+)?:\s+(.*?)\s*\[E\]\s*$');
  static final RegExp _testFile = RegExp(r'^(\S+?\.dart):\s+(.*)$');
  static final RegExp _tscParen = RegExp(r'^\s*(\S+?)\(\d+,\d+\):\s+(?:error|warning)\s+(TS\d+):\s+(.*)$');
  static final RegExp _tscColon = RegExp(r'^\s*(\S+?):\d+:\d+\s+-\s+(?:error|warning)\s+(TS\d+):\s+(.*)$');
  static final RegExp _buildPath = RegExp(r'([A-Za-z0-9_@][A-Za-z0-9_@./-]*\.(?:tsx|ts|jsx|js|mjs|css|vue))\b');

  /// The line vite/npm prints before the build error.
  static const String buildMarker = 'error during build:';

  static List<String> _lines(String output) =>
      output.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n');

  /// dart/flutter analyze lines (bullet or ` - ` separators, message-first
  /// or file-first); errors, warnings and infos all count.
  static List<Signature> parseAnalyze(String output, {required String project, Iterable<String> roots = const []}) {
    final out = <Signature>[];
    for (final line in _lines(output)) {
      final fileFirst = _analyzeFileFirst.firstMatch(line);
      if (fileFirst != null) {
        out.add(Signature(
          tool: 'analyze',
          file: projectPathOf(project, fileFirst.group(2)!, roots: roots),
          code: fileFirst.group(4)!,
          message: normalizeDiagnosticMessage(fileFirst.group(3)!, roots: roots),
        ));
        continue;
      }
      final messageFirst = _analyzeMessageFirst.firstMatch(line);
      if (messageFirst != null) {
        out.add(Signature(
          tool: 'analyze',
          file: projectPathOf(project, messageFirst.group(3)!, roots: roots),
          code: messageFirst.group(4)!,
          message: normalizeDiagnosticMessage(messageFirst.group(2)!, roots: roots),
        ));
      }
    }
    return out;
  }

  /// dart/flutter test: failing tests (`... [E]`, code test_failure) and
  /// `loading <file> [E]` compile failures (code load_error).
  static List<Signature> parseDartTest(String output, {required String project, Iterable<String> roots = const []}) {
    final out = <Signature>[];
    for (final line in _lines(output)) {
      final m = _testError.firstMatch(line);
      if (m == null) continue;
      final body = stripRoots(m.group(1)!, roots).trim();
      if (body.startsWith('loading ')) {
        out.add(Signature(
          tool: 'test',
          file: projectPathOf(project, body.substring('loading '.length)),
          code: 'load_error',
          message: 'failed to load',
        ));
        continue;
      }
      final f = _testFile.firstMatch(body);
      out.add(Signature(
        tool: 'test',
        file: f == null ? project : projectPathOf(project, f.group(1)!),
        code: 'test_failure',
        message: normalizeDiagnosticMessage(f == null ? body : f.group(2)!),
      ));
    }
    return out;
  }

  /// tsc: `src/x.ts(12,3): error TS2304: ...` and `src/x.ts:12:3 - error TS2304: ...`.
  static List<Signature> parseTsc(String output, {required String project, Iterable<String> roots = const []}) {
    final out = <Signature>[];
    for (final line in _lines(output)) {
      final m = _tscParen.firstMatch(line) ?? _tscColon.firstMatch(line);
      if (m == null) continue;
      out.add(Signature(
        tool: 'tsc',
        file: projectPathOf(project, m.group(1)!, roots: roots),
        code: m.group(2)!,
        message: normalizeDiagnosticMessage(m.group(3)!, roots: roots),
      ));
    }
    return out;
  }

  /// vite/npm build: the first meaningful line after `error during build:`.
  static List<Signature> parseBuild(String output, {required String project, Iterable<String> roots = const []}) {
    final lines = _lines(output);
    final idx = lines.indexWhere((l) => l.contains(buildMarker));
    if (idx < 0) return const <Signature>[];
    final markerLine = lines[idx];
    final after = markerLine.substring(markerLine.indexOf(buildMarker) + buildMarker.length).trim();
    final block = <String>[if (after.isNotEmpty) after, ...lines.skip(idx + 1)];
    String? first;
    String? file;
    for (final raw in block.take(12)) {
      final t = stripRoots(raw, roots).trim();
      if (t.isEmpty || t.startsWith('at ')) continue;
      first ??= t;
      file ??= _buildPath.firstMatch(t)?.group(1);
      if (file != null) break;
    }
    if (first == null) return const <Signature>[];
    return [
      Signature(
        tool: 'build',
        file: file == null ? project : projectPathOf(project, file),
        code: 'build_error',
        message: normalizeDiagnosticMessage(first),
      ),
    ];
  }

  /// All parsers over [output]; unique signatures, `unparsed` when
  /// [exitCode] is non-zero and nothing was recognized.
  static ParsedGateOutput parse(
    String output, {
    required int exitCode,
    required String project,
    Iterable<String> roots = const [],
  }) {
    final all = <Signature>[
      ...parseAnalyze(output, project: project, roots: roots),
      ...parseDartTest(output, project: project, roots: roots),
      ...parseTsc(output, project: project, roots: roots),
      ...parseBuild(output, project: project, roots: roots),
    ];
    final seen = <String>{};
    final unique = [
      for (final s in all)
        if (seen.add(s.key)) s,
    ];
    return ParsedGateOutput(signatures: List.unmodifiable(unique), unparsed: exitCode != 0 && unique.isEmpty);
  }
}

/// Signatures of [current] that are not in [baseline] (unique, in order).
List<Signature> diffSignatures(Iterable<Signature> current, Iterable<Signature> baseline) {
  final base = {for (final s in baseline) s.key};
  final seen = <String>{};
  return [
    for (final s in current)
      if (!base.contains(s.key) && seen.add(s.key)) s,
  ];
}

/// Why a gate run is an environment failure, or null when it is not:
/// runner env_failure/timeout, a stack envPattern in the output of a failed
/// run, or a non-zero exit with unparsed output.
String? envReasonOf({
  required RunnerStatus status,
  required int exitCode,
  required String output,
  required bool unparsed,
  List<String> envPatterns = const [],
}) {
  if (status == RunnerStatus.envFailure) return 'runner env_failure';
  if (status == RunnerStatus.timeout) return 'runner timeout';
  if (status == RunnerStatus.passed && exitCode == 0) return null;
  final lower = output.toLowerCase();
  for (final p in envPatterns) {
    final t = p.trim();
    if (t.isNotEmpty && lower.contains(t.toLowerCase())) return 'env pattern "$t"';
  }
  if (unparsed) return 'unparsed output (exit $exitCode)';
  return null;
}
