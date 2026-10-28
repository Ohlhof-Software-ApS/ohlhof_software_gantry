import 'dart:convert';
import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart' show Escalation, EscalationStore, RunFolder;
import 'package:gantry_platform_kernel/gantry_platform_kernel.dart' show kReviewKey;

import '../server/run_queue.dart';
import 'room_tools.dart';

const JsonEncoder _pretty = JsonEncoder.withIndent('  ');

/// Read-only text readers over Gantry run folders below `home/runs` (status, escalations, review, report).
class RunReaders {
  /// Creates the readers; [queue] defaults to a `RunQueue` over [home].
  RunReaders({required this.home, RunQueue? queue}) : queue = queue ?? RunQueue(home: home);

  /// The Gantry home.
  final String home;

  /// The file-based run queue used for ids, summaries and states.
  final RunQueue queue;

  /// An error text when [runId] is invalid or unknown, else null.
  String? checkRunId(String runId) {
    if (!RunQueue.isValidRunId(runId) || !queue.exists(runId)) return 'unknown run "$runId"';
    return null;
  }

  /// One line per run (id, status, workspace, run), newest first, cut to head plus tail at [maxChars] (the room passes room.yaml `toolResultChars`).
  RoomToolResult runList({int limit = 30, int maxChars = kRoomToolResultCap}) {
    final runs = queue.list();
    if (runs.isEmpty) {
      return RoomToolResult.capped('run_list', 'no runs below ${queue.runsDir}', maxChars: maxChars);
    }
    final sb = StringBuffer();
    for (final s in runs.take(limit)) {
      sb.writeln('${s.runId}  ${s.status.jsonName}  ${s.workspace}  ${s.run}');
    }
    if (runs.length > limit) sb.writeln('... ${runs.length - limit} more runs');
    return RoomToolResult.capped('run_list', sb.toString(), maxChars: maxChars);
  }

  /// The run summary as pretty JSON plus the waiting escalation id, cut to head plus tail at [maxChars] (the room passes room.yaml `toolResultChars`).
  Future<RoomToolResult> status(String runId, {int maxChars = kRoomToolResultCap}) async {
    final error = checkRunId(runId);
    if (error != null) return RoomToolResult.denied('run_status', error);
    final summary = queue.summary(runId);
    if (summary == null) return RoomToolResult.denied('run_status', 'unknown run "$runId"');
    final waiting = queue.readState(runId)?.waitingEscalationId;
    return RoomToolResult.capped(
      'run_status',
      '${_pretty.convert(summary.toJson())}\nwaiting escalation: ${waiting ?? 'none'}\n',
      maxChars: maxChars,
    );
  }

  /// Every escalation of the run with options, recommendation and answer; the waiting one is marked WAITING; cut to head plus tail at [maxChars] (the room passes room.yaml `toolResultChars`).
  Future<RoomToolResult> escalations(String runId, {int maxChars = kRoomToolResultCap}) async {
    final error = checkRunId(runId);
    if (error != null) return RoomToolResult.denied('run_escalations', error);
    final store = EscalationStore(await RunFolder.open(home, runId));
    final waiting = queue.readState(runId)?.waitingEscalationId;
    final list = store.list();
    if (list.isEmpty) {
      return RoomToolResult.capped('run_escalations', 'no escalations in run $runId', maxChars: maxChars);
    }
    final sb = StringBuffer();
    for (final e in list) {
      sb
        ..writeln('## ${e.id}${e.id == waiting ? ' (WAITING)' : ''}')
        ..writeln('class: ${e.escalationClass}')
        ..writeln('question: ${e.question}');
      if (e.context.trim().isNotEmpty) sb.writeln('context:\n${e.context.trim()}');
      if (e.options.isEmpty) {
        sb.writeln('options: (free text)');
      } else {
        sb.writeln('options:');
        for (final o in e.options) {
          sb.writeln('- ${o.id}: ${o.label}');
        }
      }
      sb
        ..writeln('recommendation: ${e.recommendation.isEmpty ? '(none)' : e.recommendation}')
        ..writeln('createdAt: ${e.createdAt?.toIso8601String() ?? '(unknown)'}');
      final answer = store.readAnswer(e.id);
      if (answer != null) {
        sb.writeln('answer: option ${answer.optionId ?? '(none)'}, text "${answer.text}" at ${answer.at.toIso8601String()}');
      }
      sb.writeln();
    }
    return RoomToolResult.capped('run_escalations', sb.toString(), maxChars: maxChars);
  }

  /// The review.md of the review step, the recorded review (pretty JSON) and any `review-*.md` files of the run folder, cut to head plus tail at [maxChars] (the room passes room.yaml `toolResultChars`).
  Future<RoomToolResult> review(String runId, {int maxChars = kRoomToolOutputCap}) async {
    final error = checkRunId(runId);
    if (error != null) return RoomToolResult.denied('run_review', error);
    final folder = await RunFolder.open(home, runId);
    final sb = StringBuffer();
    final md = File('${folder.path}/review.md');
    if (md.existsSync()) {
      sb
        ..writeln('## review.md')
        ..writeln(md.readAsStringSync());
    }
    final record = folder.readArtifacts()[kReviewKey];
    if (record != null) {
      if (sb.isNotEmpty) sb.writeln();
      sb
        ..writeln('## Recorded review (artifacts.json)')
        ..writeln(_pretty.convert(record));
    }
    final files = Directory(folder.path).listSync().whereType<File>().where((f) {
      final name = f.uri.pathSegments.last;
      return name.startsWith('review-') && name.endsWith('.md');
    }).toList()..sort((a, b) => a.path.compareTo(b.path));
    for (final f in files) {
      if (sb.isNotEmpty) sb.writeln();
      sb
        ..writeln('## ${f.uri.pathSegments.last}')
        ..writeln(f.readAsStringSync());
    }
    if (sb.isEmpty) return RoomToolResult.capped('run_review', 'no review yet for $runId', maxChars: maxChars);
    return RoomToolResult.capped('run_review', sb.toString(), maxChars: maxChars);
  }

  /// The content of REPORT.md, or `no report yet`, cut to head plus tail at [maxChars] (the room passes room.yaml `toolResultChars`).
  Future<RoomToolResult> report(String runId, {int maxChars = kRoomToolOutputCap}) async {
    final error = checkRunId(runId);
    if (error != null) return RoomToolResult.denied('run_report', error);
    final folder = await RunFolder.open(home, runId);
    final file = File(folder.reportPath);
    return RoomToolResult.capped(
      'run_report',
      file.existsSync() ? file.readAsStringSync() : 'no report yet',
      maxChars: maxChars,
    );
  }

  /// The escalations of [runId] (empty for invalid or unknown runs).
  Future<List<Escalation>> escalationsOf(String runId) async {
    if (checkRunId(runId) != null) return const <Escalation>[];
    return EscalationStore(await RunFolder.open(home, runId)).list();
  }
}
