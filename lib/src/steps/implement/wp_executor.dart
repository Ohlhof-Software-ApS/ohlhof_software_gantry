import 'dart:io';

import 'package:ohlhof_software_ai_core/routing.dart' show StageRunner;

import '../../config/model_profile.dart';
import '../../config/plan_config.dart';
import '../../config/run_config.dart' show ImplementSpec, KnowledgeRef, kRescueAuto, kRescueOff;
import '../../context/context_selector.dart';
import '../../context/knowledge_projection.dart';
import '../../context/output_estimate.dart';
import '../../context/snapshot_reader.dart';
import '../../context/surface_extractor.dart';
import '../../context/surface_map.dart';
import '../../engine/ai_wiring.dart'
    show CallFailureStageRunner, FixedRoleResolver, RescueRequested, usageOfError;
import '../../engine/cancel_token.dart';
import '../../engine/escalation.dart';
import '../../engine/step_context.dart';
import '../../engine/stop_rules.dart';
import '../../events/run_event.dart';
import '../../gates/diagnostics.dart' show Signature;
import '../../gates/gate_runner.dart';
import '../../gates/seam_check.dart';
import '../../sandbox/applier.dart';
import '../../sandbox/git_client.dart' show CommitResult;
import '../../sandbox/workspace_sandbox.dart';
import 'implement_parts.dart';
import 'manual_tasks.dart';
import 'rescue.dart';

/// Chars of combined gate output tail sent to a fix round.
const int kFixTailChars = 8000;

/// Signature tool of the completeness check (owned files neither written nor listed as unchanged).
const String kCompletenessTool = 'completeness';

/// Signature code of an owned file the executor did not deliver.
const String kFileNotDeliveredCode = 'file_not_delivered';

/// Attempt outcome: the call returned and the WP ended green on this attempt.
const String kWpAttemptFinished = 'finished';

/// Attempt outcome: the call returned but gates or completeness were red.
const String kWpAttemptRed = 'red';

/// Attempt outcome: the implement call failed.
const String kWpAttemptFailed = 'failed';

/// One implement attempt of a work package: route, outcome, diagnosed cause and input tokens.
class WpAttempt {
  /// Creates an attempt record.
  const WpAttempt({required this.route, required this.outcome, this.cause = '', this.inputTokens = 0});

  /// The route the attempt ran on (`providerId:model`).
  final String route;

  /// finished | red | failed.
  final String outcome;

  /// '' when none, the diagnosed cause, or provider_failure.
  final String cause;

  /// Input tokens of the call (0 when unknown).
  final int inputTokens;

  /// A copy with another [newOutcome].
  WpAttempt withOutcome(String newOutcome) =>
      WpAttempt(route: route, outcome: newOutcome, cause: cause, inputTokens: inputTokens);

  /// JSON representation (a `routeAttempts` entry).
  Map<String, Object?> toJson() => {'route': route, 'outcome': outcome, 'cause': cause, 'inputTokens': inputTokens};
}

/// The outcome of one work package.
class WpResult {
  /// Creates a result.
  const WpResult({
    required this.index,
    required this.title,
    this.applied = const [],
    this.skipped = const [],
    this.gates = const [],
    this.summary = '',
    required this.red,
    this.attempts = 1,
    this.stopReason,
    this.committedProjects = const [],
    this.manualTasks = const [],
    this.decisionNotes = const [],
    this.deleted = const [],
    this.uncommittedChanges = const [],
    this.unchangedFiles = const [],
    this.missingFiles = const [],
    this.routeAttempts = const [],
    this.finishingRoute = '',
  });

  /// WP index.
  final int index;

  /// WP title.
  final String title;

  /// Files written over all attempts.
  final List<AppliedFile> applied;

  /// Files refused over all attempts.
  final List<SkippedFile> skipped;

  /// Gate reports of the last attempt (JSON, no tails).
  final List<Map<String, Object?>> gates;

  /// The executor's last summary.
  final String summary;

  /// True when the WP ended red.
  final bool red;

  /// Implement calls made.
  final int attempts;

  /// Why the loop stopped early (null when green).
  final String? stopReason;

  /// Projects that got a commit.
  final List<String> committedProjects;

  /// Manual tasks of this WP.
  final List<ManualTask> manualTasks;

  /// How the executor says the covered decisions were satisfied (latest per id).
  final List<DecisionNote> decisionNotes;

  /// Project-prefixed paths deleted over all attempts.
  final List<String> deleted;

  /// Project-prefixed paths changed in the worktrees but not written by the applier (left uncommitted).
  final List<String> uncommittedChanges;

  /// Owned files the executor listed as deliberately unchanged, with reasons (latest per path).
  final List<UnchangedFile> unchangedFiles;

  /// Owned files neither written, deleted nor listed as unchanged after the last attempt.
  final List<String> missingFiles;

  /// Every implement attempt in order (route, outcome, cause, input tokens).
  final List<WpAttempt> routeAttempts;

  /// The route of the last attempt when the WP ended green, else ''.
  final String finishingRoute;

