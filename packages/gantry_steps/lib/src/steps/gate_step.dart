import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_kernel/gantry_platform_kernel.dart';
import 'package:gantry_platform_upper/gantry_platform_upper.dart';

/// One gate the step will evaluate.
class GateTarget {
  /// Creates a target.
  const GateTarget({required this.project, required this.level, required this.label});

  /// Project.
  final String project;

  /// Gate level.
  final String level;

  /// Why it runs.
  final String label;

  /// JSON representation.
  Map<String, Object?> toJson() => {'project': project, 'level': level, 'label': label};
}

/// The final gate logic of the gate step, reusable outside it (review fix
/// rounds): baseline-aware gates over the changed projects (plus their blast
/// radius filtered by provider apiSurface, extra gates and plan acceptance
/// tests), the import vs. manifest check, the seam check and red-first. The
/// returned outcome carries the artifacts finalGates, finalGatesRed,
/// touchedProjects, blastRadius, blastRadiusSkipped and redFirst.
/// [changedFilesOf], [projectRootOf] and [baselineRootOf] replace the
/// workspace sandbox (tests); without them the sandbox must be prepared.
Future<StepOutcome> runFinalGates(
  StepContext ctx,
  GateSpec spec, {
  Future<List<ChangedFile>> Function(String project)? changedFilesOf,
  String Function(String project)? projectRootOf,
  Future<String> Function(String project)? baselineRootOf,
}) async {
  final sandbox = ctx.services.maybe<WorkspaceSandbox>();
  final prepared = sandbox != null && sandbox.isPrepared;
  final gates = ctx.services.maybe<GateRunner>();
  if (!prepared && (changedFilesOf == null || projectRootOf == null)) {
    return const StepOutcome.failed('workspace sandbox is not prepared');
  }
  if (gates == null) return const StepOutcome.failed('no gate runner registered');
  final workspace = ctx.bundle.workspace;
  final changedOf = changedFilesOf ?? sandbox!.changedFiles;
  final rootOf = projectRootOf ?? sandbox!.projectRoot;
  final baseOf = baselineRootOf ?? (prepared ? sandbox.baselineRoot : (String p) async => rootOf(p));
  final projects = prepared ? sandbox.projects : [for (final p in workspace.projects) p.name];

  final changedByProject = <String, List<ChangedFile>>{};
  for (final p in projects) {
    ctx.cancel.throwIfCancelled();
    final changed = await changedOf(p);
    if (changed.isNotEmpty) changedByProject[p] = changed;
  }
  final touched = changedByProject.keys.toList();
  final roots = {for (final p in projects) p: rootOf(p)};
  final radius = spec.blastRadius == 'auto'
      ? BlastRadius.dependentsFiltered(
          touched.toSet(),
          workspace,
          roots,
          changedFiles: {
            for (final e in changedByProject.entries) e.key: [for (final f in e.value) f.path],
          },
        )
      : const BlastRadiusResult();
  final dependents = radius.dependents.toList()..sort();
  final skippedRadius = <Map<String, Object?>>[];
  for (final e in radius.skipped.entries) {
    skippedRadius.add({'project': e.key, 'reason': e.value});
    ctx.emit(RunEventType.info, {
      'blastRadiusSkipped': e.key,
      'reason': e.value,
      'message': 'blast radius: gates of ${e.key} skipped - ${e.value}',
    });
  }

  final targets = <GateTarget>[];
  final seen = <String>{};
  final missingLevels = <String>[];
  void add(String project, String level, String label) {
    final projectSpec = workspace.project(project);
    final stack = projectSpec == null ? null : ctx.bundle.stackFor(projectSpec);
    if (stack == null || !stack.hasGate(level)) {
      missingLevels.add('$project/$level');
      return;
    }
    if (seen.add('$project|$level')) targets.add(GateTarget(project: project, level: level, label: label));
  }

  for (final p in touched) {
    for (final level in spec.levels) {
      add(p, level, 'touched');
    }
  }
  for (final p in dependents) {
    for (final level in spec.levels) {
      add(p, level, 'blast radius');
    }
  }
  for (final x in spec.extra) {
    add(x.project, x.gate, 'extra');
  }
  for (final wp in ctx.bundle.plan?.workPackages ?? const []) {
    for (final a in wp.acceptance) {
      if (a.isTest && a.project.isNotEmpty && a.command.isNotEmpty) {
        add(a.project, a.command, 'acceptance WP ${wp.index}');
      }
    }
  }
  ctx.emit(RunEventType.info, {
    'message':
        'gate targets: ${targets.isEmpty ? '(none)' : targets.map((t) => '${t.project}/${t.level}').join(', ')}',
    'touched': touched,
    'blastRadius': dependents,
    if (skippedRadius.isNotEmpty) 'blastRadiusSkipped': skippedRadius,
    'targets': [for (final t in targets) t.toJson()],
    'levelsNotInStack': missingLevels,
  });

  // Import vs. manifest check on changed files.
  final violations = <String, List<ImportViolation>>{};
  for (final p in touched) {
    final projectSpec = workspace.project(p);
    final stack = projectSpec == null ? null : ctx.bundle.stackFor(projectSpec);
    if (projectSpec == null || stack == null) continue;
    final found = ImportManifestCheck.forProject(
      project: projectSpec,
      stack: stack,
      root: roots[p]!,
      changed: changedByProject[p]!,
    );
    if (found.isNotEmpty) violations[p] = found;
  }
  _recordManifestHints(ctx, [for (final list in violations.values) ...list]);

  // Seam check.
  final changedPaths = {
    for (final e in changedByProject.entries)
      for (final c in e.value) '${e.key}/${c.path}',
  };
  for (final finding in SeamCheck.check(workspace, changedPaths)) {
    recordFinding(ctx, finding);
  }

  // Gates.
  final reports = <GateReport>[];
  var aborted = false;
  for (final t in targets) {
    ctx.cancel.throwIfCancelled();
    final extra = t.level == 'static'
        ? [for (final v in violations[t.project] ?? const <ImportViolation>[]) v.toSignature()]
        : const <Signature>[];
    final report = await gates.evaluate(t.project, t.level, label: t.label, extraNewSignatures: extra);
    reports.add(report);
    if (report.aborted) {
      aborted = true;
      break;
    }
  }
  if (!aborted) {
    for (final e in violations.entries) {
      if (targets.any((t) => t.project == e.key && t.level == 'static')) continue;
      reports.add(gates.recordSignatures(
        e.key,
        'static',
        [for (final v in e.value) v.toSignature()],
        label: 'import check',
      ));
    }
  }

  // Red-first.
  final redFirst = <Map<String, Object?>>[];
  if (!aborted) {
    for (final p in touched) {
      final added = RedFirst.addedTestFiles(changedByProject[p]!);
      if (added.isEmpty) continue;
      ctx.cancel.throwIfCancelled();
      final result = await RedFirst.check(
        ctx,
        gates,
        project: p,
        testFiles: added,
        projectRoot: roots[p]!,
        baselineRoot: await baseOf(p),
      );
      redFirst.add(result.toJson());
      ctx.emit(RunEventType.info, {
        'message': 'red-first $p: ${result.status} - ${result.note}',
        'project': p,
        'status': result.status,
        'files': result.files,
      });
      final finding = result.finding;
      if (finding != null) recordFinding(ctx, finding);
    }
  }

  final red = reports.where((r) => r.status == GateStatus.red).toList();
  final env = reports.where((r) => r.status == GateStatus.env).toList();
  final flaky = reports.where((r) => r.status == GateStatus.flaky).toList();
  final artifacts = <String, Object?>{
    'finalGates': [for (final r in reports) r.toJson(includeTail: false)],
    'finalGatesRed': red.isNotEmpty,
    'touchedProjects': touched,
    'blastRadius': dependents,
    if (skippedRadius.isNotEmpty) 'blastRadiusSkipped': skippedRadius,
    'redFirst': redFirst,
  };
  String label(List<GateReport> list) => list.map((r) => '${r.project}/${r.level}').join(', ');
  final summary =
      '${reports.length} gate(s): ${red.length} red, ${env.length} env, ${flaky.length} flaky, '
      '${reports.length - red.length - env.length - flaky.length} green';

  if (aborted) {
    return StepOutcome.failed('gate aborted on environment failure (${label(env)}); $summary', artifacts: artifacts);
  }
  if (env.isNotEmpty) {
    return StepOutcome.failed('environment failure in ${label(env)}; $summary', artifacts: artifacts);
  }
  if (red.isNotEmpty) {
    return StepOutcome.red('new signatures in ${label(red)}; $summary', artifacts: artifacts);
  }
  if (reports.isEmpty) {
    return StepOutcome.succeeded(
      note: touched.isEmpty ? 'nothing changed - nothing to gate' : 'no gate levels apply',
      artifacts: artifacts,
    );
  }
  return StepOutcome.succeeded(note: summary, artifacts: artifacts);
}

void _recordManifestHints(StepContext ctx, List<ImportViolation> violations) {
  if (violations.isEmpty) return;
  final raw = ctx.blackboard['manifestHints'];
  final list = <Object?>[if (raw is List) ...raw];
  for (final v in violations) {
    final json = v.toJson();
    if (list.any((h) => h is Map && h['task'] == json['task'])) continue;
    list.add(json);
    ctx.emit(RunEventType.info, {
      'message': 'manifest_change hint: ${v.manualTask}',
      'project': v.project,
      'package': v.package,
      'manifest': v.manifest,
    });
  }
  ctx.blackboard['manifestHints'] = list;
}

/// The `gate` step: baseline-aware gates over the touched projects (plus
/// their blast radius, extra gates and plan acceptance tests), the import
/// vs. manifest check, the seam check and red-first (see [runFinalGates]).
class GateStep implements RunStep {
  /// Creates the step for [spec].
  GateStep(this.spec);

  /// The step settings.
  final GateSpec spec;

  @override
  String get type => 'gate';

  @override
  Future<StepOutcome> run(StepContext ctx) => runFinalGates(ctx, spec);
}
