/// Normalized gate diagnostics: [Signature]s, the parsers for dart/flutter
/// analyze, dart/flutter test, vitest, tsc and vite build output, the
/// baseline diff and the environment classification ("gates inform, never
/// mislead").
library;

import 'package:gantry_platform_base/gantry_platform_base.dart' show normalizeRelPath;

import '../runners/runner.dart' show RunnerStatus;

/// One normalized diagnostic of a gate run. Line numbers are dropped, digits
/// in the message become `#` (test names keep their digits), absolute
/// worktree paths become project-relative, so the same problem has the same
/// [key] in the baseline worktree and in the run worktree.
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

/// A test name normalized for diffing: roots stripped and whitespace
/// collapsed, digits KEPT so distinct tests keep distinct keys.
String normalizeTestName(String raw, {Iterable<String> roots = const []}) =>
    stripRoots(raw, roots).replaceAll(RegExp(r'\s+'), ' ').trim();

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
  static final RegExp _testProgress = RegExp(r'^\s*\d+:\d+\s+\+\d+(?:\s+~\d+)?(?:\s+-(\d+))?:');
  static final RegExp _testFile = RegExp(r'^(\S+?\.dart):\s+(.*)$');
  static final RegExp _ansi = RegExp(r'\x1B\[[0-9;?]*[ -/]*[@-~]');
  static final RegExp _indented = RegExp(r'^\s');
  static final RegExp _tscParen = RegExp(r'^\s*(\S+?)\(\d+,\d+\):\s+(?:error|warning)\s+(TS\d+):\s+(.*)$');
  static final RegExp _tscColon = RegExp(r'^\s*(\S+?):\d+:\d+\s+-\s+(?:error|warning)\s+(TS\d+):\s+(.*)$');
  static final RegExp _buildPath = RegExp(r'([A-Za-z0-9_@][A-Za-z0-9_@./-]*\.(?:tsx|ts|jsx|js|mjs|css|vue))\b');
  static final RegExp _vitestSuite = RegExp(r'^FAIL\s+(\S+)\s+\[\s*(\S+)\s*\]');
  static final RegExp _vitestTest = RegExp(r'^FAIL\s+(\S+)\s+>\s+(.+)$');
  static final RegExp _vitestTestsFailed = RegExp(r'^\s*Tests\s+(\d+)\s+failed');
  static final RegExp _vitestFilesFailed = RegExp(r'^\s*Test Files\s+(\d+)\s+failed');
  static final RegExp _vitestTestsSummary = RegExp(r'^\s*Tests\s+.*\(\d+\)\s*$');
  static final RegExp _vitestFilesSummary = RegExp(r'^\s*Test Files\s+.*\(\d+\)\s*$');

  /// The line vite/npm prints before the build error.
  static const String buildMarker = 'error during build:';

  /// The header line of the dart/flutter test summary block.
  static const String failingTestsHeader = 'Failing tests:';

  /// The marker dart/flutter test prints when at least one test failed.
  static const String someTestsFailedMarker = 'Some tests failed';

  static List<String> _lines(String output) =>
      output.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n');

  static String _stripAnsi(String line) => line.replaceAll(_ansi, '');

  static List<String> _testLines(String output) => [for (final l in _lines(output)) _stripAnsi(l)];

  /// True when [output] carries test runner markers: dart/flutter (the
  /// `Some tests failed` line, a `Failing tests:` block or an error progress
  /// line ending in `[E]`) or vitest (a `FAIL` test or suite line, a
  /// `Tests  N failed` or `Test Files  N failed` summary line).
  static bool hasTestRunnerMarkers(String output) {
    if (output.contains(someTestsFailedMarker)) return true;
    for (final line in _testLines(output)) {
      if (line.trim() == failingTestsHeader) return true;
      if (_testError.hasMatch(line)) return true;
      final t = line.trim();
      if (_vitestSuite.hasMatch(t) || _vitestTest.hasMatch(t)) return true;
      if (_vitestTestsFailed.hasMatch(line) || _vitestFilesFailed.hasMatch(line)) return true;
    }
    return false;
  }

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

  /// The signature of one root-stripped test body (`file: name`,
  /// `loading file` or `file: loading file`); [E] lines and summary lines
  /// both go through here so they produce the same key.
  static Signature _testSignature(String body, String project) {
    if (body.startsWith('loading ')) {
      return Signature(
        tool: 'test',
        file: projectPathOf(project, body.substring('loading '.length)),
        code: 'load_error',
        message: 'failed to load',
      );
    }
    final f = _testFile.firstMatch(body);
    if (f != null && f.group(2)!.startsWith('loading ')) {
      return Signature(
        tool: 'test',
        file: projectPathOf(project, f.group(2)!.substring('loading '.length)),
        code: 'load_error',
        message: 'failed to load',
      );
    }
    return Signature(
      tool: 'test',
      file: f == null ? project : projectPathOf(project, f.group(1)!),
      code: 'test_failure',
      message: normalizeTestName(f == null ? body : f.group(2)!),
    );
  }

  /// dart/flutter test: failing tests (`... [E]`, code test_failure),
  /// `loading file [E]` compile failures (code load_error), merged with the
  /// `Failing tests:` summary block so lost [E] lines are still found.
  static List<Signature> parseDartTest(String output, {required String project, Iterable<String> roots = const []}) {
    final out = <Signature>[];
    for (final line in _testLines(output)) {
      final m = _testError.firstMatch(line);
      if (m == null) continue;
      out.add(_testSignature(stripRoots(m.group(1)!, roots).trim(), project));
    }
    out.addAll(parseTestSummary(output, project: project, roots: roots));
    return out;
  }

  /// The `Failing tests:` block at the end of dart/flutter test output: one
  /// indented `file: test name` line per failure until the first blank or
  /// non-indented line; same keys as the [E] lines.
  static List<Signature> parseTestSummary(String output, {required String project, Iterable<String> roots = const []}) {
    final out = <Signature>[];
    var inBlock = false;
    for (final line in _testLines(output)) {
      if (line.trim() == failingTestsHeader) {
        inBlock = true;
        continue;
      }
      if (!inBlock) continue;
      if (line.trim().isEmpty || !line.startsWith(_indented)) {
        inBlock = false;
        continue;
      }
      final body = stripRoots(line, roots).trim();
      if (body.isEmpty) continue;
      out.add(_testSignature(body, project));
    }
    return out;
  }

  /// The failure counter `-M` of the test reporter's progress lines (the
  /// highest seen, which is the final one); null when no progress line
  /// carries a failure counter.
  static int? testFailureCounter(String output) {
    int? max;
    for (final line in _testLines(output)) {
      final m = _testProgress.firstMatch(line);
      final raw = m?.group(1);
      if (raw == null) continue;
      final n = int.tryParse(raw);
      if (n != null && (max == null || n > max)) max = n;
    }
    return max;
  }

  /// vitest: `FAIL  file > suite > test` lines (code test_failure, the full
  /// chain after the file as message, digits kept) and `FAIL  file [ file ]`
  /// suite lines (code load_error); ANSI stripped, deduplicated, in order.
  static List<Signature> parseVitest(String output, {required String project, Iterable<String> roots = const []}) {
    final out = <Signature>[];
    final seen = <String>{};
    for (final raw in _testLines(output)) {
      final line = raw.trim();
      if (!line.startsWith('FAIL')) continue;
      Signature? sig;
      final suite = _vitestSuite.firstMatch(line);
      if (suite != null) {
        sig = Signature(
          tool: 'test',
          file: projectPathOf(project, suite.group(1)!, roots: roots),
          code: 'load_error',
          message: 'failed to load',
        );
      } else {
        final test = _vitestTest.firstMatch(line);
        if (test != null) {
          sig = Signature(
            tool: 'test',
            file: projectPathOf(project, test.group(1)!, roots: roots),
            code: 'test_failure',
            message: normalizeTestName(test.group(2)!, roots: roots),
          );
        }
      }
      if (sig != null && seen.add(sig.key)) out.add(sig);
    }
    return out;
  }

  /// The failed test count N of the last vitest `Tests  N failed` summary
  /// line; null when there is none.
  static int? vitestFailedTests(String output) {
    int? last;
    for (final line in _testLines(output)) {
      final m = _vitestTestsFailed.firstMatch(line);
      if (m != null) last = int.tryParse(m.group(1)!) ?? last;
    }
    return last;
  }

  static int? _vitestFailedFiles(String output) {
    int? last;
    for (final line in _testLines(output)) {
      final m = _vitestFilesFailed.firstMatch(line);
      if (m != null) last = int.tryParse(m.group(1)!) ?? last;
    }
    return last;
  }

  /// True when [output] carries a vitest summary: a `Tests ... (N)` line
  /// with passed or failed counts, or a `Test Files ... (N)` line.
  static bool hasVitestSummary(String output) {
    for (final line in _testLines(output)) {
      if (_vitestTestsSummary.hasMatch(line) && (line.contains('passed') || line.contains('failed'))) return true;
      if (_vitestFilesSummary.hasMatch(line)) return true;
    }
    return false;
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
  /// [exitCode] is non-zero and nothing was recognized. A non-zero test run
  /// whose failure counter (dart progress or vitest `Tests  N failed`)
  /// exceeds the identified failures gets an `unparsed_failures` signature;
  /// so does a failed vitest run with only a `Test Files  N failed` line; a
  /// failed dart test run with no identified failure and no counter gets
  /// `tests_failed_unidentified`.
  static ParsedGateOutput parse(
    String output, {
    required int exitCode,
    required String project,
    Iterable<String> roots = const [],
  }) {
    final vitest = parseVitest(output, project: project, roots: roots);
    final all = <Signature>[
      ...parseAnalyze(output, project: project, roots: roots),
      ...parseDartTest(output, project: project, roots: roots),
      ...vitest,
      ...parseTsc(output, project: project, roots: roots),
      ...parseBuild(output, project: project, roots: roots),
    ];
    final seen = <String>{};
    final unique = [
      for (final s in all)
        if (seen.add(s.key)) s,
    ];
    if (exitCode != 0) {
      final identified = unique
          .where((s) => s.tool == 'test' && (s.code == 'test_failure' || s.code == 'load_error'))
          .length;
      final counter = testFailureCounter(output);
      var added = false;
      if (counter != null && counter > identified) {
        unique.add(Signature(
          tool: 'test',
          file: '',
          code: 'unparsed_failures',
          message: '${counter - identified} failure(s) not identified',
        ));
        added = true;
      }
      if (!added && identified == 0 && output.contains(someTestsFailedMarker)) {
        unique.add(const Signature(
          tool: 'test',
          file: '',
          code: 'tests_failed_unidentified',
          message: 'tests failed (names not parsed)',
        ));
      }
      final vitestIdentified = vitest.where((s) => s.code == 'test_failure').length;
      final vitestCount = vitestFailedTests(output);
      if (!added && vitestCount != null && vitestCount > vitestIdentified) {
        final sig = Signature(
          tool: 'test',
          file: '',
          code: 'unparsed_failures',
          message: '${vitestCount - vitestIdentified} failure(s) not identified',
        );
        if (seen.add(sig.key)) unique.add(sig);
        added = true;
      }
      if (!added && vitest.isEmpty) {
        final files = _vitestFailedFiles(output);
        if (files != null && files > 0) {
          final sig = Signature(
            tool: 'test',
            file: '',
            code: 'unparsed_failures',
            message: '$files test file(s) failed, failures not identified',
          );
          if (seen.add(sig.key)) unique.add(sig);
        }
      }
    }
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
/// run (skipped when the output carries test-runner markers, so a test name
/// or expectation text never turns a code failure into env), or a non-zero
/// exit with unparsed output.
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
  if (envPatterns.isNotEmpty && !GateOutputParser.hasTestRunnerMarkers(output)) {
    final lower = output.toLowerCase();
    for (final p in envPatterns) {
      final t = p.trim();
      if (t.isNotEmpty && lower.contains(t.toLowerCase())) return 'env pattern "$t"';
    }
  }
  if (unparsed) return 'unparsed output (exit $exitCode)';
  return null;
}