  /// JSON representation (blackboard `wpResults` entry).
  Map<String, Object?> toJson() => {
    'index': index,
    'title': title,
    'red': red,
    'attempts': attempts,
    'stopReason': stopReason,
    'applied': [for (final a in applied) a.toJson()],
    'skipped': [for (final s in skipped) s.toJson()],
    'deleted': deleted,
    'gates': gates,
    'summary': summary,
    'committed': committedProjects,
    'uncommitted': uncommittedChanges,
    'manualTasks': [for (final t in manualTasks) t.toJson()],
    'decisionNotes': [for (final n in decisionNotes) n.toJson()],
    'unchanged': [for (final u in unchangedFiles) u.toJson()],
    'missing': missingFiles,
    'routeAttempts': [for (final a in routeAttempts) a.toJson()],
    'finishingRoute': finishingRoute,
  };
}

/// A snapshot of the run worktrees plus its surface map.
class WpSnapshot {
  /// Creates a snapshot.
  const WpSnapshot({required this.files, required this.map, required this.packages, this.notes = const []});

  /// The files read.
  final List<SourceFile> files;

  /// Their surface map.
  final SurfaceMap map;

  /// Dart package name -> project.
  final Map<String, String> packages;

  /// Skipped files and why.
  final List<String> notes;
}

/// Executes one work package: budgeted context, implement call, apply via
/// the guard (writes and deletions), per-WP gates, the completeness check,
/// fix loop under the stop rules, a commit of exactly the applier's paths,
/// trail; a failed implement call gets a diagnosis (rescue auto) whose
/// sticking point (or the failed response tail) is handed to the next
/// attempt, and the last route of an exhausted chain is diagnosed before the
/// lastrung escalation. A registered service and a RunHook (attaches to the
/// run in beforeSteps); triage reuses it.
class WpExecutor extends RunHook {
  /// Creates an executor; [projectRootOf] and [commit] default to the
  /// workspace sandbox (tests inject their own).
  WpExecutor({this.projectRootOf, this.commit});

  /// Blackboard key of the per-WP results.
  static const String resultsKey = 'wpResults';

  /// The default routing role of WP calls (plan WPs).
  static const String defaultRole = 'implement';

  /// Project -> worktree root override.
  final String Function(String project)? projectRootOf;

  /// Commit override: (project, message) -> committed.
  final Future<bool> Function(String project, String message)? commit;

  final Map<String, SurfaceEntry> _surfaceCache = {};
  StepContext? _ctx;

  @override
  Future<void> beforeSteps(StepContext ctx) async => attach(ctx);

  /// Binds the executor to a run context (and registers it as a service).
  void attach(StepContext ctx) {
    _ctx = ctx;
    if (!ctx.services.has<WpExecutor>()) ctx.services.register<WpExecutor>(this);
  }

  /// The attached run context.
  StepContext get context => _ctx ?? (throw StateError('wp executor is not attached to a run'));

  /// True when worktree roots can be resolved (override or prepared sandbox).
  bool get canResolveRoots {
    if (projectRootOf != null) return true;
    final sandbox = _ctx?.services.maybe<WorkspaceSandbox>();
    return sandbox != null && sandbox.isPrepared;
  }

  /// The worktree root of [project] (override or prepared sandbox).
  String projectRootFor(String project) => _rootFn(context)(project);

  String Function(String) _rootFn(StepContext ctx) {
    final explicit = projectRootOf;
    if (explicit != null) return explicit;
    final sandbox = ctx.services.maybe<WorkspaceSandbox>();
    if (sandbox == null || !sandbox.isPrepared) throw StateError('workspace sandbox is not prepared');
    return sandbox.projectRoot;
  }

  /// Reads the worktrees and builds the surface map (cached by content hash).
  WpSnapshot snapshot() {
    final ctx = context;
    final reader = SnapshotReader(
      workspace: ctx.bundle.workspace,
      stacks: ctx.bundle.stacks,
      projectRoot: _rootFn(ctx),
      extraListed: [for (final k in ctx.bundle.run.knowledge) k.file],
    );
    final read = reader.read();
    return WpSnapshot(
      files: read.files,
      map: SurfaceExtractor.buildMap(read.files, cache: _surfaceCache),
      packages: reader.packageMap(),
      notes: read.notes,
    );
  }

  /// The run + workspace knowledge projected into prompt blocks ('' when none).
  String knowledgeMarkdown() {
    final ctx = context;
    final root = _rootFn(ctx);
    final workspace = ctx.bundle.workspace;
    final refs = <KnowledgeRef>[
      ...ctx.bundle.run.knowledge,
      for (var i = 0; i < workspace.knowledge.length; i++)
        KnowledgeRef(file: workspace.knowledge[i], keyPath: 'knowledge[$i]'),
    ];
    if (refs.isEmpty) return '';
    final projection = KnowledgeProjection.project(refs, (path) {
      final project = workspace.project(firstPathSegment(path));
      if (project == null || !path.contains('/')) return null;
      final file = File('${root(project.name)}/${path.substring(project.name.length + 1)}');
      return file.existsSync() ? file.readAsStringSync() : null;
    }, sourceFile: ctx.bundle.run.file);
    return projection.markdown;
  }

  /// Dossier file paths from the blackboard (`dossier.files` or `dossierFiles`).
  static List<String> dossierFiles(Map<String, Object?> blackboard) {
    final d = blackboard['dossier'];
    if (d is Map) {
      final f = d['files'];
      if (f is List) {
        return <String>[
          for (final x in f)
            if (x is String) x else if (x is Map && x['path'] is String) x['path'] as String,
        ];
      }
    }
    final raw = blackboard['dossierFiles'];
    if (raw is List) return [for (final x in raw) '$x'];
    return const <String>[];
  }

