import 'dart:convert';
import 'dart:io';

import '../engine/run_state.dart';
import 'redaction.dart';
import 'run_event.dart';

/// A run folder `<home>/runs/<runId>/`: the written trail of one run.
///
/// Contents: frozen copies (run.yaml, plan.json, workspace.yaml),
/// state.json, events.jsonl (append-only, seq survives resume), run.log
/// (one line per event), calls/, gates/, escalations/, answers/,
/// artifacts.json (the step blackboard), routing_overrides.json and
/// REPORT.md. Everything written through this class passes the
/// [redactor]; JSON files are written atomically (temp file + rename).
class RunFolder {
  RunFolder._({
    required this.home,
    required this.path,
    required this.runId,
    required this.redactor,
    required int lastSeq,
  }) : _seq = lastSeq;

  /// Subfolders every run folder has.
  static const List<String> subfolders = ['calls', 'gates', 'escalations', 'answers'];

  /// File of the per-run routing overrides (role -> `providerId:model`).
  static const String routingOverridesFile = 'routing_overrides.json';

  static final JsonEncoder _pretty = JsonEncoder.withIndent('  ', _toEncodable);

  /// The Gantry home the folder lives under.
  final String home;

  /// Absolute path of the folder.
  final String path;

  /// The run id (= folder name).
  final String runId;

  /// Applied to everything this folder writes.
  final Redactor redactor;

  int _seq;

  /// `<home>/runs` without trailing slashes.
  static String runsDirOf(String home) {
    var h = home.replaceAll('\\', '/').trim();
    while (h.length > 1 && h.endsWith('/')) {
      h = h.substring(0, h.length - 1);
    }
    return '$h/runs';
  }

  /// `<yyyy-mm-dd_hhmm>_<workspace>_<run>` for [now].
  static String folderNameFor(DateTime now, String workspace, String run) {
    String two(int n) => n.toString().padLeft(2, '0');
    final stamp =
        '${now.year.toString().padLeft(4, '0')}-${two(now.month)}-${two(now.day)}_${two(now.hour)}${two(now.minute)}';
    return '${stamp}_${safeName(workspace)}_${safeName(run)}';
  }

