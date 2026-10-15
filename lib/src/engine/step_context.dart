import 'package:ohlhof_software_ai_core/routing.dart' show StageRunner;

import '../config/config_bundle.dart';
import '../config/run_config.dart';
import '../config/validation.dart' show RunDecision;
import '../events/run_event.dart';
import '../events/run_folder.dart';
import '../notify/run_notifier.dart';
import 'ai_wiring.dart' show CallFailureStageRunner, RunStageResolver, kWpRouteCausesKey;
import 'cancel_token.dart';
import 'escalation.dart';
import 'run_state.dart';
import 'stop_rules.dart';

/// The outcome class of one step.
enum StepStatus {
  /// The step did what it was asked.
  succeeded,

  /// The step finished but left red findings (later steps handle them).
  red,

  /// The step failed; remaining steps are skipped except a report step.
  failed,

  /// The step did not run.
  skipped,
}

/// What a step returns to the engine.
class StepOutcome {
  /// Creates an outcome.
  const StepOutcome(this.status, {this.note = '', this.artifacts = const {}});

  /// A succeeded outcome.
  const StepOutcome.succeeded({this.note = '', this.artifacts = const {}}) : status = StepStatus.succeeded;

  /// A red outcome.
  const StepOutcome.red(this.note, {this.artifacts = const {}}) : status = StepStatus.red;

  /// A failed outcome.
  const StepOutcome.failed(this.note, {this.artifacts = const {}}) : status = StepStatus.failed;

  /// A skipped outcome.
  const StepOutcome.skipped(this.note, {this.artifacts = const {}}) : status = StepStatus.skipped;

  /// The status.
  final StepStatus status;

  /// Short note for state.json and the report.
  final String note;

  /// Values merged into the blackboard (artifacts.json).
  final Map<String, Object?> artifacts;
}

/// One executable step of the fixed vocabulary.
abstract class RunStep {
  /// The step type (one of kStepTypes).
  String get type;

  /// Runs the step.
  Future<StepOutcome> run(StepContext ctx);
}

/// Type-keyed services (sandbox, gate runner, wp executor, ...) that later
/// work packages register without touching the engine.
class ServiceRegistry {
  final Map<Type, Object> _services = <Type, Object>{};

  /// Registers [service] under its type [T] (replacing an earlier one).
  void register<T extends Object>(T service) => _services[T] = service;

  /// The service of type [T]; throws StateError when none is registered.
  T get<T extends Object>() {
    final service = _services[T];
    if (service == null) throw StateError('no service of type $T is registered');
    return service as T;
  }

  /// The service of type [T], or null.
  T? maybe<T extends Object>() => _services[T] as T?;

  /// True when a service of type [T] is registered.
  bool has<T extends Object>() => _services.containsKey(T);
}

/// Run-level hooks with no-op defaults.
abstract class RunHook {
  /// Const constructor for subclasses.
  const RunHook();

  /// Called before the first step of every execution (also on resume).
  Future<void> beforeSteps(StepContext ctx) async {}

  /// Called after the final status is known.
  Future<void> afterRun(StepContext ctx, RunStatus status) async {}
}

/// Everything a step can use: config, run folder, state, blackboard,
/// services, cancellation, stop rules, cost, AI runners and escalations.
class StepContext {
  /// Creates a context (the engine does this).
  StepContext({
    required this.bundle,
    required this.folder,
    required this.state,
    required this.blackboard,
    required this.services,
    required this.cancel,
    required this.stopRules,
    required this.cost,
    required this.escalations,
    required this.notifier,
    required this.clock,
    required this._runnerFactory,
  });

  /// The loaded config.
  final ConfigBundle bundle;

  /// The run folder.
  final RunFolder folder;

  /// The live run state.
  final RunState state;

  /// Step blackboard (persisted to artifacts.json after every step).
  final Map<String, Object?> blackboard;

  /// Registered services.
  final ServiceRegistry services;

  /// Cancellation.
  final CancelToken cancel;

  /// Loop stop-rule bookkeeping.
  final StopRuleTracker stopRules;

  /// Cost against the estimate.
  final CostTracker cost;

  /// Escalations of the run.
  final EscalationStore escalations;

  /// The notifier.
  final RunNotifier notifier;

  /// Active-time clock.
  final RunClock clock;

  final StageRunner Function(String role, String? step) _runnerFactory;

  /// The step being executed (null outside steps).
  StepSpec? currentStepSpec;

  /// The binding decisions of the run: run file decisions first, then the
  /// decisions recorded from human answers (duplicate ids dropped).
  List<RunDecision> get decisions => state.mergedDecisions(bundle.run.decisions);

