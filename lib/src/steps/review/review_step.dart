import '../../config/plan_config.dart';
import '../../config/run_config.dart';
import '../../config/validation.dart';
import '../../context/context_selector.dart';
import '../../engine/cancel_token.dart';
import '../../engine/step_context.dart';
import '../../events/run_event.dart';
import '../../gates/seam_check.dart';
import '../../sandbox/workspace_sandbox.dart';
import '../implement/implement_parts.dart' show DecisionCoverage;
import '../implement/implement_step.dart';
import '../implement/wp_executor.dart';
import '../investigate/investigate_step.dart';
import 'citation_validator.dart';
import 'review_parts.dart';

List<Object?> _list(Object? raw) => raw is List ? raw : const <Object?>[];

/// The `review` step (mode map_reduce): one mapper per touched project with
/// that project in full, citations validated by the tool, a reducer that
/// sees mapper outputs + seams + final gates (no code) and builds the
/// decision coverage table, and the honest oracle: the tool verdict fails
/// on a red final gate, the failOn severities and coverage gaps; follow-ups
/// only for blockers/majors/coverage gaps. Writes review.json/review.md.
class ReviewStep implements RunStep {
  /// Creates the step; [diffOf] overrides the sandbox diff (tests).
  ReviewStep(this.spec, {this.diffOf});

  /// Blackboard key of the review record.
  static const String reviewKey = 'review';

  /// Diff cap per project.
  static const int diffCapChars = 60000;

  /// First index of follow-up work packages executed by autoFix.
  static const int followUpIndexBase = 200;

  /// The step settings.
  final ReviewSpec spec;

  /// Project -> diff override.
  final Future<String> Function(String project)? diffOf;

  @override
  String get type => 'review';

