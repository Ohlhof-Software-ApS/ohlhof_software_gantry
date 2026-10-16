import 'package:ohlhof_software_ai_core/call.dart' show FileAttachment;

import '../../config/plan_config.dart';
import '../../config/run_config.dart';
import '../../context/context_selector.dart';
import '../../context/import_resolver.dart';
import '../../context/surface_map.dart';
import '../../engine/cancel_token.dart';
import '../../engine/escalation.dart';
import '../../engine/run_state.dart';
import '../../engine/step_context.dart';
import '../../engine/stop_rules.dart';
import '../../events/run_event.dart';
import '../../gates/gate_runner.dart';
import '../../gates/red_first.dart';
import '../../gates/seam_check.dart';
import '../../sandbox/workspace_sandbox.dart';
import '../implement/wp_executor.dart';
import '../review/citation_validator.dart';
import 'triage_part.dart';

List<Object?> _list(Object? raw) => raw is List ? raw : const <Object?>[];

String _short(String s, {int max = 80}) {
  final t = s.replaceAll(RegExp(r'\s+'), ' ').trim();
  return t.length <= max ? t : '${t.substring(0, max)}...';
}

class _RedGate {
  _RedGate({required this.project, required this.level, required this.signatures, this.tail = ''});

  factory _RedGate.fromReport(GateReport r) => _RedGate(
    project: r.project,
    level: r.level,
    signatures: [for (final s in r.newSignatures) s.toJson()],
    tail: r.tail,
  );

  final String project;
  final String level;
  final List<Map<String, Object?>> signatures;
  final String tail;

  String get key => '$project|$level';
}

/// The `triage` step: runs only when a final gate or a work package ended
/// red. Sends the new red signatures (never env output), the diffs and the
/// failing code to a model, validates every evidence citation, fixes
/// mechanical root causes through the WpExecutor (routing role `fix`),
/// escalates the rest and re-evaluates the red gates - at most [maxCycles]
/// cycles under the stop rules.
class TriageStep implements RunStep {
  /// Creates the step; [diffOf] overrides the sandbox diff (tests),
  /// [fixIndexBase] moves the fix WP indices, [recordPrefix] the run-folder
  /// records and [finalGatesOnly] ignores red work packages.
  TriageStep(
    this.spec, {
    this.diffOf,
    int? fixIndexBase,
    this.recordPrefix = 'triage/',
    this.finalGatesOnly = false,
  }) : indexBase = fixIndexBase ?? TriageStep.fixIndexBase;

  /// Triage cycles per step.
  static const int maxCycles = 2;

  /// Diff cap per project.
  static const int diffCapChars = 60000;

  /// Output tail cap per red gate.
  static const int tailCapChars = 4000;

  /// First index of synthetic fix work packages.
  static const int fixIndexBase = 100;

  /// Blackboard key of the triage record.
  static const String triageKey = 'triage';

  /// The routing role of the triage fix work packages.
  static const String fixRole = 'fix';

  /// The step settings.
  final TriageSpec spec;

  /// Project -> diff override.
  final Future<String> Function(String project)? diffOf;

  /// First index of the synthetic fix WPs of this instance.
  final int indexBase;

  /// Folder prefix of the run-folder records (`triage/` by default).
  final String recordPrefix;

  /// True when only the red final gates are triaged (red work packages are ignored).
  final bool finalGatesOnly;

  /// The blackboard key of this instance's record: [recordPrefix] without its trailing slash.
  String get artifactKey =>
      recordPrefix.endsWith('/') ? recordPrefix.substring(0, recordPrefix.length - 1) : recordPrefix;

  static const List<EscalationOption> _defaultOptions = [
    EscalationOption(
      id: 'fix',
      label: 'Fix as proposed',
      consequence:
          'Gantry executes a fix work package with the proposal (your answer text becomes the fix hint)',
    ),
    EscalationOption(
      id: 'leave',
      label: 'Leave it red',
      consequence: 'the decision is recorded; the gate stays red',
    ),
  ];

  @override
  String get type => 'triage';