  /// A StageRunner routed for [role]; every call lands in events.jsonl and
  /// calls/. A call_failure runner gets the routing overrides persisted in
  /// the run state (run-wide and per WP), the fallback chains of the run file
  /// and the per-WP route causes of the blackboard, and persists new routes there.
  StageRunner stageRunner(String role) {
    final runner = _runnerFactory(role, currentStepSpec?.type);
    if (runner is CallFailureStageRunner) {
      runner.runResolver
        ..seedLabels(run: state.routeOverrides, wp: state.wpRouteOverrides)
        ..fallback = bundle.run.fallback;
      runner.onRoutesChanged = _persistRoutes;
      runner.routeCauses = _wpRouteCauses();
    }
    return runner;
  }

  Map<String, Map<String, String>> _wpRouteCauses() {
    final raw = blackboard[kWpRouteCausesKey];
    if (raw is Map<String, Map<String, String>>) return raw;
    final out = <String, Map<String, String>>{};
    if (raw is Map) {
      for (final e in raw.entries) {
        final v = e.value;
        if (v is Map) out['${e.key}'] = {for (final c in v.entries) '${c.key}': '${c.value}'};
      }
    }
    blackboard[kWpRouteCausesKey] = out;
    return out;
  }

  void _persistRoutes(RunStageResolver resolver) {
    state.routeOverrides
      ..clear()
      ..addAll(resolver.overrideLabels);
    state.wpRouteOverrides
      ..clear()
      ..addAll(resolver.wpOverrideLabels);
    persistState();
    folder.writeArtifacts(blackboard);
  }

  /// Appends an event (step defaults to the current step).
  RunEvent emit(String type, Map<String, Object?> data, {String? step}) =>
      folder.append(type, data, step: step ?? currentStepSpec?.type);

  /// Syncs active time and cost into the state and writes state.json.
  void persistState() {
    state.activeMillis = clock.activeMillis;
    state.spentUsd = cost.spentUsd;
    state.estimateUsd = cost.estimateUsd;
    state.fuseMultiplier = cost.multiplier;
    state.updatedAt = DateTime.now().toUtc();
    folder.writeState(state);
  }

  /// Sends [kind] when the run file lists it; notifier errors become warnings.
  Future<void> notify(String kind, String summary) async {
    if (!bundle.run.notify.contains(kind)) return;
    try {
      await notifier.notify(kind, state, summary);
    } catch (error) {
      emit(RunEventType.warning, {'message': 'notifier failed for $kind: $error'});
    }
  }

  /// Hands [escalation] to a human and waits for the answer: status
  /// waiting_human (active time paused), needs_you notification, polling
  /// answers/, then running again. A known signature returns its stored
  /// answer without asking. Every answer with text (fresh or reused) is
  /// recorded once per escalation id as an answer decision `aN` and the
  /// state is persisted. Throws [RunCancelled] when cancelled while waiting.
  Future<EscalationAnswer> escalate(Escalation escalation) async {
    cancel.throwIfCancelled();
    final signature = escalation.signature.trim();
    if (signature.isNotEmpty) {
      final known = escalations.answerForSignature(signature);
      if (known != null) {
        emit(RunEventType.answer, {
          'message': 'reused the stored answer for signature $signature',
          'escalationId': known.escalationId,
          'optionId': known.optionId,
          'text': known.text,
          'signature': signature,
          'reused': true,
        });
        final id = known.escalationId.trim().isNotEmpty ? known.escalationId.trim() : 'signature:$signature';
        _recordAnswerDecision(escalation, id, known);
        return known;
      }
    }

    final stored = escalations.write(escalation, step: currentStepSpec?.type);
    emit(RunEventType.escalation, {
      'question': stored.question,
      'escalationId': stored.id,
      'escalationClass': stored.escalationClass,
      'options': [for (final o in stored.options) o.id],
      'recommendation': stored.recommendation,
      'signature': signature,
      'file': 'escalations/${stored.id}.md',
    });

    clock.pause();
    state.status = RunStatus.waitingHuman;
    state.waitingEscalationId = stored.id;
    persistState();
    await notify(
      NotifyKind.needsYou,
      'Escalation ${stored.id} (${stored.escalationClass}): ${stored.question}',
    );

    final answer = await escalations.waitForAnswer(stored.id, cancel: cancel);
    clock.resume();
    state.status = RunStatus.running;
    state.waitingEscalationId = null;
    persistState();
    if (answer == null) {
      throw RunCancelled(cancel.reason ?? 'cancelled while waiting for ${stored.id}');
    }
    if (signature.isNotEmpty) escalations.rememberSignature(signature, answer);
    emit(RunEventType.answer, {
      'message': 'answered ${stored.id}',
      'escalationId': stored.id,
      'optionId': answer.optionId,
      'text': answer.text,
      'signature': signature,
      'reused': false,
    });
    _recordAnswerDecision(stored, stored.id, answer);
    return answer;
  }

