import '../config/plan_config.dart';
import '../config/run_config.dart';
import '../config/validation.dart';
import '../engine/run_state.dart';
import '../engine/step_context.dart';
import '../events/run_event.dart';
import '../sandbox/workspace_sandbox.dart';
import 'implement/implement_step.dart';
import 'implement/manual_tasks.dart';

/// The `report` step: writes the full REPORT.md for pasting into sparring.
class ReportStep implements RunStep {
  /// Creates the step.
  const ReportStep([this.spec]);

  /// The step settings (no options in v1).
  final ReportSpec? spec;

  @override
  String get type => 'report';

  @override
  Future<StepOutcome> run(StepContext ctx) async {
    final markdown = await ReportBuilder.build(ctx);
    ctx.folder.writeText('REPORT.md', markdown);
    return StepOutcome.succeeded(
      note: 'REPORT.md written (${markdown.length} chars)',
      artifacts: const {'reportPath': 'REPORT.md', 'reportIsMinimal': false},
    );
  }
}

String _cell(Object? v) => '${v ?? ''}'.replaceAll('|', '/').replaceAll(RegExp(r'\s+'), ' ').trim();

List<Object?> _list(Object? raw) => raw is List ? raw : const <Object?>[];

Map<String, String> _stringMap(Object? raw) =>
    raw is Map ? {for (final e in raw.entries) '${e.key}': '${e.value}'} : <String, String>{};

num _num(Object? v) => v is num ? v : num.tryParse('${v ?? ''}') ?? 0;

String _oneLine(String s, {int max = 300}) {
  final t = s.replaceAll(RegExp(r'\s+'), ' ').trim();
  return t.length <= max ? t : '${t.substring(0, max)}...';
}

/// Builds REPORT.md: intent, outcome, steps, files, gates, findings,
/// escalations, manual tasks, cost, knowledge proposals, pointers.
abstract final class ReportBuilder {
  /// Upper bound of the report size.
  static const int maxChars = 60000;

  /// The status the run will end with as far as known while the report
  /// step runs (the merge hook rewrites it with the final status).
  static String provisionalStatus(StepContext ctx) {
    if (ctx.cancel.isCancelled) return RunStatus.cancelled.jsonName;
    final results = ctx.state.stepResults.where((r) => r.status != 'running').toList();
    if (results.any((r) => r.status == StepStatus.failed.name || r.status == StepStatus.skipped.name)) {
      return RunStatus.failed.jsonName;
    }
    if (results.any((r) => r.status == StepStatus.red.name) || ctx.blackboard['finalGatesRed'] == true) {
      return RunStatus.failed.jsonName;
    }
    return RunStatus.succeeded.jsonName;
  }

  static PlanConfig? _planOf(StepContext ctx) {
    final bundled = ctx.bundle.plan;
    if (bundled != null) return bundled;
    final derived = ctx.blackboard[ImplementStep.derivedPlanKey];
    if (derived is! Map) return null;
    return PlanConfig.fromMap(Map<String, dynamic>.from(derived), 'derived.plan.json', <ValidationIssue>[]);
  }