  @override
  Future<StepOutcome> run(StepContext ctx) async {
    final redWps = [
      if (!finalGatesOnly)
        for (final w in _list(ctx.blackboard[WpExecutor.resultsKey]))
          if (w is Map && w['red'] == true) w,
    ];
    final gatesRed = ctx.blackboard['finalGatesRed'] == true;
    if (!gatesRed && redWps.isEmpty) {
      return const StepOutcome.skipped('no red final gate and no red work package - nothing to triage');
    }
    final executor = ctx.services.maybe<WpExecutor>();
    if (executor == null) return const StepOutcome.failed('no wp executor registered');
    executor.attach(ctx);
    if (!executor.canResolveRoots) return const StepOutcome.failed('workspace sandbox is not prepared');
    final gates = ctx.services.maybe<GateRunner>();

    var reds = _collectReds(ctx);
    if (reds.isEmpty) {
      return StepOutcome.red(
        gatesRed
            ? 'no model-safe red gate (environment failures are never sent to a model) - fix the environment'
            : '${redWps.length} red work package(s) without red gate signatures - nothing triage can cite',
      );
    }
    ctx.emit(RunEventType.info, {
      'message':
          'triage: ${reds.length} red gate(s): ${reds.map((r) => '${r.project}/${r.level}').join(', ')}',
      'gates': [for (final r in reds) r.key],
    });

    final tracker = StopRuleTracker(ctx.bundle.run.stopRules);
    final budget =
        ctx.bundle.run.stepsOf<ImplementSpec>().firstOrNull?.contextBudgetTokens ??
        ContextSelector.kDefaultBudgetTokens;
    final actions = <Map<String, Object?>>[];
    final summaries = <String>[];
    var cycle = 0;
    var stopReason = '';
    var envStop = false;

    while (reds.isNotEmpty && cycle < maxCycles) {
      cycle++;
      ctx.cancel.throwIfCancelled();
      final snap = executor.snapshot();
      final slice = _slice(snap, reds, budget);
      final projects = {...reds.map((r) => r.project), ..._touched(ctx)}.toList()..sort();
      final diffs = await _diffs(ctx, projects);
      final input = TriagePart.buildInput(
        intent: ctx.bundle.run.intent,
        cycle: cycle,
        maxCycles: maxCycles,
        redGates: _redText(reds),
        diffs: diffs,
        contextExplanation: slice.explanation,
        dossierSummary: WpExecutor.dossierSummary(ctx.blackboard),
        escalate: spec.escalate,
        decisions: ctx.decisions,
      );

      TriageOutput output;
      try {
        final result = await ctx
            .stageRunner('triage')
            .execute(
              stage: 'triage',
              part: const TriagePart(),
              input: input,
              files: [
                for (final f in slice.files)
                  FileAttachment(path: f.path, content: f.content, readOnly: f.readOnly),
              ],
              contextSections: [if (slice.surface.trim().isNotEmpty) slice.surface],
              tags: {'cycle': cycle},
            );
        output = TriageOutput.parse(result.json);
      } on RunCancelled {
        rethrow;
      } catch (error) {
        if (ctx.cancel.isCancelled) rethrow;
        return StepOutcome.failed('triage call in cycle $cycle failed: $error');
      }
      if (output.summary.isNotEmpty) summaries.add('cycle $cycle: ${output.summary}');

      final counts = CitationValidator.lineCounts(slice.files);
      final valid = <TriageFinding>[];
      final rejected = <Map<String, Object?>>[];
      for (final f in output.findings) {
        if (f.rootCause.isEmpty) continue;
        final checked = CitationValidator.filter(f.evidence, counts);
        if (checked.kept.isEmpty) {
          rejected.add({
            'text': f.rootCause,
            'citation': f.evidence.join(', '),
            'reason': checked.problems.isEmpty ? 'no evidence citation' : checked.problems.join('; '),
          });
          continue;
        }
        valid.add(f.withEvidence(checked.kept));
      }
      CitationValidator.record(ctx, source: 'triage', rejected: rejected);
      ctx.folder.writeJson('${recordPrefix}cycle_${cycle.toString().padLeft(2, '0')}.json', {
        'cycle': cycle,
        'summary': output.summary,
        'attached': [for (final f in slice.files) f.path],
        'findings': [for (final f in valid) f.toJson()],
        'rejected': rejected,
      });

      var fixed = 0;
      var nextIndex = indexBase + cycle * 10;
      final flaky = <TriageFinding>[];
      for (final f in valid) {
        ctx.cancel.throwIfCancelled();
        recordFinding(
          ctx,
          GateFinding(
            source: 'triage',
            severity: 'major',
            text: '[${f.classification}] ${f.rootCause}',
            paths: f.evidence,
          ),
        );
        final listed = f.escalationClass.isNotEmpty && spec.escalate.contains(f.escalationClass);
        if (f.classification == 'mechanical' && !listed) {
          final r = await _fix(ctx, executor, f, nextIndex++, null);
          actions.add(_action(cycle, f, r == null ? 'fix_not_executed' : 'fix_wp', wp: r));
          if (r != null) fixed++;
        } else if (f.classification == 'env') {
          final answer = await ctx.escalate(_envEscalation(f));
          final choice = (answer.optionId ?? answer.text).trim().toLowerCase();
          actions.add(_action(cycle, f, 'escalated', answer: choice));
          if (choice == 'stop') {
            envStop = true;
            stopReason = 'environment failure - a human chose stop';
            break;
          }
        } else if (f.classification == 'flaky') {
          flaky.add(f);
          actions.add(_action(cycle, f, 'rerun'));
        } else {
          final options = f.options.isEmpty ? _defaultOptions : f.options;
          final answer = await ctx.escalate(_decisionEscalation(f, options));
          if (_saysFix(answer, options)) {
            final r = await _fix(ctx, executor, f, nextIndex++, _hint(answer, options));
            actions.add(
              _action(cycle, f, r == null ? 'fix_not_executed' : 'fix_wp', wp: r, answer: answer.optionId),
            );
            if (r != null) fixed++;
          } else {
            actions.add(_action(cycle, f, 'decision_recorded', answer: answer.optionId ?? answer.text));
          }
        }
      }
      if (envStop) break;

      if (fixed == 0 && flaky.isEmpty) {
        stopReason = 'cycle $cycle applied no fix (decisions recorded, nothing to re-evaluate)';
        break;
      }
      if (gates == null) {
        stopReason = 'no gate runner registered - the red gates cannot be re-evaluated';
        break;
      }
      var reports = await _reevaluate(ctx, gates, reds, cycle);
      if (flaky.isNotEmpty && reports.any((r) => r.isRed)) {
        var flakyFixed = 0;
        for (final f in flaky) {
          final options = f.options.isEmpty ? _defaultOptions : f.options;
          final answer = await ctx.escalate(_flakyEscalation(f, options));
          if (_saysFix(answer, options)) {
            final r = await _fix(ctx, executor, f, nextIndex++, _hint(answer, options));
            actions.add(
              _action(cycle, f, r == null ? 'fix_not_executed' : 'fix_wp', wp: r, answer: answer.optionId),
            );
            if (r != null) flakyFixed++;
          } else {
            actions.add(_action(cycle, f, 'decision_recorded', answer: answer.optionId ?? answer.text));
          }
        }
        if (flakyFixed > 0) reports = await _reevaluate(ctx, gates, reds, cycle);
      }

      final envReports = reports.where((r) => r.status == GateStatus.env).toList();
      reds = [
        for (final r in reports)
          if (r.isRed) _RedGate.fromReport(r),
      ];
      if (envReports.isNotEmpty) {
        envStop = true;
        stopReason =
            'environment failure while re-evaluating ${envReports.map((r) => '${r.project}/${r.level}').join(', ')}';
        break;
      }
      if (reds.isEmpty) break;
      final decision = tracker.recordFixRound({
        for (final r in reds)
          for (final s in r.signatures) '${s['key'] ?? '${s['file']}|${s['code']}|${s['message']}'}',
      });
      if (decision.isStop) {
        final rule = decision == StopDecision.stopSameErrorTwice ? 'sameErrorTwice' : 'noProgressRounds';
        stopReason = 'stop rule $rule';
        ctx.emit(RunEventType.stopRule, {
          'message': 'triage: $rule - no more cycles',
          'rule': rule,
          'decision': 'stop',
          'cycle': cycle,
        });
        break;
      }
    }
    if (reds.isNotEmpty && stopReason.isEmpty) {
      stopReason = 'max $maxCycles triage cycle(s) reached with red gates';
    }

    final green = reds.isEmpty && !envStop;
    if (green) _markResolved(ctx);
    final record = <String, Object?>{
      'cycles': cycle,
      'outcome': green ? 'succeeded' : 'red',
      'stopReason': stopReason,
      'actions': actions,
      'summaries': summaries,
      'remainingRed': [for (final r in reds) r.key],
    };
    ctx.folder.writeJson('${recordPrefix}summary.json', record);
    final note =
        '$cycle cycle(s), ${actions.where((a) => a['action'] == 'fix_wp').length} fix WP(s), '
        '${actions.where((a) => a['action'] == 'decision_recorded' || a['action'] == 'escalated').length} escalation(s)';
    if (green) {
      return StepOutcome.succeeded(note: '$note - red gates are green again', artifacts: {artifactKey: record});
    }
    return StepOutcome.red('$note - still red: $stopReason', artifacts: {artifactKey: record});
  }