  /// [raw] reduced to letters, digits, `.`, `_` and `-` (spaces become `-`).
  static String safeName(String raw) {
    final s = raw
        .trim()
        .replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '-')
        .replaceAll(RegExp(r'-+'), '-')
        .replaceAll(RegExp(r'^[-.]+|[-.]+$'), '');
    return s.isEmpty ? 'run' : s;
  }

  /// Creates a new run folder; a name clash gets `-2`, `-3`, ...
  static Future<RunFolder> create({
    required String home,
    required String workspace,
    required String run,
    DateTime? now,
    Redactor? redactor,
  }) async {
    final runs = Directory(runsDirOf(home));
    await runs.create(recursive: true);
    final base = folderNameFor(now ?? DateTime.now(), workspace, run);
    var name = base;
    var n = 1;
    while (await Directory('${runs.path}/$name').exists()) {
      n++;
      name = '$base-$n';
    }
    final dir = Directory('${runs.path}/$name');
    await dir.create(recursive: true);
    _ensureLayout(dir.path);
    return RunFolder._(home: home, path: dir.path, runId: name, redactor: redactor ?? Redactor.none(), lastSeq: 0);
  }

  /// Opens an existing run folder and continues its event sequence.
  static Future<RunFolder> open(String home, String runId, {Redactor? redactor}) async {
    final dir = Directory('${runsDirOf(home)}/$runId');
    if (!await dir.exists()) {
      throw StateError('run folder not found: ${dir.path}');
    }
    _ensureLayout(dir.path);
    return RunFolder._(
      home: home,
      path: dir.path,
      runId: runId,
      redactor: redactor ?? Redactor.none(),
      lastSeq: _scanLastSeq('${dir.path}/events.jsonl'),
    );
  }

  static void _ensureLayout(String path) {
    for (final sub in subfolders) {
      Directory('$path/$sub').createSync(recursive: true);
    }
  }

  static int _scanLastSeq(String eventsPath) {
    final file = File(eventsPath);
    if (!file.existsSync()) return 0;
    var last = 0;
    for (final line in file.readAsLinesSync()) {
      if (line.trim().isEmpty) continue;
      try {
        final decoded = jsonDecode(line);
        if (decoded is Map) {
          final seq = decoded['seq'];
          if (seq is num && seq.toInt() > last) last = seq.toInt();
        }
      } catch (_) {
        // A torn line from a crash is skipped; the next event continues after the max.
      }
    }
    return last;
  }

  static Object? _toEncodable(Object? value) =>
      value is DateTime ? value.toUtc().toIso8601String() : value.toString();

  /// state.json
  String get statePath => '$path/state.json';

  /// events.jsonl
  String get eventsPath => '$path/events.jsonl';

  /// run.log
  String get logPath => '$path/run.log';

  /// artifacts.json (the step blackboard).
  String get artifactsPath => '$path/artifacts.json';

  /// REPORT.md
  String get reportPath => '$path/REPORT.md';

  /// The file whose presence requests cancellation.
  String get cancelRequestPath => '$path/cancel.request';

  /// calls/
  String get callsDir => '$path/calls';

  /// gates/
  String get gatesDir => '$path/gates';

  /// escalations/
  String get escalationsDir => '$path/escalations';

  /// answers/
  String get answersDir => '$path/answers';

  /// The seq of the last appended event.
  int get lastSeq => _seq;

  /// The seq the next appended event will get.
  int get nextSeq => _seq + 1;

  /// Appends one redacted event to events.jsonl and its line to run.log.
  RunEvent append(String type, Map<String, Object?> data, {String? step, DateTime? now}) {
    final redacted = redactor.redactJson(data);
    final event = RunEvent(
      ts: (now ?? DateTime.now()).toUtc(),
      seq: ++_seq,
      runId: runId,
      type: type,
      step: step,
      data: redacted is Map ? redacted.map((k, v) => MapEntry('$k', v)) : const {},
    );
    File(eventsPath).writeAsStringSync(
      '${jsonEncode(event.toJson(), toEncodable: _toEncodable)}\n',
      mode: FileMode.append,
      flush: true,
    );
    File(logPath).writeAsStringSync('${redactor.redact(event.toLogLine())}\n', mode: FileMode.append);
    return event;
  }

  /// All events of the run, in file order (torn lines skipped).
  List<RunEvent> readEvents() {
    final file = File(eventsPath);
    if (!file.existsSync()) return const <RunEvent>[];
    final out = <RunEvent>[];
    for (final line in file.readAsLinesSync()) {
      if (line.trim().isEmpty) continue;
      try {
        final decoded = jsonDecode(line);
        if (decoded is Map) out.add(RunEvent.fromJson(Map<String, dynamic>.from(decoded)));
      } catch (_) {
        // Torn line — skipped.
      }
    }
    return out;
  }

  /// Writes redacted [content] to [relPath] atomically.
  void writeText(String relPath, String content) => _atomicWrite('$path/$relPath', redactor.redact(content));

  /// Writes redacted, pretty-printed JSON to [relPath] atomically.
  void writeJson(String relPath, Object? value) =>
      _atomicWrite('$path/$relPath', '${_pretty.convert(redactor.redactJson(value))}\n');

  /// The decoded JSON at [relPath], or null when missing or unreadable.
  Object? readJson(String relPath) {
    final file = File('$path/$relPath');
    if (!file.existsSync()) return null;
    try {
      return jsonDecode(file.readAsStringSync());
    } catch (_) {
      return null;
    }
  }

  /// Copies the text file at [sourcePath] into the folder as [name]
  /// (redacted); false when the source does not exist.
  bool freeze(String sourcePath, String name) {
    final source = File(sourcePath);
    if (!source.existsSync()) return false;
    writeText(name, source.readAsStringSync());
    return true;
  }

  /// Persists [state] to state.json.
  void writeState(RunState state) => writeJson('state.json', state.toJson());

  /// The persisted state, or null when the folder has none yet.
  RunState? readState() {
    final raw = readJson('state.json');
    return raw is Map ? RunState.fromJson(Map<String, dynamic>.from(raw)) : null;
  }

  /// Persists the step blackboard to artifacts.json.
  void writeArtifacts(Map<String, Object?> artifacts) => writeJson('artifacts.json', artifacts);

  /// The persisted blackboard (a mutable copy; empty when none).
  Map<String, Object?> readArtifacts() {
    final raw = readJson('artifacts.json');
    return raw is Map ? raw.map((k, v) => MapEntry('$k', v)) : <String, Object?>{};
  }

  /// The persisted routing overrides as role -> `providerId:model` (empty when none).
  Map<String, String> readRoutingOverrides() {
    final raw = readJson(routingOverridesFile);
    return raw is Map ? {for (final e in raw.entries) '${e.key}': '${e.value}'} : <String, String>{};
  }

  /// Persists the routing [overrides] (role -> `providerId:model`) so a resume keeps them.
  void writeRoutingOverrides(Map<String, String> overrides) => writeJson(routingOverridesFile, overrides);

  /// True when cancel.request exists.
  bool get cancelRequested => File(cancelRequestPath).existsSync();

  /// Writes cancel.request (how other processes cancel a run).
  void requestCancel(String reason) => _atomicWrite(cancelRequestPath, '${redactor.redact(reason)}\n');

  /// Writes the minimal REPORT.md (used when no full report step ran).
  void writeMinimalReport(RunState state, String summary) =>
      writeText('REPORT.md', minimalReportMarkdown(state, summary));

  /// The minimal report as markdown.
  static String minimalReportMarkdown(RunState state, String summary) {
    String cell(String s) => s.replaceAll('|', '/').replaceAll(RegExp(r'\s+'), ' ').trim();
    final sb = StringBuffer()
      ..writeln('# Gantry run ${state.runId}')
      ..writeln()
      ..writeln('- Status: ${state.status.jsonName}')
      ..writeln(
        '- Cost: ${formatUsd(state.spentUsd)} spent of an estimated ${formatUsd(state.estimateUsd)} '
        '(cost fuse at ${state.fuseMultiplier.toStringAsFixed(1)}x)',
      )
      ..writeln('- Active time: ${(state.activeMillis / 60000).toStringAsFixed(1)} min (waiting for humans excluded)')
      ..writeln()
      ..writeln('## Summary')
      ..writeln(summary.trim().isEmpty ? '(none)' : summary.trim())
      ..writeln()
      ..writeln('## Steps')
      ..writeln('| # | step | status | note |')
      ..writeln('|---|---|---|---|');
    for (final r in state.stepResults) {
      sb.writeln('| ${r.index + 1} | ${r.type} | ${r.status} | ${cell(r.note)} |');
    }
    sb
      ..writeln()
      ..writeln('## Estimate heuristic');
    if (state.estimateNotes.isEmpty) {
      sb.writeln('(no AI steps estimated)');
    } else {
      for (final n in state.estimateNotes) {
        sb.writeln('- $n');
      }
    }
    sb
      ..writeln()
      ..writeln('## Trail')
      ..writeln(
        'This is the minimal report. Details: events.jsonl (every event), run.log (one line per event), '
        'calls/ (every AI call), escalations/ and answers/, artifacts.json (the step blackboard).',
      );
    return sb.toString();
  }

  static void _atomicWrite(String filePath, String content) {
    final file = File(filePath);
    file.parent.createSync(recursive: true);
    final tmp = File('$filePath.tmp.$pid');
    tmp.writeAsStringSync(content, flush: true);
    tmp.renameSync(filePath);
  }
}
