import '../../config/plan_config.dart';
import '../../config/run_config.dart';
import '../../config/validation.dart';
import '../../engine/cancel_token.dart';
import '../../engine/escalation.dart';
import '../../engine/step_context.dart';
import '../../events/run_event.dart';
import 'implement_parts.dart';
import 'manual_tasks.dart';
import 'wp_executor.dart';

enum _PlanSource { bundled, stored, derived }

/// The `implement` step: checks that every binding decision is covered by a
/// work package, then executes the plan's work packages in order (or
/// derives them first) through the WpExecutor; red when any WP ends red.
class ImplementStep implements RunStep {
  /// Creates the step for [spec].
  ImplementStep(this.spec);

  /// Blackboard key of a derived plan (reused on resume).
  static const String derivedPlanKey = 'derivedPlan';

  /// Blackboard key of the decision coverage table.
  static const String decisionCoverageKey = 'decisionCoverage';

  /// The step settings.
  final ImplementSpec spec;

  @override
  String get type => 'implement';

  @override
  Future<StepOutcome> run(StepContext ctx) async {
    final executor = ctx.services.maybe<WpExecutor>() ?? WpExecutor();
    executor.attach(ctx);
    if (!executor.canResolveRoots) return const StepOutcome.failed('workspace sandbox is not prepared');

    PlanConfig plan;
    _PlanSource source;
    DecisionCoverage coverage;
    try {
      final loaded = await _plan(ctx, executor);
      plan = loaded.plan;
      source = loaded.source;
      coverage = DecisionCoverage.compute(plan, _required(ctx, plan));
      if (!coverage.complete && source == _PlanSource.derived) {
        ctx.emit(RunEventType.warning, {
          'message':
              'derived plan leaves ${coverage.uncovered.length} decision(s) uncovered '
              '(${coverage.uncovered.map((d) => d.id).join(', ')}) - deriving once more',
          'uncovered': [for (final d in coverage.uncovered) d.id],
        });
        plan = await _derive(ctx, executor, uncovered: coverage.uncovered);
        coverage = DecisionCoverage.compute(plan, _required(ctx, plan));
      }
    } on RunCancelled {
      rethrow;
    } catch (error) {
      return StepOutcome.failed('could not derive work packages: $error');
    }
    if (plan.workPackages.isEmpty) return const StepOutcome.failed('no work packages to implement');

    _recordCoverage(ctx, coverage);
    if (!coverage.complete) {
      final ids = [for (final d in coverage.uncovered) d.id];
      if (!await _askCoverage(ctx, coverage, source)) {
        return StepOutcome.failed(
          'decision coverage: ${ids.join(', ')} covered by no work package - a human chose abort',
          artifacts: {decisionCoverageKey: coverage.toJson()},
        );
      }
      ctx.emit(RunEventType.info, {
        'message': 'decision coverage: a human chose to proceed without ${ids.join(', ')}',
        'uncovered': ids,
      });
    }
    ManualTasks.addToBlackboard(ctx.blackboard, ManualTasks.fromPlan(plan));

    final done = executor.doneIndexes();
    final results = <WpResult>[];
    final skippedDone = <int>[];
    for (final wp in plan.workPackages) {
      ctx.cancel.throwIfCancelled();
      if (done.contains(wp.index)) {
        skippedDone.add(wp.index);
        ctx.emit(RunEventType.info, {'message': 'WP ${wp.index} already done (resume) - skipped', 'wp': wp.index});
        continue;
      }
      results.add(await executor.execute(
        wp,
        perWpGates: spec.perWpGates,
        fixAttempts: spec.fixAttempts,
        plan: plan,
        contextBudgetTokens: spec.contextBudgetTokens,
      ));
    }

    final red = results.where((r) => r.red).toList();
    final note =
        '${results.length} WP(s) executed, ${red.length} red'
        '${skippedDone.isEmpty ? '' : ', ${skippedDone.length} already done'}';
    final artifacts = <String, Object?>{
      'implementedWps': [for (final r in results) r.index],
      if (coverage.decisions.isNotEmpty) decisionCoverageKey: coverage.toJson(),
    };
    if (red.isNotEmpty) {
      return StepOutcome.red(
        '$note: ${red.map((r) => 'WP ${r.index}${r.stopReason == null ? '' : ' (${r.stopReason})'}').join(', ')}',
        artifacts: artifacts,
      );
    }
    return StepOutcome.succeeded(note: note, artifacts: artifacts);
  }

  static List<RunDecision> _required(StepContext ctx, PlanConfig plan) =>
      DecisionCoverage.requiredDecisions([...plan.decisions, ...?ctx.bundle.plan?.decisions, ...ctx.decisions]);