  /// The report markdown (capped at [maxChars]).
  static Future<String> build(StepContext ctx) async {
    final run = ctx.bundle.run;
    final bb = ctx.blackboard;
    final plan = _planOf(ctx);
    final sb = StringBuffer()
      ..writeln('# Gantry report — ${ctx.folder.runId}')
      ..writeln()
      ..writeln('Paste this report into the next sparring conversation. Details live in the run folder (see Pointers).')
      ..writeln();

    // 1. Intent
    sb
      ..writeln('## 1. Intent')
      ..writeln()
      ..writeln(run.intent.trim())
      ..writeln()
      ..writeln('- Run: ${run.name} (workspace ${run.workspace})');
    if (plan != null) {
      final derived = bb[ImplementStep.derivedPlanKey] is Map && ctx.bundle.plan == null;
      sb.writeln(
        '- Plan: ${plan.name.isEmpty ? '(unnamed)' : plan.name}${derived ? ' (derived by Gantry)' : ''} — '
        '${plan.workPackages.length} work package(s)',
      );
    }

    // 2. Outcome
    final targets = _stringMap(bb['targetBranches']);
    final runBranch = '${bb['runBranch'] ?? WorkspaceSandbox.branchFor(ctx.folder.runId)}';
    sb
      ..writeln()
      ..writeln('## 2. Outcome')
      ..writeln()
      ..writeln('- Status: ${provisionalStatus(ctx)}')
      ..writeln('- Run id: ${ctx.folder.runId}')
      ..writeln('- Run branch: $runBranch')
      ..writeln(
        '- Merge: ${run.merge == 'auto' ? 'pending — see the Merge section appended after the run' : 'manual'}',
      );
    if (targets.isEmpty) {
      sb.writeln('- Target branches: (workspace sandbox not prepared)');
    } else {
      sb
        ..writeln()
        ..writeln('| project | run branch | target branch |')
        ..writeln('|---|---|---|');
      for (final e in targets.entries) {
        sb.writeln('| ${e.key} | $runBranch | ${e.value} |');
      }
    }

    // 3. Per-step summary
    sb
      ..writeln()
      ..writeln('## 3. Per-step summary')
      ..writeln()
      ..writeln('| # | step | status | note |')
      ..writeln('|---|---|---|---|');
    for (final r in ctx.state.stepResults) {
      final status = r.status == 'running' ? 'running (this report)' : r.status;
      sb.writeln('| ${r.index + 1} | ${r.type} | $status | ${_cell(r.note)} |');
    }
    final wps = _list(bb['wpResults']);
    if (wps.isNotEmpty) {
      sb
        ..writeln()
        ..writeln('Work packages:');
      for (final w in wps) {
        if (w is! Map) continue;
        final applied = _list(w['applied']);
        final skipped = _list(w['skipped']);
        final stop = w['stopReason'] == null ? '' : ' — ${w['stopReason']}';
        sb.writeln(
          '- WP ${w['index']} ${w['title']}: ${w['red'] == true ? 'RED' : 'green'} — ${applied.length} file(s) written, '
          '${skipped.length} skipped, ${w['attempts']} attempt(s)$stop',
        );
        final summary = '${w['summary'] ?? ''}'.trim();
        if (summary.isNotEmpty) sb.writeln('  - summary: ${_oneLine(summary)}');
      }
    }

    // 4. Files changed
    sb
      ..writeln()
      ..writeln('## 4. Files changed')
      ..writeln();
    final sandbox = ctx.services.maybe<WorkspaceSandbox>();
    if (sandbox == null || !sandbox.isPrepared) {
      sb.writeln('(workspace sandbox not prepared - no worktrees to diff)');
    } else {
      for (final p in sandbox.projects) {
        try {
          final stat = (await sandbox.git.diffStat(sandbox.projectRoot(p), sandbox.baseCommit(p))).trim();
          if (stat.isEmpty) {
            sb.writeln('- $p: no changes');
          } else {
            sb
              ..writeln('### $p (base ${sandbox.baseCommit(p).substring(0, 7)}..HEAD)')
              ..writeln('```')
              ..writeln(stat)
              ..writeln('```');
          }
        } catch (error) {
          sb.writeln('- $p: diff failed: ${_oneLine('$error')}');
        }
      }
    }
    final skippedAll = [
      for (final w in wps)
        if (w is Map)
          for (final s in _list(w['skipped']))
            if (s is Map) 'WP ${w['index']}: `${s['path']}` — ${s['reason']}',
    ];
    if (skippedAll.isNotEmpty) {
      sb
        ..writeln()
        ..writeln('Skipped files (blocked by the write policy, never written):');
      for (final s in skippedAll) {
        sb.writeln('- $s');
      }
    }

    // 5. Gates
    sb
      ..writeln()
      ..writeln('## 5. Gates')
      ..writeln();
    final finalGates = _list(bb['finalGates']);
    if (finalGates.isEmpty) {
      sb.writeln('(no gate step ran)');
    } else {
      sb
        ..writeln('| project | level | baseline | now new / persisting | status |')
        ..writeln('|---|---|---|---|---|');
      for (final g in finalGates) {
        if (g is! Map) continue;
        final newCount = _list(g['newSignatures']).length;
        sb.writeln(
          '| ${g['project']} | ${g['level']} | ${g['baselineStatus']} (${g['baselineCount']}) | '
          '$newCount / ${g['persistingCount']} | ${g['status']} |',
        );
      }
      for (final g in finalGates) {
        if (g is! Map) continue;
        for (final s in _list(g['newSignatures'])) {
          if (s is Map) sb.writeln('- new in ${g['project']}/${g['level']}: ${s['file']} [${s['code']}] ${s['message']}');
        }
      }
    }
    final wpGateLines = [
      for (final w in wps)
        if (w is Map)
          for (final g in _list(w['gates']))
            if (g is Map)
              'WP ${w['index']}: ${g['project']}/${g['level']} ${g['status']} (${_list(g['newSignatures']).length} new)',
    ];
    if (wpGateLines.isNotEmpty) {
      sb
        ..writeln()
        ..writeln('Per-WP gates (last attempt):');
      for (final l in wpGateLines) {
        sb.writeln('- $l');
      }
    }

    // 6. Findings
    sb
      ..writeln()
      ..writeln('## 6. Findings')
      ..writeln();
    final findings = [
      for (final f in _list(bb['findings']))
        if (f is Map) f,
    ];
    if (findings.isEmpty) {
      sb.writeln('none');
    } else {
      for (final severity in const ['blocker', 'major', 'minor']) {
        final group = findings.where((f) => '${f['severity']}' == severity).toList();
        if (group.isEmpty) continue;
        sb.writeln('### $severity');
        for (final f in group) {
          sb.writeln('- [${f['source'] ?? '-'}] ${f['text']}');
        }
      }
      final other = findings.where((f) => !const ['blocker', 'major', 'minor'].contains('${f['severity']}')).toList();
      for (final f in other) {
        sb.writeln('- [${f['severity']}] ${f['text']}');
      }
    }

    // 7. Escalations
    sb
      ..writeln()
      ..writeln('## 7. Escalations and answers')
      ..writeln();
    final escalations = ctx.escalations.list();
    if (escalations.isEmpty) {
      sb.writeln('none');
    } else {
      for (final e in escalations) {
        final answer = ctx.escalations.readAnswer(e.id);
        final a = answer == null
            ? 'unanswered'
            : '${answer.optionId ?? '(free text)'}${answer.text.trim().isEmpty ? '' : ' — ${_oneLine(answer.text)}'}';
        sb.writeln('- `${e.id}` (${e.escalationClass}): ${_oneLine(e.question)} → $a');
      }
    }

    // 8. Manual tasks
    sb
      ..writeln()
      ..writeln('## 8. Parked manual tasks')
      ..writeln();
    final hints = [
      for (final h in _list(bb['manifestHints']))
        if (h is Map)
          ManualTask(kind: 'package', target: '${h['project']}:${h['package']}', text: '${h['task'] ?? ''}'),
    ];
    final tasks = ManualTasks.dedupe([
      ...ManualTasks.fromBlackboard(bb[ManualTasks.blackboardKey]),
      ...ManualTasks.fromPlan(plan),
      ...hints,
    ]);
    if (tasks.isEmpty) {
      sb.writeln('none');
    } else {
      for (final t in tasks) {
        sb.writeln(t.toLine());
      }
    }

    // 9. Cost and duration
    final byKey = <String, List<num>>{};
    var calls = 0;
    var unpriced = 0;
    for (final e in ctx.folder.readEvents()) {
      if (e.type != RunEventType.callFinished || e.data['ok'] != true) continue;
      calls++;
      final key = '${e.data['role'] ?? '-'}|${e.data['model'] ?? '-'}';
      final agg = byKey.putIfAbsent(key, () => <num>[0, 0, 0, 0]);
      agg[0] += 1;
      agg[1] += _num(e.data['inputTokens']);
      agg[2] += _num(e.data['outputTokens']) + _num(e.data['thoughtsTokens']);
      if (e.data['costUsd'] == null) unpriced++;
      agg[3] += _num(e.data['costUsd']);
    }
    sb
      ..writeln()
      ..writeln('## 9. Cost and duration')
      ..writeln()
      ..writeln(
        '- Spent: ${formatUsd(ctx.cost.spentUsd)} of an estimated ${formatUsd(ctx.cost.estimateUsd)} '
        '(cost fuse at ${ctx.cost.multiplier.toStringAsFixed(1)}x)',
      )
      ..writeln('- Active wall time: ${(ctx.clock.activeMillis / 60000).toStringAsFixed(1)} min (waiting for humans excluded)')
      ..writeln('- AI calls: $calls${unpriced == 0 ? '' : ' ($unpriced without a known price, counted as \$0)'}');
    if (byKey.isNotEmpty) {
      sb
        ..writeln()
        ..writeln('| role | model | calls | input tokens | output tokens | cost |')
        ..writeln('|---|---|---|---|---|---|');
      for (final e in byKey.entries) {
        final parts = e.key.split('|');
        final v = e.value;
        sb.writeln(
          '| ${parts.first} | ${parts.last} | ${v[0].toInt()} | ${v[1].toInt()} | ${v[2].toInt()} | '
          '${formatUsd(v[3].toDouble(), digits: 4)} |',
        );
      }
    }
    sb
      ..writeln()
      ..writeln('Estimate heuristic:');
    if (ctx.state.estimateNotes.isEmpty) {
      sb.writeln('- (no AI steps estimated)');
    } else {
      for (final n in ctx.state.estimateNotes) {
        sb.writeln('- $n');
      }
    }

    // 10. Knowledge proposals
    sb
      ..writeln()
      ..writeln('## 10. Proposed knowledge updates')
      ..writeln();
    final proposals = _list(bb['knowledgeProposals']);
    if (proposals.isEmpty) {
      sb.writeln('none');
    } else {
      for (final p in proposals) {
        if (p is Map) {
          final file = '${p['file'] ?? ''}';
          sb.writeln('- ${file.isEmpty ? '' : '$file: '}${p['text'] ?? p['proposal'] ?? p}');
        } else {
          sb.writeln('- $p');
        }
      }
    }

    // 11. Pointers
    final path = ctx.folder.path;
    sb
      ..writeln()
      ..writeln('## 11. Pointers')
      ..writeln()
      ..writeln('- Run folder: $path')
      ..writeln('- REPORT.md: ${ctx.folder.reportPath}')
      ..writeln('- Events (every event): ${ctx.folder.eventsPath}')
      ..writeln('- Log (one line per event): ${ctx.folder.logPath}')
      ..writeln('- AI calls: ${ctx.folder.callsDir}')
      ..writeln('- Gate reports and baselines: ${ctx.folder.gatesDir}')
      ..writeln('- Work package attempts: $path/wps')
      ..writeln('- Escalations / answers: ${ctx.folder.escalationsDir} / ${ctx.folder.answersDir}')
      ..writeln('- Blackboard: ${ctx.folder.artifactsPath}');
    if (bb[ImplementStep.derivedPlanKey] is Map) sb.writeln('- Derived plan: $path/derived.plan.json');
    for (final p in targets.keys) {
      sb.writeln('- Worktree $p: $path/ws/$p');
    }

    var text = sb.toString();
    if (text.length > maxChars) {
      text = '${text.substring(0, maxChars - 200)}\n\n[... report truncated at $maxChars chars - see the run folder ...]\n';
    }
    return text;
  }
}
