import 'dart:io';

import 'package:ohlhof_software_ai_core/providers.dart' show StructuredProvider;
import 'package:ohlhof_software_ai_core/routing.dart' show StageRunner;
import 'package:ohlhof_software_ai_core/usage.dart' show PriceTable;

import '../config/config_bundle.dart';
import '../config/run_config.dart';
import '../events/redaction.dart';
import '../events/run_event.dart';
import '../events/run_folder.dart';
import '../notify/run_notifier.dart';
import 'ai_wiring.dart';
import 'artifact_keys.dart';
import 'cancel_token.dart';
import 'escalation.dart';
import 'run_state.dart';
import 'step_context.dart';
import 'step_factory.dart';
import 'stop_rules.dart';

/// The cost estimate of a run and how it was computed.
class RunCostEstimate {
  /// Creates an estimate.
  const RunCostEstimate({required this.usd, required this.notes, required this.warnings});

  /// Estimated dollars.
  final double usd;

  /// One line per estimated step (printed in REPORT.md).
  final List<String> notes;

  /// Roles without route or price (counted as \$0).
  final List<String> warnings;
}

String _k(int n) => n >= 1000 ? '${(n / 1000).toStringAsFixed(0)}k' : '$n';

/// The documented heuristic: investigate maxRounds x (40k in + 4k out);
/// implement per WP (plan WP count, 4 for derive) x (1 + fixAttempts) x
/// (contextBudget in + 30k out); triage 2 x (60k + 8k); review
/// (projects + 1) x (120k + 10k). Priced with the routed model per role;
/// an unknown price counts as \$0 with a warning.
RunCostEstimate estimateRunCost(ConfigBundle bundle, {PriceTable? priceTable}) {
  final table = priceTable ?? bundle.machine.priceTable;
  final resolver = RunStageResolver(bundle.run.routing, bundle.machine);
  final notes = <String>[];
  final warnings = <String>[];

  double price(String role, int calls, int inTokens, int outTokens, String label) {
    final route = resolver.routeFor(role);
    if (route == null) {
      warnings.add('no route for role $role - $label counted as \$0');
      notes.add('$label: no route - \$0');
      return 0;
    }
    final p = table.priceFor(route.model);
    if (p == null) {
      warnings.add('no price for model ${route.model} (role $role) - $label counted as \$0');
      notes.add('$label: $calls call(s) on ${route.label}, price unknown - \$0');
      return 0;
    }
    final usd = calls * (inTokens / 1e6 * p.inPerMTok + outTokens / 1e6 * p.outPerMTok);
    notes.add(
      '$label: $calls call(s) x (${_k(inTokens)} in + ${_k(outTokens)} out) on ${route.label} = ${formatUsd(usd, digits: 4)}',
    );
    return usd;
  }

  var usd = 0.0;
  for (final step in bundle.run.steps) {
    switch (step) {
      case InvestigateSpec s:
        usd += price('investigate', s.maxRounds, 40000, 4000, 'investigate (${s.maxRounds} rounds)');
      case ImplementSpec s:
        final wps = s.mode == 'plan' ? (bundle.plan?.workPackages.length ?? 0) : 4;
        final attempts = 1 + s.fixAttempts;
        usd += price('implement', wps * attempts, s.contextBudgetTokens, 30000, 'implement ($wps WP x $attempts attempts)');
      case TriageSpec():
        usd += price('triage', 2, 60000, 8000, 'triage');
      case ReviewSpec():
        final calls = bundle.workspace.projects.length + 1;
        usd += price('review', calls, 120000, 10000, 'review ($calls map/reduce calls)');
      case CaptureSpec() || GateSpec() || ReportSpec():
        break;
    }
  }
  return RunCostEstimate(usd: usd, notes: notes, warnings: warnings);
}

/// Step types whose earlier red results do not count once a later review step succeeded with green final gates.
const Set<String> _kRedIgnoredAfterAcceptedReview = {'implement', 'gate', 'triage'};