  /// Records [answer] to [escalation] as an answer decision (deduped by
  /// [escalationId], nothing for an empty text) and persists the state when
  /// a new decision was added.
  void _recordAnswerDecision(Escalation escalation, String escalationId, EscalationAnswer answer) {
    final before = state.decisions.length;
    final decision = state.recordAnswerDecision(
      escalationClass: escalation.escalationClass,
      escalationId: escalationId,
      question: escalation.question,
      optionId: answer.optionId,
      text: answer.text,
    );
    if (decision == null || state.decisions.length == before) return;
    emit(RunEventType.info, {
      'message': 'recorded answer decision ${decision.id} from $escalationId',
      'decisionId': decision.id,
      'escalationId': escalationId,
    });
    persistState();
  }

  /// Escalates while the cost fuse is tripped: `continue` raises the fuse to
  /// the next multiple (of the estimate, or of the USD cap), anything else
  /// stops. Returns false when the run must stop. Throws [RunCancelled] when
  /// cancelled while waiting.
  Future<bool> checkCostFuse() async {
    while (cost.isFuseTripped) {
      final multiple = cost.multiplier.toStringAsFixed(1);
      final usdCap = cost.isUsdCap;
      final limitLabel = usdCap ? 'the cap of ${formatUsd(cost.fuseLimitUsd)}' : '${multiple}x estimate';
      emit(RunEventType.stopRule, {
        'message': 'cost fuse tripped: ${formatUsd(cost.spentUsd)} > $limitLabel',
        'rule': 'cost_fuse',
        'decision': 'escalate',
        'spentUsd': cost.spentUsd,
        'estimateUsd': cost.estimateUsd,
        'multiplier': cost.multiplier,
        'limitUsd': cost.fuseLimitUsd,
        'capUsd': cost.capUsd,
      });
      final context = StringBuffer()
        ..writeln(
          usdCap
              ? 'Spent ${formatUsd(cost.spentUsd)} against an absolute cap of ${formatUsd(cost.fuseLimitUsd)} '
                    '(estimate ${formatUsd(cost.estimateUsd)}).'
              : 'Spent ${formatUsd(cost.spentUsd)} against an estimate of ${formatUsd(cost.estimateUsd)} '
                    '(fuse at ${multiple}x = ${formatUsd(cost.fuseLimitUsd)}).',
        )
        ..writeln()
        ..writeln('Estimate heuristic:');
      for (final note in state.estimateNotes) {
        context.writeln('- $note');
      }
      final answer = await escalate(
        Escalation(
          escalationClass: EscalationClass.costFuse,
          question: usdCap
              ? 'The run spent ${formatUsd(cost.spentUsd)}, more than its cost cap of ${formatUsd(cost.fuseLimitUsd)}. '
                    'Continue to the next multiple of the cap or stop the run?'
              : 'The run spent ${formatUsd(cost.spentUsd)}, more than ${multiple}x the estimate. '
                    'Continue to the next multiple or stop the run?',
          context: context.toString(),
          options: [
            EscalationOption(
              id: 'continue',
              label: 'Continue',
              consequence: usdCap
                  ? 'the cap moves to the next multiple of the configured USD cap'
                  : 'the fuse moves to the next multiple of the estimate',
            ),
            const EscalationOption(
              id: 'stop',
              label: 'Stop',
              consequence: 'remaining steps are skipped (a report step still runs)',
            ),
          ],
          recommendation: 'stop',
          signature: usdCap ? 'cost_fuse_usd:${cost.fuseLimitUsd.toStringAsFixed(2)}' : 'cost_fuse:$multiple',
        ),
      );
      final choice = (answer.optionId ?? answer.text).trim().toLowerCase();
      if (choice != 'continue') {
        emit(RunEventType.stopRule, {
          'message': 'cost fuse: stop',
          'rule': 'cost_fuse',
          'decision': 'stop',
          'spentUsd': cost.spentUsd,
        });
        return false;
      }
      final raised = cost.raiseFuse();
      emit(RunEventType.stopRule, {
        'message': usdCap
            ? 'cost fuse raised to ${formatUsd(cost.fuseLimitUsd)} (${raised.toStringAsFixed(1)}x the cap)'
            : 'cost fuse raised to ${raised.toStringAsFixed(1)}x',
        'rule': 'cost_fuse',
        'decision': 'continue',
        'multiplier': raised,
        'limitUsd': cost.fuseLimitUsd,
      });
      persistState();
    }
    return true;
  }
}