  /// The dossier summary from the blackboard ('' when none).
  static String dossierSummary(Map<String, Object?> blackboard) {
    final d = blackboard['dossier'];
    if (d is String) return d.trim();
    if (d is Map) return '${d['summary'] ?? ''}'.trim();
    return '';
  }

  /// Indexes of WPs that already ended green (skipped on resume).
  Set<int> doneIndexes() {
    final raw = context.blackboard[resultsKey];
    return {
      if (raw is List)
        for (final e in raw)
          if (e is Map && e['red'] == false && e['index'] is num) (e['index'] as num).toInt(),
    };
  }

  static int _budgetOf(StepContext ctx) {
    final current = ctx.currentStepSpec;
    if (current is ImplementSpec) return current.contextBudgetTokens;
    for (final s in ctx.bundle.run.stepsOf<ImplementSpec>()) {
      return s.contextBudgetTokens;
    }
    return ContextSelector.kDefaultBudgetTokens;
  }

  /// The rescue mode of the run: the current implement step's `rescue`, else the first implement step's, else auto.
  static String rescueModeOf(StepContext ctx) {
    final current = ctx.currentStepSpec;
    if (current is ImplementSpec) return current.rescue;
    for (final s in ctx.bundle.run.stepsOf<ImplementSpec>()) {
      return s.rescue;
    }
    return kRescueAuto;
  }

  /// The implement output budget of the run: the implement route's model profile budget (built-ins without a profile).
  static int outputBudgetOf(StepContext ctx) {
    final route = ctx.bundle.run.routeFor('implement');
    final profile = route == null ? ModelProfile.builtIn : ctx.bundle.machine.profileFor(route.label);
    return profile.budgetFor('implement');
  }

  /// The owned files of [wp] (hub files exempt) that are neither in [delivered] (written or deleted) nor in
  /// [unchanged] (listed as unchanged with a reason); all paths compared normalized, in owned order.
  static List<String> missingOwnedFiles(
    PlanWorkPackage wp, {
    Iterable<String> delivered = const [],
    Iterable<String> unchanged = const [],
  }) {
    final done = <String>{
      for (final p in delivered) normalizeRelPath(p),
      for (final p in unchanged) normalizeRelPath(p),
    };
    final out = <String>[];
    for (final raw in wp.files) {
      final p = normalizeRelPath(raw);
      if (p.isEmpty || done.contains(p) || out.contains(p)) continue;
      out.add(p);
    }
    return out;
  }

  /// One completeness signature (tool completeness, code file_not_delivered, message the path) per [missing] file.
  static List<Signature> completenessSignatures(List<String> missing) => [
    for (final p in missing) Signature(tool: kCompletenessTool, file: p, code: kFileNotDeliveredCode, message: p),
  ];

  /// The fix-round text of the completeness check, shown to the model like a gate result ('' when nothing is missing).
  static String completenessOutputForModel(List<String> missing) {
    if (missing.isEmpty) return '';
    final sb = StringBuffer()
      ..writeln(
        'Completeness check: ${missing.length} owned file(s) neither written nor listed in unchangedFiles '
        '(the previous answer was probably cut off):',
      );
    for (final s in completenessSignatures(missing)) {
      sb.writeln('- ${s.file} [${s.code}] ${s.message}');
    }
    sb.writeln(
      'Write each of these files as a whole file, or list it in unchangedFiles with the reason it stays unchanged.',
    );
    return sb.toString().trim();
  }

  /// The fix-round text: new signatures per red report plus the combined
  /// output tail (at most [kFixTailChars]). Env reports never get here.
  static String gateOutputForModel(List<GateReport> red) {
    final sb = StringBuffer();
    final tails = StringBuffer();
    for (final r in red) {
      sb.writeln(
        'Gate ${r.level} on ${r.project}: ${r.newSignatures.length} new signature(s) against the baseline '
        '(${r.persistingCount} persisting from the baseline are not yours):',
      );
      for (final s in r.newSignatures) {
        sb.writeln('- ${s.file} [${s.code}] ${s.message}');
      }
      if (r.tail.trim().isNotEmpty) tails.writeln('--- ${r.project}/${r.level} ---\n${r.tail.trim()}');
    }
    var tail = tails.toString().trim();
    if (tail.length > kFixTailChars) tail = tail.substring(tail.length - kFixTailChars);
    if (tail.isNotEmpty) {
      sb
        ..writeln()
        ..writeln('Output tail (last ${tail.length} chars):')
        ..writeln(tail);
    }
    return sb.toString().trim();
  }