/// The final status of a run from its step results and blackboard, plus the
/// stop reason it implies (null when none): cancelled first; aborted or any
/// failed step is failed; a succeeded review (passed or accepted) with green
/// final gates is succeeded even after earlier red implement, gate or triage
/// results; other red outcomes or a red final gate are failed, except when the
/// only red step is a review a human stopped (blackboard `reviewNeedsChanges`)
/// and no final gate is red - then needs_changes.
({RunStatus status, String? reason}) computeRunStatus({
  required bool cancelled,
  required bool aborted,
  required List<StepResult> results,
  required Map<String, Object?> blackboard,
}) {
  if (cancelled) return (status: RunStatus.cancelled, reason: null);
  if (aborted || results.any((r) => r.status == StepStatus.failed.name)) {
    return (status: RunStatus.failed, reason: null);
  }
  final red = results.where((r) => r.status == StepStatus.red.name).toList();
  final gatesRed = blackboard['finalGatesRed'] == true;
  if (red.isNotEmpty && !gatesRed && blackboard[kReviewNeedsChangesKey] != true) {
    StepResult? review;
    for (final r in results) {
      if (r.type != 'review') continue;
      if (review == null || r.index > review.index) review = r;
    }
    final last = review;
    if (last != null &&
        last.status == StepStatus.succeeded.name &&
        red.every((r) => _kRedIgnoredAfterAcceptedReview.contains(r.type) && r.index < last.index)) {
      return (status: RunStatus.succeeded, reason: null);
    }
  }
  if (red.isNotEmpty || gatesRed) {
    final reviewOnly =
        !gatesRed && blackboard[kReviewNeedsChangesKey] == true && red.every((r) => r.type == 'review');
    if (reviewOnly) {
      return (status: RunStatus.needsChanges, reason: 'review findings left open by human choice (stop)');
    }
    return (status: RunStatus.failed, reason: 'red outcomes remain');
  }
  return (status: RunStatus.succeeded, reason: null);
}

/// Executes a run: prepares the run folder, runs the fixed steps with the
/// resumable state machine, applies stop rules (wall time, cost fuse),
/// escalates to humans and leaves the written trail. The engine imports no
/// HTTP server code.
class RunEngine {
  RunEngine._({
    required this.bundle,
    required this.registry,
    required this.services,
    required this.notifier,
    required this.hooks,
    required this.providers,
    required this.providerWarnings,
    required this.redactor,
    required this.escalationPollInterval,
    required this.cancelPollInterval,
    required this.listenSigint,
    required this.retrySleep,
  });

  /// Creates an engine with the required step factory [registry] the shell injects (a caller that only prepares
  /// run folders passes `UnregisteredStepFactory` explicitly). Without [providers] they are built from the machine
  /// and [env] (default: the process environment); tests inject fakes.
  factory RunEngine({
    required ConfigBundle bundle,
    required StepFactory registry,
    ServiceRegistry? services,
    RunNotifier? notifier,
    List<RunHook> hooks = const [],
    Map<String, StructuredProvider>? providers,
    Map<String, String>? env,
    Duration escalationPollInterval = const Duration(seconds: 2),
    Duration cancelPollInterval = const Duration(seconds: 2),
    bool listenSigint = false,
    Future<void> Function(Duration)? retrySleep,
  }) {
    final environment = env ?? Platform.environment;
    final built = providers != null
        ? (providers: Map<String, StructuredProvider>.unmodifiable(providers), warnings: const <String>[])
        : buildProviders(bundle.machine, environment);
    return RunEngine._(
      bundle: bundle,
      registry: registry,
      services: services ?? ServiceRegistry(),
      notifier: notifier ?? const NoOpRunNotifier(),
      hooks: List.unmodifiable(hooks),
      providers: built.providers,
      providerWarnings: built.warnings,
      redactor: Redactor.fromMachine(bundle.machine, environment),
      escalationPollInterval: escalationPollInterval,
      cancelPollInterval: cancelPollInterval,
      listenSigint: listenSigint,
      retrySleep: retrySleep,
    );
  }

  /// The loaded config.
  final ConfigBundle bundle;

  /// Step type -> implementation.
  final StepFactory registry;

  /// Services for steps.
  final ServiceRegistry services;

  /// The notifier.
  final RunNotifier notifier;

  /// Run hooks.
  final List<RunHook> hooks;

  /// Providers by machine provider id.
  final Map<String, StructuredProvider> providers;

  /// Providers omitted at build time.
  final List<String> providerWarnings;