  @override
  Future<StepOutcome> run(StepContext ctx) async {
    final executor = ctx.services.maybe<WpExecutor>();
    if (executor == null) return const StepOutcome.failed('no wp executor registered');
    executor.attach(ctx);
    if (!executor.canResolveRoots) return const StepOutcome.failed('workspace sandbox is not prepared');
    final touched = await _touched(ctx);
    if (touched.isEmpty) return const StepOutcome.skipped('nothing changed - nothing to review');

    final finalGates = [
      for (final g in _list(ctx.blackboard['finalGates']))
        if (g is Map) g,
    ];
    final gatesRed = ctx.blackboard['finalGatesRed'] == true;
    final plan = _plan(ctx);
    final overview = ReviewMapPart.planOverview(plan);
    final dossier = WpExecutor.dossierSummary(ctx.blackboard);
    final decisions = ctx.decisions;
    final coverDecisions = DecisionCoverage.requiredDecisions([...?plan?.decisions, ...decisions]);
    final budget = ctx.bundle.run.stepsOf<ImplementSpec>().firstOrNull?.contextBudgetTokens ??
        ContextSelector.kDefaultBudgetTokens;
    final snap = executor.snapshot();
    final attachedAll = <String, int>{};

    final maps = <ReviewMapOutput>[];
    for (final p in touched) {
      ctx.cancel.throwIfCancelled();
      final selection = ContextSelector.forProject(snap.files, snap.map, p, budgetTokens: budget);
      final input = ReviewMapPart.buildInput(
        intent: ctx.bundle.run.intent,
        project: p,
        planOverview: overview,
        diff: await _diff(ctx, p),
        gateLines: _gateLines(finalGates, project: p),
        contextExplanation: selection.explanation,
        dossierSummary: dossier,
        decisions: decisions,
        coverDecisions: coverDecisions,
      );
      ReviewMapOutput out;
      try {
        final result = await ctx.stageRunner('review').execute(
          stage: 'review_map',
          part: const ReviewMapPart(),
          input: input,
          files: selection.attachments,
          contextSections: selection.contextSections,
          tags: {'project': p},
        );
        out = ReviewMapOutput.parse(result.json, project: p);
      } on RunCancelled {
        rethrow;
      } catch (error) {
        if (ctx.cancel.isCancelled) rethrow;
        return StepOutcome.failed('review mapper for $p failed: $error');
      }
      final counts = CitationValidator.lineCounts(selection.fullFiles);
      attachedAll.addAll(counts);
      final checked = CitationValidator.validate<ReviewFinding>(out.findings, counts, (f) => f.citation);
      final contributions = ReviewDecisionContribution.validate(out.contributions, counts);
      CitationValidator.record(ctx, source: 'review', rejected: [
        for (final r in checked.rejected)
          {'text': r.item.text, 'citation': r.citation, 'reason': r.reason, 'project': p, 'severity': r.item.severity},
        for (final r in contributions.rejected) {...r, 'project': p},
      ]);
      maps.add(
        out.withFindings(checked.kept, rejectedCount: checked.rejected.length).withContributions(contributions.kept),
      );
    }

    final kept = [for (final m in maps) ...m.findings];
    final blockerOrMajor = kept.where((f) => f.isFollowUpWorthy).length;
    ReviewReduceOutput reduced;
    try {
      final result = await ctx.stageRunner('review').execute(
        stage: 'review_reduce',
        part: const ReviewReducePart(),
        input: ReviewReducePart.buildInput(
          intent: ctx.bundle.run.intent,
          maps: maps,
          seams: _seams(ctx),
          finalGates: _gateLines(finalGates),
          finalGatesRed: gatesRed,
          planOverview: overview,
          decisions: decisions,
          coverDecisions: coverDecisions,
        ),
        tags: const {'mode': 'reduce'},
      );
      reduced = ReviewReduceOutput.parse(result.json);
    } on RunCancelled {
      rethrow;
    } catch (error) {
      if (ctx.cancel.isCancelled) rethrow;
      return StepOutcome.failed('review reducer failed: $error');
    }
    if (coverDecisions.isNotEmpty) {
      final evidence = ReviewCoverageRow.validateEvidence(reduced.coverage, attachedAll);
      CitationValidator.record(ctx, source: 'review_coverage', rejected: evidence.rejected);
      reduced = reduced.withCoverage(evidence.rows);
    }
    final review = reduced.enforce(
      finalGatesRed: gatesRed,
      findings: kept,
      failOn: spec.failOn,
      decisions: coverDecisions,
    );
    for (final note in review.toolNotes) {
      ctx.emit(RunEventType.info, {'message': 'review: $note'});
    }

    for (final f in kept) {
      if (f.isFollowUpWorthy) {
        recordFinding(
          ctx,
          GateFinding(source: 'review', severity: f.severity, text: '${f.project}: ${f.text}', paths: [f.citation]),
        );
      } else {
        ctx.emit(RunEventType.info, {
          'message': 'review minor (logged only): ${f.text}',
          'project': f.project,
          'citation': f.citation,
        });
      }
    }
    for (final s in review.seamConflicts) {
      recordFinding(ctx, GateFinding(source: 'review', severity: 'major', text: 'seam conflict: $s'));
    }
    for (final r in review.coverage) {
      if (r.isCovered) continue;
      recordFinding(
        ctx,
        GateFinding(
          source: 'review',
          severity: 'major',
          text: 'decision ${r.decisionId} ${r.status}${r.note.isEmpty ? '' : ': ${r.note}'}',
          paths: r.evidence,
        ),
      );
    }
    ctx.blackboard[InvestigateStep.proposalsKey] = InvestigateStep.mergeProposals(
      ctx.blackboard[InvestigateStep.proposalsKey],
      [
        for (final l in review.lessonCandidates) {'source': 'review', 'kind': 'lesson', 'text': l},
      ],
    );

    final fixes = <Map<String, Object?>>[];
    if (spec.autoFix && review.followUps.isNotEmpty) {
      final perWp = ctx.bundle.run.stepsOf<ImplementSpec>().firstOrNull?.perWpGates ?? const <String>[];
      for (var i = 0; i < review.followUps.length; i++) {
        ctx.cancel.throwIfCancelled();
        final wp = review.followUps[i].withIndex(followUpIndexBase + i + 1);
        final r = await executor.execute(wp, perWpGates: perWp, fixAttempts: 1);
        fixes.add({'wp': r.index, 'title': r.title, 'red': r.red, 'stopReason': r.stopReason});
      }
    }

    final gaps = review.coverage.where((r) => !r.isCovered).length;
    final json = <String, Object?>{
      'passed': review.passed,
      'reducerPassed': review.reducerPassed,
      'finalGatesRed': gatesRed,
      'failOn': spec.failOn,
      'verdictReasons': review.verdictReasons,
      'verdict': review.verdict,
      'toolNotes': review.toolNotes,
      'seamConflicts': review.seamConflicts,
      'coverage': [for (final r in review.coverage) r.toJson()],
      'followUpWorkPackages': [for (final wp in review.followUps) ReviewReduceOutput.followUpJson(wp)],
      'droppedFollowUps': review.droppedFollowUps,
      'manualTasksToVerify': review.manualTasksToVerify,
      'lessonCandidates': review.lessonCandidates,
      'mappers': [for (final m in maps) m.toJson()],
      'autoFix': fixes,
    };
    ctx.folder.writeJson('review.json', json);
    ctx.folder.writeText('review.md', _markdown(ctx, review, maps, gatesRed, fixes, coverDecisions, spec.failOn));

    final record = <String, Object?>{
      'passed': review.passed,
      'file': 'review.md',
      'followUps': review.followUps.length,
      'seamConflicts': review.seamConflicts.length,
      'findings': kept.length,
      'autoFixed': fixes.length,
      'coverage': {
        'decisions': review.coverage.length,
        'uncovered': review.coverage.where((r) => r.isUncovered).length,
        'partial': review.coverage.where((r) => r.isPartial).length,
      },
    };
    ctx.blackboard[reviewKey] = record;
    ctx.folder.writeArtifacts(ctx.blackboard);
    final note =
        '${review.passed ? 'PASSED' : 'NOT PASSED'}: ${maps.length} mapper(s), $blockerOrMajor blocker/major, '
        '${kept.length - blockerOrMajor} minor, ${review.followUps.length} follow-up(s)'
        '${review.coverage.isEmpty ? '' : ', ${review.coverage.length - gaps}/${review.coverage.length} decision(s) covered'}'
        '${fixes.isEmpty ? '' : ', ${fixes.length} auto-fixed (re-run review to verify)'}';
    if (review.passed) return StepOutcome.succeeded(note: note, artifacts: {reviewKey: record});
    return StepOutcome.red(note, artifacts: {reviewKey: record});
  }