  /// Executes [wp]: up to 1 + [fixAttempts] returned implement calls, gates
  /// [perWpGates] on every touched project plus the WP's acceptance tests,
  /// checks that every owned file was written or listed as unchanged,
  /// commits exactly the written and deleted paths and persists the trail.
  /// With [restrictContext] (review fix WPs) only the WP's own and hub files
  /// plus their direct imports are attached in full - no dossier or contract
  /// files. A failed implement call is retried on the route the call_failure
  /// runner chose (sticky chain route or the same route) without consuming a
  /// fix attempt; when [rescue] (default: the implement step's `rescue`) is
  /// not off, an exhausted-output failure first gets a diagnosis whose
  /// sticking point is handed to the next attempt, and the last route of an
  /// exhausted chain is diagnosed before the escalation.
  /// role: the routing role of the calls (implement for plan WPs, fix for
  /// triage/review fix WPs); its WP overrides and fallback chain walk follow
  /// that role, the stage and the output budget stay implement. Throws
  /// RunCancelled when cancelled.
  Future<WpResult> execute(
    PlanWorkPackage wp, {
    String? fixHint,
    List<String> perWpGates = const [],
    int fixAttempts = 2,
    PlanConfig? plan,
    int? contextBudgetTokens,
    bool restrictContext = false,
    String? rescue,
    String role = defaultRole,
  }) {
    final mode = rescue ?? rescueModeOf(context);
    return _run(
      wp,
      fixHint: fixHint,
      perWpGates: perWpGates,
      fixAttempts: fixAttempts,
      plan: plan,
      contextBudgetTokens: contextBudgetTokens,
      restrictContext: restrictContext,
      diagnosisMode: mode,
      role: role,
    );
  }

  String _failedTail(StepContext ctx, RescueRequested request) {
    var tail = request.rawTail ?? '';
    if (tail.isEmpty && request.failedCallFile.isNotEmpty) {
      final raw = ctx.folder.readJson(request.failedCallFile);
      if (raw is Map && raw['rawResponseTail'] is String) tail = raw['rawResponseTail'] as String;
    }
    return tail.length > kRescueTailChars ? tail.substring(tail.length - kRescueTailChars) : tail;
  }

  static String _routeLabelOf(StepContext ctx, CallFailureStageRunner? runner, int wp, String role) =>
      runner?.runResolver.routeFor(role, wp: wp)?.label ?? ctx.bundle.run.routeFor(role)?.label ?? '';

  Future<({String cause, String handover})> _afterFailure(
    StepContext ctx,
    PlanWorkPackage wp,
    RescueRequested request,
    String failedRoute,
    CallFailureStageRunner? runner,
    String diagnosisMode,
    PlanConfig? plan,
  ) async {
    final n = wp.index;
    if (!CallFailureStageRunner.isRescuableFailure(request.error)) {
      ctx.emit(RunEventType.info, {
        'message':
            'WP $n: implement call failed on $failedRoute (${request.code}) - provider failure, no diagnosis, no handover',
        'wp': n,
        'route': failedRoute,
        'cause': kProviderFailureCause,
      });
      return (cause: kProviderFailureCause, handover: '');
    }
    final tail = _failedTail(ctx, request);
    if (diagnosisMode != kRescueOff && runner != null) {
      final d = await _diagnose(ctx, wp, request, failedRoute, tail, runner, plan);
      if (d != null) {
        runner.recordDiagnosis(n, failedRoute, d.cause);
        ctx.folder.writeArtifacts(ctx.blackboard);
        return (cause: d.cause, handover: buildHandoverBlock(failedRoute, diagnosisHandoverBody(d)));
      }
    }
    if (tail.trim().isEmpty) return (cause: '', handover: '');
    return (cause: '', handover: buildHandoverBlock(failedRoute, tail, fromTail: true));
  }

  Future<RescueDiagnosis?> _diagnose(
    StepContext ctx,
    PlanWorkPackage wp,
    RescueRequested request,
    String failedRoute,
    String tail,
    CallFailureStageRunner runner,
    PlanConfig? plan,
  ) async {
    final n = wp.index;
    ctx.emit(RunEventType.info, {
      'message': 'WP $n: diagnosing the failed implement call on $failedRoute (${request.code})',
      'wp': n,
      'route': failedRoute,
      'failedCall': request.failedCallFile,
      'code': request.code,
    });
    try {
      final resolver = FixedRoleResolver(runner.runResolver, 'implement')
        ..wp = n
        ..callRoute = request.failedRoute;
      final once = StageRunner(resolver: resolver, providers: runner.providers, sink: runner.callSink, attempts: 1);
      final profile = ctx.bundle.machine.profileFor(failedRoute);
      final result = await once.execute(
        stage: kRescueDiagnoseStage,
        part: const RescuePart(),
        input: RescuePart.buildInput(
          intent: ctx.bundle.run.intent,
          wp: wp,
          tail: tail,
          decisions: ctx.decisions,
          plan: plan,
          failureCode: request.code,
          budgetTokens: profile.budgetFor(kDeriveDetailsBudgetRole),
        ),
        tags: {'wp': n, 'phase': kRescueDiagnoseStage},
      );
      final d = RescueDiagnosis.parse(result.json);
      ctx.emit(RunEventType.info, {
        'message': 'WP $n: diagnosis - cause ${d.cause}: ${d.stickingPoint}',
        'wp': n,
        'route': failedRoute,
        'cause': d.cause,
      });
      return d;
    } on RunCancelled {
      rethrow;
    } catch (error) {
      if (ctx.cancel.isCancelled) rethrow;
      ctx.emit(RunEventType.warning, {
        'message': 'WP $n: diagnosis call failed ($error) - the raw cause or the failed response tail is used instead',
        'wp': n,
      });
      return null;
    }
  }