  /// Applied to everything the run folder writes.
  final Redactor redactor;

  /// Answer polling interval.
  final Duration escalationPollInterval;

  /// cancel.request polling interval.
  final Duration cancelPollInterval;

  /// Whether Ctrl-C cancels (foreground runs).
  final bool listenSigint;

  /// Replaces the retry backoff sleep (tests).
  final Future<void> Function(Duration)? retrySleep;

  /// Creates the run folder (status queued), freezes the config copies,
  /// computes the estimate and persists state.json.
  Future<RunFolder> prepare(String home, {DateTime? now}) async {
    final run = bundle.run;
    final folder = await RunFolder.create(
      home: home,
      workspace: run.workspace,
      run: run.name,
      now: now,
      redactor: redactor,
    );
    folder.freeze(bundle.runFilePath, 'run.yaml');
    final plan = bundle.plan;
    if (plan != null) {
      folder.freeze(plan.file, plan.file.toLowerCase().endsWith('.json') ? 'plan.json' : 'plan.yaml');
    }
    folder.freeze(bundle.workspace.file, 'workspace.yaml');
    final estimate = estimateRunCost(bundle);
    final fuse = run.stopRules.costFuse;
    final state = RunState.fresh(
      runId: folder.runId,
      estimateUsd: estimate.usd,
      fuseMultiplier: CostTracker.initialMultiple(fuse),
      estimateNotes: estimate.notes,
      now: now,
    );
    folder.writeState(state);
    folder.append(RunEventType.info, {
      'message': 'run folder prepared',
      'estimateUsd': estimate.usd,
      'fuseMultiple': CostTracker.initialMultiple(fuse),
      'costFuse': fuse.label,
      'steps': [for (final s in run.steps) s.type],
    });
    for (final warning in estimate.warnings) {
      folder.append(RunEventType.warning, {'message': warning});
    }
    return folder;
  }

  bool _wallTimeExceeded(RunClock clock) => clock.activeMillis > bundle.machine.limits.maxRunWallTime.inMilliseconds;

  String _wallStop(StepContext ctx) {
    final limit = bundle.machine.limits.maxRunWallTime;
    ctx.emit(RunEventType.stopRule, {
      'message': 'active wall time exceeded maxRunWallTime (${limit.inMinutes} min)',
      'rule': 'maxRunWallTime',
      'decision': 'stop',
      'activeMillis': ctx.clock.activeMillis,
      'limitMillis': limit.inMilliseconds,
    });
    return 'stop rule: maxRunWallTime exceeded';
  }

