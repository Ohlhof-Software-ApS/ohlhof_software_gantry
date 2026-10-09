import '../../config/plan_config.dart';
import '../../config/run_config.dart';
import '../../config/validation.dart';
import '../../engine/cancel_token.dart';
import '../../engine/step_context.dart';
import '../../events/run_event.dart';
import 'implement_parts.dart';
import 'manual_tasks.dart';
import 'wp_executor.dart';

/// The `implement` step: executes the plan's work packages in order (or
/// derives them first) through the WpExecutor; red when any WP ends red.
class ImplementStep implements RunStep {
  /// Creates the step for [spec].
  ImplementStep(this.spec);

  /// Blackboard key of a derived plan (reused on resume).
  static const String derivedPlanKey = 'derivedPlan';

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
    try {
      plan = await _plan(ctx, executor);
    } on RunCancelled {
      rethrow;
    } catch (error) {
      return StepOutcome.failed('could not derive work packages: $error');
    }
    if (plan.workPackages.isEmpty) return const StepOutcome.failed('no work packages to implement');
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
    };
    if (red.isNotEmpty) {
      return StepOutcome.red(
        '$note: ${red.map((r) => 'WP ${r.index}${r.stopReason == null ? '' : ' (${r.stopReason})'}').join(', ')}',
        artifacts: artifacts,
      );
    }
    return StepOutcome.succeeded(note: note, artifacts: artifacts);
  }

  Future<PlanConfig> _plan(StepContext ctx, WpExecutor executor) async {
    final bundled = ctx.bundle.plan;
    if (spec.mode == 'plan' && bundled != null) return bundled;
    final derivedPath = '${ctx.folder.path}/derived.plan.json';
    final stored = ctx.blackboard[derivedPlanKey];
    if (stored is Map) {
      return PlanConfig.fromMap(Map<String, dynamic>.from(stored), derivedPath, <ValidationIssue>[]);
    }

    final run = ctx.bundle.run;
    final snap = executor.snapshot();
    final surface = snap.map.render();
    final input = DerivePart.buildInput(
      intent: run.intent,
      writePolicy: ImplementPart.writePolicySection(ctx.bundle.workspace, ctx.bundle.stacks),
      dossierSummary: WpExecutor.dossierSummary(ctx.blackboard),
      knowledge: executor.knowledgeMarkdown(),
    );
    final result = await ctx.stageRunner('implement').execute(
      stage: 'derive',
      part: const DerivePart(),
      input: input,
      contextSections: [if (surface.trim().isNotEmpty) surface],
      tags: const {'mode': 'derive'},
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
        for (final w in derived.plan.workPackages) {'index': w.index, 'title': w.title, 'files': w.files},
      ],
    });
    return derived.plan;
  }
}