  List<_RedGate> _collectReds(StepContext ctx) {
    final out = <String, _RedGate>{};
    void take(Object? raw) {
      for (final g in _list(raw)) {
        if (g is! Map || '${g['status']}' != GateStatus.red.name) continue;
        final project = '${g['project'] ?? ''}';
        final level = '${g['level'] ?? ''}';
        if (project.isEmpty || level.isEmpty || out.containsKey('$project|$level')) continue;
        out['$project|$level'] = _RedGate(
          project: project,
          level: level,
          signatures: [
            for (final s in _list(g['newSignatures']))
              if (s is Map) s.map((k, v) => MapEntry('$k', v)),
          ],
          tail: _tailOf(ctx, '${g['file'] ?? ''}'),
        );
      }
    }

    if (ctx.blackboard['finalGatesRed'] == true) take(ctx.blackboard['finalGates']);
    if (!finalGatesOnly) {
      for (final w in _list(ctx.blackboard[WpExecutor.resultsKey])) {
        if (w is Map && w['red'] == true) take(w['gates']);
      }
    }
    return out.values.toList();
  }

  static String _tailOf(StepContext ctx, String file) {
    if (file.trim().isEmpty) return '';
    final raw = ctx.folder.readJson(file);
    return raw is Map ? '${raw['tail'] ?? ''}' : '';
  }