  Future<WpResult> _run(
    PlanWorkPackage wp, {
    String? fixHint,
    required List<String> perWpGates,
    required int fixAttempts,
    PlanConfig? plan,
    int? contextBudgetTokens,
    required bool restrictContext,
    required String diagnosisMode,
    required String role,
  }) async {
    final ctx = context;
    final label = '${wp.index}';
    final fileTag = wp.index.toString().padLeft(2, '0');
    final workspace = ctx.bundle.workspace;
    final stacks = ctx.bundle.stacks;
    final usedPlan = plan ?? ctx.bundle.plan;
    final budget = contextBudgetTokens ?? _budgetOf(ctx);
    final outputBudget = outputBudgetOf(ctx);
    final gates = ctx.services.maybe<GateRunner>();
    final applier = Applier(workspace: workspace, stacks: stacks, projectRootOf: _rootFn(ctx));
    final writePolicy = ImplementPart.writePolicySection(workspace, stacks);
    final knowledge = knowledgeMarkdown();
    final doneIdx = doneIndexes();
    final allWps = usedPlan?.workPackages ?? const <PlanWorkPackage>[];
    final done = [
      for (final w in allWps)
        if (w.index != wp.index && doneIdx.contains(w.index)) w,
    ];
    final later = [
      for (final w in allWps)
        if (w.index > wp.index && !doneIdx.contains(w.index)) w,
    ];
    final wpProjects = {
      for (final f in wp.writtenFiles) firstPathSegment(f),
    }.where((p) => workspace.project(p) != null).toSet();
    final contract = restrictContext ? const <String>[] : ContextSelector.contractFilesFor(wpProjects, workspace);
    final dossier = restrictContext ? const <String>[] : dossierFiles(ctx.blackboard);
    final dossierText = dossierSummary(ctx.blackboard);
    final decisions = ctx.decisions;
    final covered = ImplementPart.coveredDecisions(wp, [...decisions, ...?usedPlan?.decisions]);
    ctx.stopRules.resetFixRounds();
    ctx.emit(RunEventType.info, {
      'message': 'WP $label ${wp.title}: start',
      'wp': wp.index,
      'files': wp.files,
      'hubFiles': wp.hubFiles,
      if (role != defaultRole) 'role': role,
      if (restrictContext) 'restrictedContext': true,
      if (covered.isNotEmpty) 'covers': [for (final d in covered) d.id],
    });

    final applied = <AppliedFile>[];
    final skipped = <SkippedFile>[];
    final deleted = <String>[];
    final changedPaths = <String, Set<String>>{};
    final touched = <String>{};
    final tasks = <ManualTask>[];
    final notes = <String, DecisionNote>{};
    final unchanged = <String, UnchangedFile>{};
    final routeAttempts = <WpAttempt>[];
    final failedRoutes = <String>{};
    var missing = <String>[];
    var reports = <GateReport>[];
    var attempt = 0;
    var returned = 0;
    var gateOutput = '';
    var handover = '';
    var summary = '';
    var callFailed = false;
    String? stopReason;

    while (true) {
      attempt++;
      ctx.cancel.throwIfCancelled();
      final snap = snapshot();
      final estimate = estimateWpOutput(wp, snap.files);
      ctx.emit(RunEventType.info, {
        'message': 'WP $label estimate ~${estimate.tokens} tokens (budget $outputBudget)',
        'wp': wp.index,
        'attempt': attempt,
        'estimateTokens': estimate.tokens,
        'outputBudget': outputBudget,
        'fits': fitsBudget(estimate, outputBudget),
        'estimate': estimate.toJson(),
      });
      final selection = ContextSelector.select(
        files: snap.files,
        map: snap.map,
        mode: ContextMode.selected,
        ownedFiles: wp.files,
        hubFiles: wp.hubFiles,
        dossierFiles: dossier,
        contractFiles: contract,
        budgetTokens: budget,
        packageToProject: snap.packages,
      );
      ctx.emit(RunEventType.info, {
        'message':
            'WP $label attempt $attempt: ${selection.fullPaths.length} full file(s), ~${selection.estimatedTokens} tokens',
        'wp': wp.index,
        'attempt': attempt,
        'explanation': selection.explanation,
      });
      var input = ImplementPart.buildInput(
        intent: ctx.bundle.run.intent,
        wp: wp,
        writePolicy: writePolicy,
        contextExplanation: selection.explanation,
        plan: usedPlan,
        done: done,
        later: later,
        knowledge: knowledge,
        dossierSummary: dossierText,
        attempt: returned + 1,
        gateOutput: gateOutput,
        hint: fixHint,
        decisions: decisions,
      );
      if (handover.isNotEmpty) {
        input = '${input.trimRight()}\n\n$handover';
        handover = '';
      }

      final runner = ctx.stageRunner(role);
      final failureRunner = runner is CallFailureStageRunner ? runner : null;
      final before = _routeLabelOf(ctx, failureRunner, wp.index, role);
      String? exhaustedCause;
      if (failureRunner != null) {
        final active = failureRunner;
        active.rescueMode = failedRoutes.contains(before) ? kRescueOff : kRescueAuto;
        active.diagnoseExhausted = diagnosisMode == kRescueOff
            ? null
            : (request) async {
                final failedRoute = request.failedRoute?.label ?? before;
                final d = await _diagnose(
                  ctx,
                  wp,
                  request,
                  failedRoute,
                  _failedTail(ctx, request),
                  active,
                  usedPlan,
                );
                if (d == null) return null;
                active.recordDiagnosis(wp.index, failedRoute, d.cause);
                ctx.folder.writeArtifacts(ctx.blackboard);
                exhaustedCause = d.cause;
                return d.cause;
              };
      }

      Map<String, dynamic> json;
      int inputTokens;
      try {
        final result = await runner.execute(
          stage: 'implement',
          part: const ImplementPart(),
          input: input,
          files: selection.attachments,
          contextSections: selection.contextSections,
          tags: {'wp': wp.index, 'attempt': attempt},
        );
        json = result.json;
        inputTokens = result.usage.inputTokens;
      } on RunCancelled {
        rethrow;
      } on RescueRequested catch (request) {
        final failedRoute = request.failedRoute?.label ?? before;
        failedRoutes.add(failedRoute);
        final next = await _afterFailure(ctx, wp, request, failedRoute, failureRunner, diagnosisMode, usedPlan);
        routeAttempts.add(
          WpAttempt(
            route: failedRoute,
            outcome: kWpAttemptFailed,
            cause: next.cause,
            inputTokens: usageOfError(request.error)?.inputTokens ?? 0,
          ),
        );
        handover = next.handover;
        final nextRoute = _routeLabelOf(ctx, failureRunner, wp.index, role);
        ctx.emit(RunEventType.warning, {
          'message':
              'WP $label attempt $attempt: implement call failed on $failedRoute (${request.code}) - the next attempt '
              'runs on $nextRoute${handover.isEmpty ? '' : ' with a handover block'}',
          'wp': wp.index,
          'attempt': attempt,
          'route': failedRoute,
          'nextRoute': nextRoute,
          'cause': next.cause,
          'failedCall': request.failedCallFile,
        });
        continue;
      } catch (error) {
        if (ctx.cancel.isCancelled) rethrow;
        callFailed = true;
        routeAttempts.add(
          WpAttempt(
            route: _routeLabelOf(ctx, failureRunner, wp.index, role),
            outcome: kWpAttemptFailed,
            cause: exhaustedCause ?? CallFailureStageRunner.chainCauseOf(error) ?? '',
            inputTokens: usageOfError(error)?.inputTokens ?? 0,
          ),
        );
        stopReason = 'implement call failed: $error';
        ctx.emit(RunEventType.warning, {'message': 'WP $label attempt $attempt: $stopReason', 'wp': wp.index});
        break;
      }
      returned++;
      routeAttempts.add(
        WpAttempt(
          route: _routeLabelOf(ctx, failureRunner, wp.index, role),
          outcome: kWpAttemptRed,
          inputTokens: inputTokens,
        ),
      );

      final output = ImplementOutput.parse(json, wp: wp.index);
      summary = output.summary;
      for (final n in output.decisionNotes) {
        notes[n.id.trim()] = n;
      }
      final deleteRequests = [
        for (final d in output.deleteFiles)
          if (!deleted.contains(normalizeRelPath(d))) d,
      ];
      final applyReport = await applier.apply(
        output.files,
        deleteFiles: deleteRequests,
        ctx: ctx,
        eventData: {'wp': wp.index, 'attempt': attempt},
      );
      applied.addAll(applyReport.applied);
      skipped.addAll(applyReport.skipped);
      deleted.addAll(applyReport.deleted);
      for (final e in applyReport.pathsByProject.entries) {
        changedPaths.putIfAbsent(e.key, () => <String>{}).addAll(e.value);
      }
      touched.addAll(applyReport.touchedProjects);
      tasks.addAll(output.manualTasks);
      for (final d in output.newDependencies) {
        tasks.add(d.toManualTask(wp.index));
        final project = workspace.project(d.project);
        final manifest = project == null ? null : stacks[project.stack]?.manifest;
        recordFinding(
          ctx,
          GateFinding(
            source: 'manifest_change',
            severity: 'major',
            text:
                'manifest_change: WP $label imports ${d.package} (${d.scope}) in ${d.project}'
                '${d.reason.isEmpty ? '' : ' - ${d.reason}'}; manifests are edited by humans only - parked as a manual task',
            paths: [if (manifest != null) '${d.project}/$manifest'],
          ),
        );
      }
      for (final u in output.unchangedFiles) {
        final p = normalizeRelPath(u.path);
        if (p.isNotEmpty) unchanged[p] = UnchangedFile(path: p, reason: u.reason);
      }
      missing = missingOwnedFiles(
        wp,
        delivered: [for (final a in applied) a.path, ...deleted],
        unchanged: unchanged.keys,
      );
      if (missing.isNotEmpty) {
        ctx.emit(RunEventType.warning, {
          'message':
              'WP $label attempt $attempt: completeness check - ${missing.length} owned file(s) neither written '
              'nor listed as unchanged: ${missing.join(', ')}',
          'wp': wp.index,
          'attempt': attempt,
          'tool': kCompletenessTool,
          'code': kFileNotDeliveredCode,
          'missing': missing,
        });
      }

      reports = gates == null ? <GateReport>[] : await _runGates(ctx, gates, wp, label, touched, perWpGates);
      _persistAttempt(ctx, wp, fileTag, attempt, output, applyReport, reports, selection, missing);

      final redReports = reports.where((r) => r.isRed).toList();
      final envReports = reports.where((r) => r.status == GateStatus.env).toList();
      if (envReports.isNotEmpty) {
        stopReason = 'environment failure in ${envReports.map((r) => '${r.project}/${r.level}').join(', ')}';
        break;
      }
      final incomplete = missing.isNotEmpty;
      if (redReports.isEmpty && !incomplete) break;
      if (returned > fixAttempts) {
        stopReason = redReports.isEmpty
            ? 'fix attempts exhausted ($fixAttempts) with undelivered owned file(s): ${missing.join(', ')}'
            : 'fix attempts exhausted ($fixAttempts) with red gates';
        break;
      }
      final keys = {
        for (final r in redReports)
          for (final s in r.newSignatures) s.key,
        for (final s in completenessSignatures(missing)) s.key,
      };
      final decision = ctx.stopRules.recordFixRound(keys);
      if (decision.isStop) {
        final rule = decision == StopDecision.stopSameErrorTwice ? 'sameErrorTwice' : 'noProgressRounds';
        final mayAsk =
            decision == StopDecision.stopSameErrorTwice && ctx.bundle.run.stopRules.sameErrorTwice == 'escalate';
        if (mayAsk && await _askForOneMoreRound(ctx, wp, label, redReports, missing)) {
          ctx.stopRules.resetFixRounds();
          ctx.emit(RunEventType.stopRule, {
            'message': 'WP $label: $rule - a human chose one more fix round',
            'rule': rule,
            'decision': 'continue',
            'wp': wp.index,
          });
        } else {
          stopReason = 'stop rule $rule';
          ctx.emit(RunEventType.stopRule, {
            'message': 'WP $label: $rule - the fix loop stops',
            'rule': rule,
            'decision': 'stop',
            'wp': wp.index,
            'attempt': attempt,
            'newCount': keys.length,
          });
          break;
        }
      }
      gateOutput = [
        if (redReports.isNotEmpty) gateOutputForModel(redReports),
        if (incomplete) completenessOutputForModel(missing),
      ].join('\n\n');
    }

    final nothingChanged = applied.isEmpty && deleted.isEmpty && unchanged.isEmpty && wp.files.isNotEmpty;
    if (nothingChanged) stopReason ??= 'no file was written';
    final incomplete = !callFailed && missing.isNotEmpty;
    if (incomplete) stopReason ??= 'owned file(s) not delivered: ${missing.join(', ')}';
    final red =
        callFailed || reports.any((r) => r.isRed || r.status == GateStatus.env) || nothingChanged || incomplete;

    if (!red && routeAttempts.isNotEmpty && routeAttempts.last.outcome == kWpAttemptRed) {
      routeAttempts[routeAttempts.length - 1] = routeAttempts.last.withOutcome(kWpAttemptFinished);
    }
    final finishingRoute = red || routeAttempts.isEmpty ? '' : routeAttempts.last.route;

    final missingNotes = [
      for (final d in covered)
        if (!notes.containsKey(d.id.trim())) d.id,
    ];
    if (!callFailed && missingNotes.isNotEmpty) {
      ctx.emit(RunEventType.warning, {
        'message': 'WP $label: no decision note for covered decision(s) ${missingNotes.join(', ')}',
        'wp': wp.index,
        'missing': missingNotes,
      });
    }

    final committed = <String>[];
    final uncommitted = <String>[];
    final message = 'gantry(${ctx.folder.runId}): WP $label ${wp.title}';
    for (final p in touched.toList()..sort()) {
      try {
        final r = await _commit(ctx, p, message, changedPaths[p] ?? const <String>{});
        if (r.committed) committed.add(p);
        if (r.otherChanges.isNotEmpty) {
          uncommitted.addAll([for (final o in r.otherChanges) '$p/$o']);
          final shown = r.otherChanges.take(10).join(', ');
          final more = r.otherChanges.length > 10 ? ' (+${r.otherChanges.length - 10} more)' : '';
          ctx.emit(RunEventType.warning, {
            'message':
                'WP $label: ${r.otherChanges.length} change(s) in $p not written by the applier stay uncommitted: $shown$more',
            'project': p,
            'wp': wp.index,
            'uncommitted': r.otherChanges,
          });
        }
      } catch (error) {
        ctx.emit(RunEventType.warning, {'message': 'commit in $p failed: $error', 'project': p, 'wp': wp.index});
      }
    }

    final wpTasks = ManualTasks.dedupe([...tasks, ...ManualTasks.fromPlanWorkPackage(wp)]);
    ManualTasks.addToBlackboard(ctx.blackboard, wpTasks);

    final result = WpResult(
      index: wp.index,
      title: wp.title,
      applied: List.unmodifiable(applied),
      skipped: List.unmodifiable(skipped),
      gates: [for (final r in reports) r.toJson(includeTail: false)],
      summary: summary,
      red: red,
      attempts: attempt,
      stopReason: red ? stopReason : null,
      committedProjects: committed,
      manualTasks: wpTasks,
      decisionNotes: List.unmodifiable(notes.values),
      deleted: List.unmodifiable(deleted),
      uncommittedChanges: List.unmodifiable(uncommitted),
      unchangedFiles: List.unmodifiable(unchanged.values),
      missingFiles: List.unmodifiable(callFailed ? const <String>[] : missing),
      routeAttempts: List.unmodifiable(routeAttempts),
      finishingRoute: finishingRoute,
    );
    _storeResult(ctx, result);
    ctx.emit(red ? RunEventType.warning : RunEventType.info, {
      'message':
          'WP $label ${wp.title}: ${red ? 'RED' : 'green'} after $attempt attempt(s), '
          '${applied.length} file(s) written, ${deleted.length} deleted, ${skipped.length} skipped'
          '${unchanged.isEmpty ? '' : ', ${unchanged.length} listed unchanged'}'
          '${red && stopReason != null ? ' - $stopReason' : ''}',
      'wp': wp.index,
      'red': red,
      'committed': committed,
      'deleted': deleted,
      'routeAttempts': [for (final a in routeAttempts) a.toJson()],
      'finishingRoute': finishingRoute,
      if (unchanged.isNotEmpty) 'unchanged': [for (final u in unchanged.values) u.toJson()],
    });
    return result;
  }