  /// Executes (or resumes at state.currentStepIndex) the run in [folder]
  /// and returns its final status.
  Future<RunStatus> execute(RunFolder folder) async {
    final run = bundle.run;
    final fuse = run.stopRules.costFuse;
    final state = folder.readState() ??
        RunState.fresh(
          runId: folder.runId,
          estimateUsd: estimateRunCost(bundle).usd,
          fuseMultiplier: CostTracker.initialMultiple(fuse),
        );
    final fromStep = state.currentStepIndex;
    final resumed = fromStep > 0 || state.stepResults.isNotEmpty;
    final cost = CostTracker.forFuse(
      fuse,
      estimateUsd: state.estimateUsd,
      spentUsd: state.spentUsd,
      multiplier: state.fuseMultiplier,
    );
    final clock = RunClock(state.activeMillis);
    final cancel = CancelToken();
    final blackboard = folder.readArtifacts();
    final resolver = RunStageResolver(
      run.routing,
      bundle.machine,
      overrides: RunStageResolver.overridesFromLabels(folder.readRoutingOverrides()),
    );
    final priceTable = bundle.machine.priceTable;
    final unpriced = <String>{};
    var fuseWarned = false;
    late final StepContext ctx;

    StageRunner runnerFor(String role, String? step) {
      final sink = EventCallLogSink(
        folder: folder,
        cost: cost,
        priceTable: priceTable,
        redactor: redactor,
        step: step ?? '-',
        role: role,
        unpricedModels: unpriced,
        onCostUpdate: (_) {
          ctx.persistState();
          if (cost.isFuseTripped && !fuseWarned) {
            fuseWarned = true;
            folder.append(RunEventType.warning, {
              'message': 'cost fuse tripped mid-step - the escalation follows after the step',
              'spentUsd': cost.spentUsd,
              'limitUsd': cost.fuseLimitUsd,
            }, step: step);
          }
        },
      );
      return CallFailureStageRunner(
        runResolver: resolver,
        role: role,
        providers: providers,
        callSink: sink,
        escalate: (escalation) => ctx.escalate(escalation),
        isCancelled: () => cancel.isCancelled,
        sleep: retrySleep,
      );
    }

    ctx = StepContext(
      bundle: bundle,
      folder: folder,
      state: state,
      blackboard: blackboard,
      services: services,
      cancel: cancel,
      stopRules: StopRuleTracker(run.stopRules),
      cost: cost,
      escalations: EscalationStore(folder, pollInterval: escalationPollInterval),
      notifier: notifier,
      clock: clock,
      runnerFactory: runnerFor,
    );
    cancel.onCancel = (reason) => folder.append(
      RunEventType.cancelRequested,
      {'message': 'cancel requested: $reason', 'reason': reason},
      step: ctx.currentStepSpec?.type,
    );

    clock.resume();
    state.status = RunStatus.running;
    state.pid = pid;
    state.startedAt ??= DateTime.now().toUtc();
    state.waitingEscalationId = null;
    ctx.persistState();
    ctx.emit(RunEventType.runStarted, {
      'message': resumed ? 'resuming at step ${fromStep + 1}' : 'starting',
      'runId': folder.runId,
      'resumed': resumed,
      'fromStep': fromStep,
      'pid': pid,
      'steps': [for (final s in run.steps) s.type],
      'estimateUsd': cost.estimateUsd,
    });
    for (final warning in providerWarnings) {
      ctx.emit(RunEventType.warning, {'message': warning});
    }
    if (resolver.overrides.isNotEmpty) {
      ctx.emit(RunEventType.info, {
        'message': 'routing overrides from earlier answers: '
            '${resolver.overrideLabels.entries.map((e) => '${e.key} -> ${e.value}').join(', ')}',
        'overrides': resolver.overrideLabels,
      });
    }
    cancel.watch(cancelRequestPath: folder.cancelRequestPath, listenSigint: listenSigint, pollInterval: cancelPollInterval);

    var aborted = false;
    String? stopReason;
    var reportRan = false;
    var minimalReport = false;

    try {
      try {
        for (final hook in hooks) {
          await hook.beforeSteps(ctx);
        }
      } catch (error) {
        aborted = true;
        stopReason = 'beforeSteps hook failed: $error';
        ctx.emit(RunEventType.warning, {'message': stopReason});
      }

      try {
        for (var i = fromStep; i < run.steps.length; i++) {
          final spec = run.steps[i];
          final isReport = spec is ReportSpec;
          if (!aborted && !isReport) {
            if (cancel.isCancelled) {
              aborted = true;
              stopReason ??= 'cancelled: ${cancel.reason}';
            } else if (_wallTimeExceeded(clock)) {
              aborted = true;
              stopReason ??= _wallStop(ctx);
            }
          }
          if (aborted && !isReport) {
            _skip(ctx, i, spec, stopReason ?? 'run aborted');
            continue;
          }

          final outcome = await _runStep(ctx, i, spec);
          if (outcome.status == StepStatus.failed && !aborted) {
            aborted = true;
            stopReason ??= 'step ${spec.type} failed: ${outcome.note}';
          }
          if (isReport && outcome.status == StepStatus.succeeded) {
            reportRan = true;
            minimalReport = outcome.artifacts['reportIsMinimal'] == true;
          }
          if (!aborted && !cancel.isCancelled) {
            try {
              if (!await ctx.checkCostFuse()) {
                aborted = true;
                stopReason ??= 'stop rule: cost fuse (human chose stop)';
              }
            } on RunCancelled catch (error) {
              stopReason ??= 'cancelled: ${error.reason}';
            }
            if (!aborted && _wallTimeExceeded(clock)) {
              aborted = true;
              stopReason ??= _wallStop(ctx);
            }
          }
        }
      } catch (error, stack) {
        aborted = true;
        stopReason ??= 'engine error: $error';
        ctx.emit(RunEventType.warning, {'message': 'engine error: $error', 'stack': capText('$stack', 4000)});
      }
      ctx.currentStepSpec = null;

      final computed = computeRunStatus(
        cancelled: cancel.isCancelled,
        aborted: aborted,
        results: state.stepResults,
        blackboard: blackboard,
      );
      final finalStatus = computed.status;
      if (finalStatus == RunStatus.cancelled) {
        stopReason ??= 'cancelled: ${cancel.reason}';
      } else if (computed.reason != null) {
        stopReason ??= computed.reason;
      }

      clock.pause();
      state.status = finalStatus;
      state.waitingEscalationId = null;
      ctx.persistState();
      final summary = _summary(state, finalStatus, stopReason);

      for (final hook in hooks) {
        try {
          await hook.afterRun(ctx, finalStatus);
        } catch (error) {
          ctx.emit(RunEventType.warning, {'message': 'afterRun hook failed: $error'});
        }
      }
      if (finalStatus == RunStatus.succeeded || finalStatus == RunStatus.needsChanges) {
        await ctx.notify(NotifyKind.done, summary);
      } else if (finalStatus == RunStatus.failed) {
        await ctx.notify(NotifyKind.failed, summary);
      }
      ctx.emit(RunEventType.runFinished, {
        'summary': summary,
        'status': finalStatus.jsonName,
        'spentUsd': cost.spentUsd,
        'estimateUsd': cost.estimateUsd,
        'activeMillis': clock.activeMillis,
        'stopReason': stopReason,
      });
      if (!reportRan || minimalReport) folder.writeMinimalReport(state, summary);
      return finalStatus;
    } finally {
      await cancel.dispose();
    }
  }

