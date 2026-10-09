import 'package:http/http.dart' as http;
import 'package:ohlhof_software_ai_core/providers.dart' show StructuredProvider, createProvider;
import 'package:ohlhof_software_ai_core/routing.dart';
import 'package:ohlhof_software_ai_core/usage.dart' show PriceTable;

import '../config/machine_config.dart';
import '../config/run_config.dart';
import '../events/redaction.dart';
import '../events/run_event.dart';
import '../events/run_folder.dart';
import 'stop_rules.dart';

/// Default output token budget per provider kind.
const Map<String, int> kDefaultMaxTokensByKind = {
  'anthropic': 128000,
  'openai': 128000,
  'gemini': 65536,
  'openai_compatible': 65536,
};

/// Cap of the input, system and raw response texts in calls/ records.
const int kCallRecordCapChars = 300000;

/// Cap of each context section in calls/ records.
const int kCallSectionCapChars = 100000;

/// [text] cut to [maxChars] with a truncation note.
String capText(String text, int maxChars) =>
    text.length <= maxChars ? text : '${text.substring(0, maxChars)}\n[... truncated ${text.length - maxChars} chars ...]';

/// The providers of [machine] whose API key is set in [env]; providers with
/// a missing key (or an invalid spec) are omitted with a warning. Keys are
/// never logged.
({Map<String, StructuredProvider> providers, List<String> warnings}) buildProviders(
  MachineConfig machine,
  Map<String, String> env, {
  http.Client? httpClient,
}) {
  final providers = <String, StructuredProvider>{};
  final warnings = <String>[];
  for (final spec in machine.providers.values) {
    final key = (env[spec.keyEnv] ?? '').trim();
    if (key.isEmpty) {
      warnings.add('provider "${spec.id}" omitted: environment variable ${spec.keyEnv} is not set');
      continue;
    }
    try {
      providers[spec.id] = createProvider(
        id: spec.id,
        kind: spec.kind,
        apiKey: key,
        baseUrl: spec.baseUrl,
        streaming: spec.streaming,
        httpClient: httpClient,
      );
    } on ArgumentError catch (error) {
      warnings.add('provider "${spec.id}" omitted: $error');
    }
  }
  return (providers: providers, warnings: warnings);
}

/// Resolves a role to provider/model/maxTokens from the run's routing
/// (`routing[role] ?? routing.default`).
class RunStageResolver implements StageConfigResolver {
  /// Creates a resolver.
  RunStageResolver(this.routing, this.machine);

  /// Role -> route of the run file.
  final Map<String, RouteSpec> routing;

  /// The machine (for the provider kind).
  final MachineConfig machine;

  /// The route of [role], falling back to `default`.
  RouteSpec? routeFor(String role) => routing[role] ?? routing['default'];

  /// The stage config of [role]; throws StateError without a route.
  StageConfig configFor(String role) {
    final route = routeFor(role);
    if (route == null) {
      throw StateError('no route for role "$role" and no default route in the run file');
    }
    final kind = machine.providers[route.providerId]?.kind;
    return StageConfig(providerId: route.providerId, model: route.model, maxTokens: kDefaultMaxTokensByKind[kind] ?? 0);
  }

  @override
  Future<StageConfig> resolve(String stage) async => configFor(stage);
}

/// Resolves every stage name to one fixed [role].
class FixedRoleResolver implements StageConfigResolver {
  /// Creates a resolver.
  FixedRoleResolver(this.inner, this.role);

  /// The run resolver.
  final RunStageResolver inner;

  /// The role all stages map to.
  final String role;

  @override
  Future<StageConfig> resolve(String stage) => inner.resolve(role);
}

/// Writes every AI call into the run trail: call_started / call_retry /
/// call_finished events, `calls/<seq>_<step>_<role>.json` records, cost
/// accounting and cost_update events.
class EventCallLogSink extends CallLogSink {
  /// Creates a sink.
  EventCallLogSink({
    required this.folder,
    required this.cost,
    required this.priceTable,
    Redactor? redactor,
    this.step = '-',
    required this.role,
    this.onCostUpdate,
    Set<String>? unpricedModels,
  }) : redactor = redactor ?? folder.redactor,
       _unpriced = unpricedModels ?? <String>{};

  /// The run folder.
  final RunFolder folder;