  Future<List<String>> _touched(StepContext ctx) async {
    final listed = [
      for (final p in _list(ctx.blackboard['touchedProjects']))
        if (ctx.bundle.workspace.project('$p') != null) '$p',
    ];
    if (listed.isNotEmpty) return listed;
    final sandbox = ctx.services.maybe<WorkspaceSandbox>();
    if (sandbox == null || !sandbox.isPrepared) return const <String>[];
    final out = <String>[];
    for (final p in sandbox.projects) {
      if ((await sandbox.changedFiles(p)).isNotEmpty) out.add(p);
    }
    return out;
  }

  Future<String> _diff(StepContext ctx, String project) async {
    try {
      final override = diffOf;
      if (override != null) {
        final d = await override(project);
        return d.length > diffCapChars ? '${d.substring(0, diffCapChars)}\n[... diff truncated ...]' : d;
      }
      final sandbox = ctx.services.maybe<WorkspaceSandbox>();
      if (sandbox == null || !sandbox.isPrepared) return '(no diff available - workspace sandbox not prepared)';
      return await sandbox.diff(project, maxChars: diffCapChars);
    } catch (error) {
      return '(diff failed: $error)';
    }
  }

  static PlanConfig? _plan(StepContext ctx) {
    final bundled = ctx.bundle.plan;
    if (bundled != null) return bundled;
    final derived = ctx.blackboard[ImplementStep.derivedPlanKey];
    if (derived is! Map) return null;
    return PlanConfig.fromMap(Map<String, dynamic>.from(derived), 'derived.plan.json', <ValidationIssue>[]);
  }

  static String _gateLines(List<Map<dynamic, dynamic>> gates, {String? project}) {
    final sb = StringBuffer();
    for (final g in gates) {
      if (project != null && g['project'] != project) continue;
      final sigs = _list(g['newSignatures']);
      sb.writeln(
        '- ${g['project']}/${g['level']}: ${g['status']} (${sigs.length} new, baseline ${g['baselineStatus']} '
        'with ${g['baselineCount']}, ${g['persistingCount']} persisting)',
      );
      for (final s in sigs) {
        if (s is Map) sb.writeln('  - ${s['file']} [${s['code']}] ${s['message']}');
      }
    }
    return sb.toString();
  }