  static List<String> _touched(StepContext ctx) => [
    for (final p in _list(ctx.blackboard['touchedProjects']))
      if (ctx.bundle.workspace.project('$p') != null) '$p',
  ];

  static String _redText(List<_RedGate> reds) {
    final sb = StringBuffer();
    for (final r in reds) {
      sb.writeln(
        'Gate ${r.level} on ${r.project}: ${r.signatures.length} new signature(s) against the baseline:',
      );
      for (final s in r.signatures) {
        sb.writeln('- ${s['file']} [${s['code']}] ${s['message']}');
      }
      var tail = r.tail.trim();
      if (tail.length > tailCapChars) tail = tail.substring(tail.length - tailCapChars);
      if (tail.isNotEmpty) {
        sb
          ..writeln('Output tail:')
          ..writeln(tail);
      }
      sb.writeln();
    }
    return sb.toString();
  }

  ({List<SourceFile> files, String surface, String explanation}) _slice(
    WpSnapshot snap,
    List<_RedGate> reds,
    int budget,
  ) {
    final byPath = <String, SourceFile>{for (final f in snap.files) normalizeRelPath(f.path): f};
    final seeds = <String>{};
    final tests = <String>{};
    for (final r in reds) {
      for (final s in r.signatures) {
        final p = normalizeRelPath('${s['file'] ?? ''}');
        final file = byPath[p];
        if (file == null) continue;
        seeds.add(p);
        if ('${s['tool']}' == 'test' || RedFirst.isTestFile(file.relPath)) tests.add(p);
      }
    }
    final resolver = ImportResolver(snap.files, map: snap.map, packageToProject: snap.packages);
    final closure = <String>{
      ...resolver.closure(tests, depth: 2),
      ...resolver.closure(seeds.difference(tests), depth: 1),
    }..removeAll(seeds);
    final chosen = seeds.toList()..sort();
    var used = chosen.fold<int>(0, (s, p) => s + ContextSelector.estimateFileTokens(byPath[p]!));
    final dropped = <String>[];
    for (final p in closure.toList()..sort()) {
      final t = ContextSelector.estimateFileTokens(byPath[p]!);
      if (used + t > budget) {
        dropped.add(p);
        continue;
      }
      chosen.add(p);
      used += t;
    }
    final files = [for (final p in chosen) byPath[p]!];
    final surface = snap.map.render(excludePaths: chosen.toSet());
    final sb = StringBuffer()
      ..writeln(
        'Attached in full: ${seeds.length} file(s) named by the red signatures, ${chosen.length - seeds.length} '
        "from the failing tests' import closure (depth 2; depth 1 for other files) - ~$used tokens.",
      );
    for (final p in chosen) {
      sb.writeln('- $p');
    }
    if (dropped.isNotEmpty) sb.writeln('Dropped (over budget, surface only): ${dropped.join(', ')}');
    return (files: files, surface: surface, explanation: sb.toString().trim());
  }