  void _recordCoverage(StepContext ctx, DecisionCoverage coverage) {
    if (coverage.decisions.isEmpty) return;
    ctx.blackboard[decisionCoverageKey] = coverage.toJson();
    ctx.folder.writeArtifacts(ctx.blackboard);
    final uncovered = coverage.uncovered;
    final total = coverage.decisions.length;
    ctx.emit(uncovered.isEmpty ? RunEventType.info : RunEventType.warning, {
      'message': uncovered.isEmpty
          ? 'decision coverage: all $total decision(s) covered'
          : 'decision coverage: ${uncovered.length} of $total decision(s) uncovered: '
                '${uncovered.map((d) => d.id).join(', ')}',
      'coverage': coverage.toJson(),
    });
  }

  Future<bool> _askCoverage(StepContext ctx, DecisionCoverage coverage, _PlanSource source) async {
    final ids = [for (final d in coverage.uncovered) d.id];
    final where = switch (source) {
      _PlanSource.bundled => 'the plan file',
      _PlanSource.derived => 'the derived plan (after one re-derive)',
      _PlanSource.stored => 'the derived plan',
    };
    final context = StringBuffer()
      ..writeln('Decision coverage of $where:')
      ..writeln()
      ..write(coverage.toMarkdown())
      ..writeln()
      ..writeln('Proceed: the work packages run without the uncovered decisions (they stay listed in the report).')
      ..writeln('Abort: the implement step fails; fix the plan (per-WP `covers`) and re-run.');
    final answer = await ctx.escalate(
      Escalation(
        escalationClass: EscalationClass.other,
        question:
            '${ids.length} binding decision(s) are covered by no work package of $where: ${ids.join(', ')}. '
            'Proceed without them or abort?',
        context: context.toString(),
        options: const [
          EscalationOption(id: 'proceed', label: 'Proceed', consequence: 'the work packages run; the decisions stay uncovered'),
          EscalationOption(id: 'abort', label: 'Abort', consequence: 'the implement step fails'),
        ],
        recommendation: 'abort',
        signature: 'decision_coverage:${source == _PlanSource.bundled ? 'plan' : 'derive'}:${ids.join(',')}',
      ),
    );
    return (answer.optionId ?? answer.text).trim().toLowerCase() == 'proceed';
  }

  Future<({PlanConfig plan, _PlanSource source})> _plan(StepContext ctx, WpExecutor executor) async {
    final bundled = ctx.bundle.plan;
    if (spec.mode == 'plan' && bundled != null) return (plan: bundled, source: _PlanSource.bundled);
    final stored = ctx.blackboard[derivedPlanKey];
    if (stored is Map) {
      final plan = PlanConfig.fromMap(
        Map<String, dynamic>.from(stored),
        '${ctx.folder.path}/derived.plan.json',
        <ValidationIssue>[],
      );
      return (plan: plan, source: _PlanSource.stored);
    }
    return (plan: await _derive(ctx, executor), source: _PlanSource.derived);
  }

  Future<PlanConfig> _derive(
    StepContext ctx,
    WpExecutor executor, {
    List<RunDecision> uncovered = const [],
  }) async {
    final derivedPath = '${ctx.folder.path}/derived.plan.json';
    final run = ctx.bundle.run;
    final snap = executor.snapshot();
    final surface = snap.map.render();
    final input = DerivePart.buildInput(
      intent: run.intent,
      writePolicy: ImplementPart.writePolicySection(ctx.bundle.workspace, ctx.bundle.stacks),
      dossierSummary: WpExecutor.dossierSummary(ctx.blackboard),
      knowledge: executor.knowledgeMarkdown(),
      decisions: ctx.decisions,
      uncovered: uncovered,
    );
    final result = await ctx.stageRunner('implement').execute(
      stage: 'derive',
      part: const DerivePart(),
      input: input,
      contextSections: [if (surface.trim().isNotEmpty) surface],
      tags: {'mode': 'derive', if (uncovered.isNotEmpty) 'rederive': true},
    );
    final derived = DerivePart.parse(result.json, name: '${run.name} (derived)', goal: run.intent, file: derivedPath);
    ctx.folder.writeJson('derived.plan.json', derived.raw);
    ctx.blackboard[derivedPlanKey] = derived.raw;
    ctx.folder.writeArtifacts(ctx.blackboard);
    for (final issue in derived.issues) {
      ctx.emit(RunEventType.warning, {'message': 'derived plan: $issue'});
    }
    ctx.emit(RunEventType.info, {
      'message':
          'derived ${derived.plan.workPackages.length} work package(s): '
          '${derived.plan.workPackages.map((w) => 'WP ${w.index} ${w.title}').join('; ')}',
      'file': 'derived.plan.json',
      'workPackages': [
        for (final w in derived.plan.workPackages)
          {'index': w.index, 'title': w.title, 'files': w.files, 'covers': w.covers},
      ],
    });
    return derived.plan;
  }
}