  /// The cost tracker.
  final CostTracker cost;

  /// Prices (core defaults merged with machine prices).
  final PriceTable priceTable;

  /// Applied to call records before writing.
  final Redactor redactor;

  /// Step type of the calls.
  final String step;

  /// Routed role of the calls.
  final String role;

  /// Called after every cost_update with the call's cost.
  final void Function(double callCostUsd)? onCostUpdate;

  final Set<String> _unpriced;

  static String _safe(String raw) {
    final s = raw.replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '-');
    return s.isEmpty ? '-' : s;
  }

  @override
  void onStarted(String stage, StageConfig c, Map<String, Object?> tags) {
    folder.append(RunEventType.callStarted, {
      'role': role,
      'stage': stage,
      'provider': c.providerId,
      'model': c.model,
      'maxTokens': c.maxTokens,
    }, step: step);
  }

  @override
  void onRetry(String stage, int attempt, Object error, Duration wait, Map<String, Object?> tags) {
    folder.append(RunEventType.callRetry, {
      'error': capText('$error', 2000),
      'role': role,
      'attempt': attempt,
      'waitMs': wait.inMilliseconds,
    }, step: step);
  }

  @override
  void onFinished(CallRecord r) {
    final usage = r.result.usage;
    final costUsd = priceTable.costUsd(usage);
    if (costUsd == null && (usage.inputTokens > 0 || usage.billableOutputTokens > 0) && _unpriced.add(usage.model)) {
      folder.append(RunEventType.warning, {
        'message': 'no price known for model "${usage.model}" - its calls count as \$0 against the cost fuse',
        'model': usage.model,
      }, step: step);
    }
    final file = 'calls/${folder.nextSeq.toString().padLeft(4, '0')}_${_safe(step)}_${_safe(role)}.json';
    folder.writeJson(file, redactor.redactJson(_record(r, costUsd)));
    folder.append(RunEventType.callFinished, {
      'role': role,
      'ok': true,
      'provider': r.config.providerId,
      'model': r.config.model,
      'attempts': r.attempts,
      'inputTokens': usage.inputTokens,
      'outputTokens': usage.outputTokens,
      'thoughtsTokens': usage.thoughtsTokens,
      'durationMs': usage.durationMs,
      'costUsd': costUsd,
      'file': file,
    }, step: step);
    final callCost = costUsd ?? 0;
    cost.add(callCost);
    folder.append(RunEventType.costUpdate, {
      'callCostUsd': callCost,
      'spentUsd': cost.spentUsd,
      'estimateUsd': cost.estimateUsd,
      'fuseLimitUsd': cost.fuseLimitUsd,
      'fuseTripped': cost.isFuseTripped,
    }, step: step);
    final callback = onCostUpdate;
    if (callback != null) callback(callCost);
  }

  @override
  void onFailed(String stage, StageConfig? c, Object error, int attempts, Map<String, Object?> tags) {
    folder.append(RunEventType.callFinished, {
      'error': capText('$error', 2000),
      'role': role,
      'ok': false,
      'provider': c?.providerId,
      'model': c?.model,
      'attempts': attempts,
    }, step: step);
  }

  Map<String, Object?> _record(CallRecord r, double? costUsd) {
    final request = r.request;
    return {
      'stage': r.stage,
      'step': step,
      'role': role,
      'provider': r.config.providerId,
      'model': r.config.model,
      'maxTokens': r.config.maxTokens,
      'attempts': r.attempts,
      'tags': {for (final e in r.tags.entries) e.key: '${e.value}'},
      'outputName': request.part.outputName,
      'system': capText(request.part.systemInstructions, kCallRecordCapChars),
      'input': capText(request.input, kCallRecordCapChars),
      'files': [
        for (final f in request.files) {'path': f.path, 'chars': f.content.length, 'readOnly': f.readOnly},
      ],
      'sections': [for (final s in request.contextSections) capText(s, kCallSectionCapChars)],
      'images': [
        for (final i in request.images)
          {'description': i.description, 'mimeType': i.mimeType, 'base64Chars': i.base64.length},
      ],
      'response': {'raw': capText(r.result.rawResponse, kCallRecordCapChars)},
      'usage': r.result.usage.toJson(),
      'costUsd': costUsd,
    };
  }
}