  Future<CommitResult> _commit(StepContext ctx, String project, String message, Iterable<String> paths) async {
    final override = commit;
    if (override != null) return CommitResult(committed: await override(project, message));
    final sandbox = ctx.services.get<WorkspaceSandbox>();
    return sandbox.commitPaths(project, message, paths);
  }

  Future<List<GateReport>> _runGates(
    StepContext ctx,
    GateRunner gates,
    PlanWorkPackage wp,
    String label,
    Set<String> touched,
    List<String> perWpGates,
  ) async {
    final targets = <(String, String, String)>[];
    final seen = <String>{};
    void add(String project, String level, String gateLabel) {
      final spec = ctx.bundle.workspace.project(project);
      final stack = spec == null ? null : ctx.bundle.stackFor(spec);
      if (stack == null || !stack.hasGate(level)) return;
      if (seen.add('$project|$level')) targets.add((project, level, gateLabel));
    }

    for (final p in touched.toList()..sort()) {
      for (final level in perWpGates) {
        add(p, level, 'WP $label');
      }
    }
    for (final a in wp.acceptance) {
      if (a.isTest && a.project.isNotEmpty && a.command.isNotEmpty) {
        add(a.project, a.command, 'acceptance WP $label');
      }
    }
    final out = <GateReport>[];
    for (final t in targets) {
      ctx.cancel.throwIfCancelled();
      out.add(await gates.evaluate(t.$1, t.$2, label: t.$3));
    }
    return out;
  }