  Future<StepOutcome> _runStep(StepContext ctx, int index, StepSpec spec) async {
    final started = DateTime.now().toUtc();
    ctx.currentStepSpec = spec;
    ctx.state.putStepResult(StepResult(index: index, type: spec.type, status: 'running', startedAt: started));
    ctx.persistState();
    ctx.emit(RunEventType.stepStarted, {'index': index, 'type': spec.type});

    StepOutcome outcome;
    try {
      outcome = await registry.create(spec).run(ctx);
    } on RunCancelled catch (error) {
      outcome = StepOutcome.failed('cancelled: ${error.reason}');
    } catch (error, stack) {
      outcome = StepOutcome.failed('step threw: $error');
      ctx.emit(RunEventType.warning, {'message': 'step ${spec.type} threw: $error', 'stack': capText('$stack', 4000)});
    }

    final finished = DateTime.now().toUtc();
    ctx.blackboard.addAll(outcome.artifacts);
    ctx.folder.writeArtifacts(ctx.blackboard);
    ctx.state.putStepResult(StepResult(
      index: index,
      type: spec.type,
      status: outcome.status.name,
      startedAt: started,
      finishedAt: finished,
      note: outcome.note,
    ));
    ctx.state.currentStepIndex = index + 1;
    ctx.persistState();
    ctx.emit(RunEventType.stepFinished, {
      'note': outcome.note,
      'index': index,
      'type': spec.type,
      'status': outcome.status.name,
      'durationMs': finished.difference(started).inMilliseconds,
    });
    ctx.currentStepSpec = null;
    return outcome;
  }

  void _skip(StepContext ctx, int index, StepSpec spec, String reason) {
    ctx.state.putStepResult(StepResult(index: index, type: spec.type, status: StepStatus.skipped.name, note: reason));
    ctx.state.currentStepIndex = index + 1;
    ctx.persistState();
    ctx.emit(RunEventType.stepFinished, {
      'note': reason,
      'index': index,
      'type': spec.type,
      'status': StepStatus.skipped.name,
    }, step: spec.type);
  }

  String _summary(RunState state, RunStatus status, String? reason) {
    final counts = <String, int>{};
    for (final r in state.stepResults) {
      counts[r.status] = (counts[r.status] ?? 0) + 1;
    }
    final parts = [for (final e in counts.entries) '${e.value} ${e.key}'].join(', ');
    return '${status.jsonName}: ${state.stepResults.length}/${bundle.run.steps.length} steps ($parts); '
        'spent ${formatUsd(state.spentUsd)} of an estimated ${formatUsd(state.estimateUsd)}'
        '${reason == null ? '' : '; $reason'}';
  }
}