  static String _seams(StepContext ctx) {
    final ws = ctx.bundle.workspace;
    final sb = StringBuffer();
    for (final s in ws.seams) {
      sb.writeln('- seam ${s.keyPath}: ${s.paths.join(' <-> ')}');
    }
    for (final e in ws.edges) {
      sb.writeln('- edge: ${e.from} depends on ${e.to} (${e.kind})${e.files.isEmpty ? '' : ' via ${e.files.join(', ')}'}');
    }
    return sb.toString();
  }

  static String _markdown(
    StepContext ctx,
    ReviewReduceOutput review,
    List<ReviewMapOutput> maps,
    bool gatesRed,
    List<Map<String, Object?>> fixes,
    List<RunDecision> coverDecisions,
    List<String> failOn,
  ) {
    final sb = StringBuffer()
      ..writeln('# Review — ${ctx.folder.runId}')
      ..writeln()
      ..writeln('- Result: ${review.passed ? 'PASSED' : 'NOT PASSED'}')
      ..writeln('- Final gates: ${gatesRed ? 'red' : 'no red gate'}')
      ..writeln('- Fails on: ${failOn.isEmpty ? '(no severity)' : failOn.join(', ')}; uncovered decisions always, partial ones count as major')
      ..writeln('- Mappers: ${maps.map((m) => m.project).join(', ')}');
    if (review.verdictReasons.isNotEmpty) {
      sb
        ..writeln()
        ..writeln('## Why not passed');
      for (final r in review.verdictReasons) {
        sb.writeln('- $r');
      }
    }
    if (review.toolNotes.isNotEmpty) {
      sb
        ..writeln()
        ..writeln('## Tool enforcement');
      for (final n in review.toolNotes) {
        sb.writeln('- $n');
      }
    }
    sb
      ..writeln()
      ..writeln('## Decision coverage')
      ..writeln();
    if (coverDecisions.isEmpty) {
      sb.writeln('no binding decisions - no coverage table');
    } else {
      sb.write(ReviewCoverageRow.toMarkdown(review.coverage, coverDecisions));
    }
    sb
      ..writeln()
      ..writeln('## Verdict (reducer)')
      ..writeln()
      ..writeln(review.verdict.isEmpty ? '(none)' : review.verdict)
      ..writeln()
      ..writeln('## Seam conflicts');
    if (review.seamConflicts.isEmpty) sb.writeln('none');
    for (final s in review.seamConflicts) {
      sb.writeln('- $s');
    }
    sb
      ..writeln()
      ..writeln('## Findings by project');
    for (final m in maps) {
      sb
        ..writeln()
        ..writeln('### ${m.project}')
        ..writeln(m.summary.isEmpty ? '' : m.summary);
      if (m.findings.isEmpty) sb.writeln('- none');
      for (final f in m.findings) {
        sb.writeln(f.toPromptLine());
      }
      if (m.rejectedCount > 0) {
        sb.writeln('- ${m.rejectedCount} finding(s) rejected for invalid citations (never acted on; see REPORT appendix)');
      }
      if (m.contributions.isNotEmpty) {
        sb.writeln('Decision contributions:');
        for (final c in m.contributions) {
          sb.writeln(c.toPromptLine());
        }
      }
    }
    sb
      ..writeln()
      ..writeln('## Follow-up work packages');
    if (review.followUps.isEmpty) sb.writeln('none');
    for (final wp in review.followUps) {
      sb.writeln('- ${wp.title}${wp.files.isEmpty ? '' : ' (files: ${wp.files.join(', ')})'}');
    }
    if (fixes.isNotEmpty) {
      sb
        ..writeln()
        ..writeln('## Auto-fix');
      for (final f in fixes) {
        sb.writeln('- WP ${f['wp']} ${f['title']}: ${f['red'] == true ? 'RED' : 'green'}');
      }
    }
    sb
      ..writeln()
      ..writeln('## Manual tasks to verify');
    if (review.manualTasksToVerify.isEmpty) sb.writeln('none');
    for (final t in review.manualTasksToVerify) {
      sb.writeln('- $t');
    }
    sb
      ..writeln()
      ..writeln('## Lesson candidates');
    if (review.lessonCandidates.isEmpty) sb.writeln('none');
    for (final l in review.lessonCandidates) {
      sb.writeln('- $l');
    }
    return sb.toString();
  }
}