  Future<bool> _askForOneMoreRound(
    StepContext ctx,
    PlanWorkPackage wp,
    String label,
    List<GateReport> red,
    List<String> missing,
  ) async {
    final context = [
      if (red.isNotEmpty) gateOutputForModel(red),
      if (missing.isNotEmpty) completenessOutputForModel(missing),
    ].join('\n\n');
    final answer = await ctx.escalate(
      Escalation(
        escalationClass: EscalationClass.other,
        question: 'WP $label (${wp.title}) produced the same gate errors twice. One more fix round or stop?',
        context: context,
        options: const [
          EscalationOption(id: 'continue', label: 'Continue', consequence: 'one more fix round runs'),
          EscalationOption(id: 'stop', label: 'Stop', consequence: 'the WP ends red and is committed as is'),
        ],
        recommendation: 'stop',
      ),
    );
    return (answer.optionId ?? answer.text).trim().toLowerCase() == 'continue';
  }

  void _persistAttempt(
    StepContext ctx,
    PlanWorkPackage wp,
    String fileTag,
    int attempt,
    ImplementOutput output,
    ApplyReport applyReport,
    List<GateReport> reports,
    ContextSelection selection,
    List<String> missing,
  ) {
    ctx.folder.writeJson('wps/wp_${fileTag}_attempt_$attempt.json', {
      'wp': wp.index,
      'title': wp.title,
      'attempt': attempt,
      'context': selection.explanation,
      'fullFiles': selection.fullPaths,
      'summary': output.summary,
      'files': [
        for (final f in output.files) {'fileName': f.fileName, 'lines': f.lineCount},
      ],
      'manualTasks': [for (final t in output.manualTasks) t.toJson()],
      'newDependencies': [for (final d in output.newDependencies) d.toJson()],
      'decisionNotes': [for (final n in output.decisionNotes) n.toJson()],
      'deleteFiles': output.deleteFiles,
      'unchangedFiles': [for (final u in output.unchangedFiles) u.toJson()],
      'missing': missing,
      'apply': applyReport.toJson(),
      'gates': [for (final r in reports) r.toJson(includeTail: false)],
    });
  }

  void _storeResult(StepContext ctx, WpResult result) {
    final raw = ctx.blackboard[resultsKey];
    final list = <Object?>[
      if (raw is List)
        for (final e in raw)
          if (!(e is Map && e['index'] == result.index)) e,
      result.toJson(),
    ];
    int indexOf(Object? e) => e is Map && e['index'] is num ? (e['index'] as num).toInt() : 0;
    list.sort((a, b) => indexOf(a).compareTo(indexOf(b)));
    ctx.blackboard[resultsKey] = list;
    ctx.folder.writeArtifacts(ctx.blackboard);
  }
}
