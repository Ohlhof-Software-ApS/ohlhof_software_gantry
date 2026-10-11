import 'dart:convert';
import 'dart:io';

import '../engine/run_state.dart';
import '../engine/step_context.dart';
import '../events/run_event.dart';
import '../steps/review/citation_validator.dart' show kRejectedCitationsKey;

List<Object?> _list(Object? raw) => raw is List ? raw : const <Object?>[];

bool _isTestPath(String p) {
  final path = p.split(':').first;
  return path.endsWith('_test.dart') ||
      path.endsWith('.test.ts') ||
      path.endsWith('.test.tsx') ||
      path.contains('/test/') ||
      path.contains('/integration_test/');
}

/// One line of the workspace findings ledger.
class LedgerEntry {
  /// Creates an entry.
  const LedgerEntry({
    required this.runId,
    required this.ts,
    required this.text,
    this.evidence = const [],
    required this.grade,
    required this.anchor,
  });

  /// An entry for a blackboard finding: measured when it carries evidence,
  /// anchored at a capture, a test or a path.
  factory LedgerEntry.fromFinding(String runId, Map<dynamic, dynamic> finding, DateTime ts) {
    final evidence = [
      for (final p in _list(finding['paths']))
        if ('$p'.trim().isNotEmpty) '$p'.trim(),
    ];
    final source = '${finding['source'] ?? ''}';
    final anchor = source == 'capture'
        ? 'capture'
        : (source == 'red_first' || evidence.any(_isTestPath) ? 'test' : 'path');
    return LedgerEntry(
      runId: runId,
      ts: ts.toUtc(),
      text: '${finding['text'] ?? ''}'.trim(),
      evidence: evidence,
      grade: evidence.isEmpty ? 'assumed' : 'measured',
      anchor: anchor,
    );
  }

  /// The run that found it.
  final String runId;

  /// When it was recorded.
  final DateTime ts;

  /// The finding.
  final String text;

  /// Citations / paths backing it.
  final List<String> evidence;

  /// measured | assumed.
  final String grade;

  /// path | capture | test.
  final String anchor;

  /// JSON representation (one ledger line).
  Map<String, Object?> toJson() => {
    'runId': runId,
    'ts': ts.toUtc().toIso8601String(),
    'text': text,
    'evidence': evidence,
    'grade': grade,
    'anchor': anchor,
  };
}

/// The append-only ledger `<configRoot>/workspaces/<workspace>/findings.jsonl`.
class FindingsLedger {
  /// Creates a ledger at [path].
  FindingsLedger(this.path);

  /// The ledger path of [workspace] below [configRoot].
  static String pathFor(String configRoot, String workspace) {
    var root = configRoot.replaceAll('\\', '/').trim();
    while (root.length > 1 && root.endsWith('/')) {
      root = root.substring(0, root.length - 1);
    }
    return '$root/workspaces/$workspace/findings.jsonl';
  }

  /// The ledger file.
  final String path;

  /// Every readable line (torn lines skipped).
  List<Map<String, Object?>> read() {
    final file = File(path);
    if (!file.existsSync()) return const <Map<String, Object?>>[];
    final out = <Map<String, Object?>>[];
    for (final line in file.readAsLinesSync()) {
      if (line.trim().isEmpty) continue;
      try {
        final decoded = jsonDecode(line);
        if (decoded is Map) out.add(decoded.map((k, v) => MapEntry('$k', v)));
      } catch (_) {
        // A torn line is skipped; the ledger stays append-only.
      }
    }
    return out;
  }

  /// Appends [entries] that are not in the ledger yet (same runId + text)
  /// and returns how many were written.
  int append(Iterable<LedgerEntry> entries) {
    final known = {for (final e in read()) '${e['runId']}|${e['text']}'};
    final sb = StringBuffer();
    var written = 0;
    for (final e in entries) {
      if (e.text.isEmpty || !known.add('${e.runId}|${e.text}')) continue;
      sb.writeln(jsonEncode(e.toJson()));
      written++;
    }
    if (written == 0) return 0;
    final file = File(path);
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(sb.toString(), mode: FileMode.append, flush: true);
    return written;
  }
}

/// After the run: appends the blackboard findings to the workspace ledger
/// (redacted) and lists findings rejected for invalid citations in a
/// REPORT.md appendix - so report_step stays untouched.
class FindingsLedgerHook extends RunHook {
  /// Creates the hook.
  const FindingsLedgerHook();

  /// Heading of the REPORT.md appendix.
  static const String appendixHeading = '## Appendix: rejected citations';

  @override
  Future<void> afterRun(StepContext ctx, RunStatus status) async {
    final findings = [
      for (final f in _list(ctx.blackboard['findings']))
        if (f is Map) f,
    ];
    if (findings.isNotEmpty) {
      final ledger = FindingsLedger(FindingsLedger.pathFor(ctx.bundle.configRoot, ctx.bundle.run.workspace));
      final now = DateTime.now().toUtc();
      final redactor = ctx.folder.redactor;
      final entries = [
        for (final f in findings)
          LedgerEntry.fromFinding(ctx.folder.runId, {
            ...f,
            'text': redactor.redact('${f['text'] ?? ''}'),
          }, now),
      ];
      try {
        final written = ledger.append(entries);
        ctx.emit(RunEventType.info, {
          'message': 'findings ledger: $written new line(s) appended to ${ledger.path}',
          'file': ledger.path,
          'written': written,
        });
      } catch (error) {
        ctx.emit(RunEventType.warning, {'message': 'findings ledger append failed: $error'});
      }
    }
    _appendix(ctx);
  }

  void _appendix(StepContext ctx) {
    final rejected = [
      for (final r in _list(ctx.blackboard[kRejectedCitationsKey]))
        if (r is Map) r,
    ];
    if (rejected.isEmpty) return;
    final file = File(ctx.folder.reportPath);
    final text = file.existsSync() ? file.readAsStringSync() : '';
    if (text.contains(appendixHeading)) return;
    final sb = StringBuffer()
      ..writeln(appendixHeading)
      ..writeln()
      ..writeln(
        'Findings whose citation did not point at a line of a file attached in full to that call. '
        'They were logged and never acted on.',
      )
      ..writeln();
    for (final r in rejected) {
      sb.writeln('- [${r['source'] ?? '-'}] ${r['text']} — citation: ${r['citation']} — ${r['reason']}');
    }
    final section = sb.toString();
    ctx.folder.writeText('REPORT.md', text.trim().isEmpty ? section : '${text.trimRight()}\n\n$section');
  }
}