  Future<Map<String, String>> _diffs(StepContext ctx, List<String> projects) async {
    final out = <String, String>{};
    final sandbox = ctx.services.maybe<WorkspaceSandbox>();
    for (final p in projects) {
      try {
        final override = diffOf;
        if (override != null) {
          var d = await override(p);
          if (d.length > diffCapChars) d = '${d.substring(0, diffCapChars)}\n[... diff truncated ...]';
          out[p] = d;
        } else if (sandbox != null && sandbox.isPrepared) {
          out[p] = await sandbox.diff(p, maxChars: diffCapChars);
        } else {
          out[p] = '(no diff available - workspace sandbox not prepared)';
        }
      } catch (error) {
        out[p] = '(diff failed: $error)';
      }
    }
    return out;
  }

  Future<List<GateReport>> _reevaluate(
    StepContext ctx,
    GateRunner gates,
    List<_RedGate> reds,
    int cycle,
  ) async {
    final out = <GateReport>[];
    for (final r in reds) {
      ctx.cancel.throwIfCancelled();
      out.add(await gates.evaluate(r.project, r.level, label: 'triage cycle $cycle'));
    }
    _mergeFinalGates(ctx, out);
    return out;
  }

  void _mergeFinalGates(StepContext ctx, List<GateReport> reports) {
    final list = <Object?>[..._list(ctx.blackboard['finalGates'])];
    for (final r in reports) {
      final json = r.toJson(includeTail: false);
      final idx = list.indexWhere((g) => g is Map && g['project'] == r.project && g['level'] == r.level);
      if (idx >= 0) {
        list[idx] = json;
      } else {
        list.add(json);
      }
    }
    ctx.blackboard['finalGates'] = list;
    ctx.blackboard['finalGatesRed'] = list.any((g) => g is Map && g['status'] == GateStatus.red.name);
    ctx.folder.writeArtifacts(ctx.blackboard);
  }

  void _markResolved(StepContext ctx) {
    var changed = 0;
    for (final r in List.of(ctx.state.stepResults)) {
      if (r.status != StepStatus.red.name || (r.type != 'gate' && r.type != 'implement')) continue;
      ctx.state.putStepResult(
        StepResult(
          index: r.index,
          type: r.type,
          status: StepStatus.succeeded.name,
          startedAt: r.startedAt,
          finishedAt: r.finishedAt,
          note: 'resolved by triage: ${r.note}',
        ),
      );
      changed++;
    }
    if (changed == 0) return;
    ctx.persistState();
    ctx.emit(RunEventType.info, {
      'message':
          'triage: the re-evaluated gates are green - $changed earlier red step result(s) marked resolved',
    });
  }

  Future<WpResult?> _fix(
    StepContext ctx,
    WpExecutor executor,
    TriageFinding f,
    int index,
    String? hint,
  ) async {
    final files = <String>{
      for (final p in f.fixFiles)
        if (normalizeRelPath(p).isNotEmpty) normalizeRelPath(p),
    }.toList();
    if (files.isEmpty) {
      ctx.emit(RunEventType.warning, {
        'message': 'triage: the fix for "${_short(f.rootCause)}" names no fixFiles - not executed',
      });
      return null;
    }
    final details = StringBuffer()
      ..writeln('Triage root cause (${f.classification}): ${f.rootCause}')
      ..writeln()
      ..writeln('Evidence: ${f.evidence.join(', ')}')
      ..writeln()
      ..writeln('Proposal:')
      ..writeln(f.proposal.isEmpty ? '(none - fix the root cause above and nothing else)' : f.proposal)
      ..writeln()
      ..writeln('Change only what removes this root cause; keep everything else intact.');
    final wp = PlanWorkPackage(
      index: index,
      title: 'Fix: ${_short(f.rootCause)}',
      goal: 'Remove the root cause of the red gate: ${f.rootCause}',
      deliverable: 'The red gate signatures named in the evidence are gone; nothing else changes.',
      files: files,
      details: details.toString().trim(),
    );
    return executor.execute(wp, fixHint: hint, perWpGates: const [], fixAttempts: 0, role: fixRole);
  }

