import '../../config/model_profile.dart';
import '../../config/plan_config.dart';
import '../../config/run_config.dart';
import '../../config/validation.dart';
import '../../context/output_estimate.dart';
import '../../context/surface_map.dart' show SourceFile;
import '../../engine/cancel_token.dart';
import '../../engine/escalation.dart';
import '../../engine/step_context.dart';
import '../../events/run_event.dart';
import 'implement_parts.dart';
import 'manual_tasks.dart';
import 'wp_executor.dart';

enum _PlanSource { bundled, stored, derived }

typedef _Oversized = ({PlanWorkPackage wp, SplitProposal split});

/// The `implement` step: derives work packages in two phases when there is no
/// plan (a skeleton call, then one details call per WP), checks that every WP
/// fits the implement output budget and that every binding decision is
/// covered, then executes the work packages in order through the WpExecutor;
/// red when any WP ends red.
class ImplementStep implements RunStep {
  /// Creates the step for [spec].
  ImplementStep(this.spec);

  /// Blackboard key of a derived plan (reused on resume).
  static const String derivedPlanKey = 'derivedPlan';

  /// Blackboard key of the decision coverage table.
  static const String decisionCoverageKey = 'decisionCoverage';

  /// Run folder file of the latest derive skeleton.
  static const String skeletonFile = 'derived.skeleton.json';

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
    DerivedPlan? skeleton;
    WpSnapshot? snap;
    try {
      final loaded = _loaded(ctx);
      if (loaded != null) {
        plan = loaded.plan;
        source = loaded.source;
      } else {
        source = _PlanSource.derived;
        final current = snap = executor.snapshot();
        skeleton = await _skeleton(ctx, executor, current);
        plan = skeleton.plan;
      }
      coverage = DecisionCoverage.compute(plan, _required(ctx, plan));
      if (!coverage.complete && source == _PlanSource.derived) {
        ctx.emit(RunEventType.warning, {
          'message':
              'derived plan leaves ${coverage.uncovered.length} decision(s) uncovered '
              '(${coverage.uncovered.map((d) => d.id).join(', ')}) - deriving once more',
          'uncovered': [for (final d in coverage.uncovered) d.id],
        });
        final current = snap ??= executor.snapshot();
        skeleton = await _skeleton(ctx, executor, current, uncovered: coverage.uncovered);
        plan = skeleton.plan;
        coverage = DecisionCoverage.compute(plan, _required(ctx, plan));
      }
      if (source != _PlanSource.stored && plan.workPackages.isNotEmpty) {
        final current = snap ??= executor.snapshot();
        final budget = WpExecutor.outputBudgetOf(ctx);
        var over = _oversized(plan, current.files, budget);
        if (over.isNotEmpty && source == _PlanSource.derived) {
          ctx.emit(RunEventType.warning, {
            'message':
                'derived skeleton: ${over.map((o) => 'WP ${o.wp.index} ~${o.split.estimate.tokens}').join(', ')} '
                'over the implement output budget ($budget tokens) - re-skeleton once with a split proposal',
            'budget': budget,
            'oversized': [for (final o in over) o.wp.index],
          });
          skeleton = await _skeleton(
            ctx,
            executor,
            current,
            uncovered: coverage.uncovered,
            splitNote: _splitNote(over, budget),
          );
          plan = skeleton.plan;
          coverage = DecisionCoverage.compute(plan, _required(ctx, plan));
          over = _oversized(plan, current.files, budget);
        }
        _recordFit(ctx, plan, over, budget);
        if (over.isNotEmpty && !await _askFit(ctx, over, budget, source)) {
          return StepOutcome.failed(
            'output fit: ${over.map((o) => 'WP ${o.wp.index}').join(', ')} exceed(s) the implement output budget '
            '($budget tokens) - a human chose abort',
          );
        }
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

    final s = skeleton;
    if (source == _PlanSource.derived && s != null) {
      try {
        plan = await _details(ctx, executor, snap ?? executor.snapshot(), s);
      } on RunCancelled {
        rethrow;
      } catch (error) {
        return StepOutcome.failed(
          'could not detail the derived work packages: $error',
          artifacts: {if (coverage.decisions.isNotEmpty) decisionCoverageKey: coverage.toJson()},
        );
      }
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

  static ModelProfile _profile(StepContext ctx) {
    final route = ctx.bundle.run.routeFor('implement');
    return route == null ? ModelProfile.builtIn : ctx.bundle.machine.profileFor(route.label);
  }

  static List<_Oversized> _oversized(PlanConfig plan, List<SourceFile> files, int budget) {
    final out = <_Oversized>[];
    for (final wp in plan.workPackages) {
      final split = proposeWpSplit(wp, files, budget);
      if (!split.needsNoSplit) out.add((wp: wp, split: split));
    }
    return out;
  }

  static String _splitNote(List<_Oversized> over, int budget) {
    final sb = StringBuffer()
      ..writeln(
        'These work packages are estimated above the output budget of one implement call (~$budget tokens including '
        'reasoning; estimate = owned files written whole, 30 percent of each hub file, plus the answer overhead). '
        'Re-plan them as proposed (or smaller); more, smaller packages are fine:',
      );
    for (final o in over) {
      sb.writeln('- WP ${o.wp.index} "${o.wp.title}": ~${o.split.estimate.tokens} tokens');
      for (var i = 0; i < o.split.chunks.length; i++) {
        final c = o.split.chunks[i];
        sb.writeln('  - part ${i + 1} (~${c.tokens} tokens): ${c.files.join(', ')}');
      }
      for (final u in o.split.unsplittable) {
        sb.writeln(
          '  - ${u.path} alone is ~${u.tokens} tokens: give it its own package and narrow what that package changes',
        );
      }
    }
    return sb.toString().trim();
  }

  void _recordFit(StepContext ctx, PlanConfig plan, List<_Oversized> over, int budget) {
    ctx.emit(over.isEmpty ? RunEventType.info : RunEventType.warning, {
      'message': over.isEmpty
          ? 'output fit: all ${plan.workPackages.length} work package(s) fit the implement output budget ($budget tokens)'
          : 'output fit: ${over.map((o) => 'WP ${o.wp.index} ~${o.split.estimate.tokens}').join(', ')} '
                'over the implement output budget ($budget tokens)',
      'budget': budget,
      'oversized': [
        for (final o in over) {'wp': o.wp.index, 'split': o.split.toJson()},
      ],
    });
  }

  Future<bool> _askFit(StepContext ctx, List<_Oversized> over, int budget, _PlanSource source) async {
    final where = source == _PlanSource.bundled
        ? 'the plan file'
        : 'the derived plan (after one re-skeleton with a split proposal)';
    final listed = [for (final o in over) 'WP ${o.wp.index} (~${o.split.estimate.tokens} tokens)'];
    final context = StringBuffer()
      ..writeln('Work packages of $where over the implement output budget of $budget tokens:')
      ..writeln()
      ..writeln(_splitNote(over, budget))
      ..writeln()
      ..writeln('Proceed: the work packages run as they are; their implement calls may hit the output cap.')
      ..writeln('Abort: the implement step fails; split the work packages (per the proposal) and re-run.');
    final answer = await ctx.escalate(
      Escalation(
        escalationClass: EscalationClass.other,
        question:
            '${over.length} work package(s) of $where exceed the implement output budget of $budget tokens: '
            '${listed.join(', ')}. Proceed or abort?',
        context: context.toString(),
        options: const [
          EscalationOption(
            id: 'proceed',
            label: 'Proceed',
            consequence: 'the work packages run unsplit; an implement call may hit the output cap',
          ),
          EscalationOption(id: 'abort', label: 'Abort', consequence: 'the implement step fails'),
        ],
        recommendation: 'abort',
        signature:
            'output_fit:${source == _PlanSource.bundled ? 'plan' : 'derive'}:${over.map((o) => o.wp.index).join(',')}',
      ),
    );
    final proceed = (answer.optionId ?? answer.text).trim().toLowerCase() == 'proceed';
    if (proceed) {
      ctx.emit(RunEventType.info, {
        'message': 'output fit: a human chose to proceed with ${listed.join(', ')}',
        'oversized': [for (final o in over) o.wp.index],
      });
    }
    return proceed;
  }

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

  ({PlanConfig plan, _PlanSource source})? _loaded(StepContext ctx) {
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
    return null;
  }

  Future<DerivedPlan> _skeleton(
    StepContext ctx,
    WpExecutor executor,
    WpSnapshot snap, {
    List<RunDecision> uncovered = const [],
    String splitNote = '',
  }) async {
    final run = ctx.bundle.run;
    final surface = snap.map.render();
    final input = DeriveSkeletonPart.buildInput(
      intent: run.intent,
      writePolicy: ImplementPart.writePolicySection(ctx.bundle.workspace, ctx.bundle.stacks),
      dossierSummary: WpExecutor.dossierSummary(ctx.blackboard),
      knowledge: executor.knowledgeMarkdown(),
      decisions: ctx.decisions,
      uncovered: uncovered,
      budgetTokens: _profile(ctx).budgetFor(kDeriveSkeletonBudgetRole),
      implementBudgetTokens: WpExecutor.outputBudgetOf(ctx),
      splitNote: splitNote,
    );
    final result = await ctx.stageRunner('implement').execute(
      stage: 'derive_skeleton',
      part: const DeriveSkeletonPart(),
      input: input,
      contextSections: [if (surface.trim().isNotEmpty) surface],
      tags: {
        'mode': 'derive',
        'phase': 'skeleton',
        if (uncovered.isNotEmpty) 'rederive': true,
        if (splitNote.trim().isNotEmpty) 'resplit': true,
      },
    );
    final skeleton = DerivePart.parse(
      result.json,
      name: '${run.name} (derived)',
      goal: run.intent,
      file: '${ctx.folder.path}/$skeletonFile',
    );
    ctx.folder.writeJson(skeletonFile, skeleton.raw);
    for (final issue in skeleton.issues) {
      ctx.emit(RunEventType.warning, {'message': 'derived skeleton: $issue'});
    }
    ctx.emit(RunEventType.info, {
      'message':
          'derived skeleton: ${skeleton.plan.workPackages.length} work package(s): '
          '${skeleton.plan.workPackages.map((w) => 'WP ${w.index} ${w.title}').join('; ')}',
      'file': skeletonFile,
      'workPackages': [
        for (final w in skeleton.plan.workPackages)
          {'index': w.index, 'title': w.title, 'files': w.files, 'covers': w.covers},
      ],
    });
    return skeleton;
  }

  Future<PlanConfig> _details(StepContext ctx, WpExecutor executor, WpSnapshot snap, DerivedPlan skeleton) async {
    final run = ctx.bundle.run;
    final derivedPath = '${ctx.folder.path}/derived.plan.json';
    final surface = snap.map.render();
    final overview = DeriveDetailsPart.skeletonOverview(skeleton.plan);
    final writePolicy = ImplementPart.writePolicySection(ctx.bundle.workspace, ctx.bundle.stacks);
    final dossier = WpExecutor.dossierSummary(ctx.blackboard);
    final knowledge = executor.knowledgeMarkdown();
    final decisions = ctx.decisions;
    final budget = _profile(ctx).budgetFor(kDeriveDetailsBudgetRole);
    final wps = <Map<String, Object?>>[];
    for (final wp in skeleton.plan.workPackages) {
      ctx.cancel.throwIfCancelled();
      final input = DeriveDetailsPart.buildInput(
        intent: run.intent,
        wp: wp,
        skeletonOverview: overview,
        writePolicy: writePolicy,
        dossierSummary: dossier,
        knowledge: knowledge,
        decisions: decisions,
        budgetTokens: budget,
      );
      final result = await ctx.stageRunner('implement').execute(
        stage: 'derive_details',
        part: const DeriveDetailsPart(),
        input: input,
        contextSections: [if (surface.trim().isNotEmpty) surface],
        tags: {'mode': 'derive', 'phase': 'details', 'wp': wp.index},
      );
      final d = DeriveDetailsPart.parse(result.json);
      wps.add(DerivePart.workPackageJson(
        wp,
        details: d.details.isEmpty ? wp.details : d.details,
        manualTasks: d.manualTasks,
      ));
    }
    final derived = DerivePart.parse(
      {'workPackages': wps, 'changeSummary': skeleton.changeSummary},
      name: '${run.name} (derived)',
      goal: run.intent,
      file: derivedPath,
    );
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