  static Map<String, Object?> _action(
    int cycle,
    TriageFinding f,
    String action, {
    WpResult? wp,
    String? answer,
  }) => {
    'cycle': cycle,
    'rootCause': f.rootCause,
    'classification': f.classification,
    'escalationClass': f.escalationClass,
    'action': action,
    if (wp != null) 'wp': wp.index,
    if (wp != null) 'wpRed': wp.red,
    'answer': ?answer,
  };

  static bool _saysFix(EscalationAnswer answer, List<EscalationOption> options) {
    final id = (answer.optionId ?? '').trim().toLowerCase();
    if (id.isEmpty) return answer.text.trim().toLowerCase().startsWith('fix');
    if (id.startsWith('fix')) return true;
    for (final o in options) {
      if (o.id.toLowerCase() == id) return o.label.trim().toLowerCase().startsWith('fix');
    }
    return false;
  }

  static String _hint(EscalationAnswer answer, List<EscalationOption> options) {
    if (answer.text.trim().isNotEmpty) return answer.text.trim();
    for (final o in options) {
      if (o.id == answer.optionId) {
        return 'Chosen option: ${o.label}${o.consequence.isEmpty ? '' : ' - ${o.consequence}'}';
      }
    }
    return 'Fix as proposed.';
  }

  static String _findingContext(TriageFinding f) {
    final sb = StringBuffer()
      ..writeln('Root cause: ${f.rootCause}')
      ..writeln('Classification: ${f.classification}')
      ..writeln('Escalation class: ${f.escalationClass.isEmpty ? '(none)' : f.escalationClass}')
      ..writeln()
      ..writeln('Evidence (validated citations):');
    for (final e in f.evidence) {
      sb.writeln('- $e');
    }
    sb
      ..writeln()
      ..writeln('Proposal:')
      ..writeln(f.proposal.isEmpty ? '(none)' : f.proposal)
      ..writeln()
      ..writeln('Fix files: ${f.fixFiles.isEmpty ? '(none)' : f.fixFiles.join(', ')}');
    return sb.toString();
  }

  Escalation _decisionEscalation(TriageFinding f, List<EscalationOption> options) => Escalation(
    escalationClass: kEscalationClasses.contains(f.escalationClass)
        ? f.escalationClass
        : EscalationClass.other,
    question: 'Triage found a ${f.classification} root cause Gantry may not decide alone: ${f.rootCause}',
    context: _findingContext(f),
    options: options,
    recommendation: f.recommendation,
    signature: 'triage:${f.classification}:${f.rootCause}',
  );

  Escalation _flakyEscalation(TriageFinding f, List<EscalationOption> options) => Escalation(
    escalationClass: EscalationClass.other,
    question:
        'Triage classified "${f.rootCause}" as flaky, but the gate is still red after one identical re-run.',
    context: _findingContext(f),
    options: options,
    recommendation: f.recommendation,
    signature: 'triage:flaky:${f.rootCause}',
  );

  Escalation _envEscalation(TriageFinding f) => Escalation(
    escalationClass: EscalationClass.envFailure,
    question:
        'Triage says the red gate is an environment failure: ${f.rootCause}. Fix the environment and retry, or stop?',
    context: _findingContext(f),
    options: const [
      EscalationOption(
        id: 'retry',
        label: 'Retry',
        consequence: 'triage continues and re-evaluates the gates',
      ),
      EscalationOption(id: 'stop', label: 'Stop', consequence: 'triage ends red'),
    ],
    recommendation: 'retry',
    signature: 'triage:env:${f.rootCause}',
  );
}
