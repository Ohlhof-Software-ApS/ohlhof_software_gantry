import 'dart:async';

import 'package:http/http.dart' as http;
import 'package:ohlhof_software_ai_core/call.dart';
import 'package:ohlhof_software_ai_core/failures.dart';
import 'package:ohlhof_software_ai_core/providers.dart'
    show StructuredProvider, createProvider, kOutputDegenerateCode;
import 'package:ohlhof_software_ai_core/routing.dart';
import 'package:ohlhof_software_ai_core/usage.dart' show CallUsage, PriceTable;

import '../config/machine_config.dart';
import '../config/model_profile.dart' show ModelProfile, kBudgetRoles;
import '../config/run_config.dart';
import '../context/token_estimate.dart';
import '../events/redaction.dart';
import '../events/run_event.dart';
import '../events/run_folder.dart';
import 'cancel_token.dart';
import 'escalation.dart';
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

/// Chars of the raw provider response kept in a FAILED call record (the tail).
const int kFailedRawTailChars = 4000;

/// Chars of the raw provider response kept in a FAILED record of the implement role (the rescue reads it).
const int kImplementFailedRawTailChars = 12000;

/// The stage whose WP calls walk the implement fallback chain (fix attempts included).
const String kRescuableStage = 'implement';

/// Why a FAILED call record carries no usage: the provider reported none on the failure.
const String kUsageNotReportedNote = 'not reported by the provider';

/// Former name of [kUsageNotReportedNote], kept for existing callers.
const String kUsageNotExposedNote = kUsageNotReportedNote;

/// Separator between provider id and model in the key of a route-specific provider instance.
const String kRouteProviderSeparator = '@';

/// Blackboard key of the per-WP route causes: wp index, then route label, then cause.
const String kWpRouteCausesKey = 'wpRouteCauses';

/// Call tag that makes a call rethrow its failure without chain walk and without escalation.
const String kNoEscalateTag = 'noEscalate';

/// Call tag and call event key set to true when the call runs on a route from a fallback chain walk.
const String kFallbackTag = 'fallback';

/// The summary that starts the call_failure question when every route of a WP's chain failed.
const String kAllRoutesFailedSummary = 'all routes failed: likely a scoping problem (WP too large or under-specified)';

/// The detailsCode of a call refused by the preflight because its estimated input exceeds the route limit.
const String kRequestTooLargeCode = 'REQUEST_TOO_LARGE';

/// [text] cut to [maxChars] with a truncation note.
String capText(String text, int maxChars) =>
    text.length <= maxChars ? text : '${text.substring(0, maxChars)}\n[... truncated ${text.length - maxChars} chars ...]';

/// The provider map key of the route-specific instance of [providerId] for [model] (`providerId@model`).
String routeProviderKey(String providerId, String model) => '$providerId$kRouteProviderSeparator$model';

/// The machine provider id of a provider map key (a route-specific key loses its model part).
String baseProviderIdOf(String key) {
  final i = key.indexOf(kRouteProviderSeparator);
  return i < 0 ? key : key.substring(0, i);
}

/// The exact-route model profiles of [machine] that set a watchdog (they need their own provider instance).
Iterable<({String providerId, String model, ModelProfile profile})> routeWatchdogProfiles(MachineConfig machine) sync* {
  for (final e in machine.models.entries) {
    final idx = e.key.indexOf(':');
    if (idx <= 0 || e.value.watchdog == null) continue;
    final providerId = e.key.substring(0, idx).trim();
    final model = e.key.substring(idx + 1).trim();
    if (providerId.isEmpty || model.isEmpty) continue;
    yield (providerId: providerId, model: model, profile: e.value);
  }
}

/// The provider map key [route] runs on: its route-specific instance when an exact-route profile sets a watchdog, else the provider id.
String providerKeyForRoute(MachineConfig machine, RouteSpec route) {
  final profile = machine.models['${route.providerId}:${route.model}'];
  if (profile == null || profile.watchdog == null) return route.providerId;
  return routeProviderKey(route.providerId, route.model);
}

/// [providers] plus an alias (the provider-default instance) for every route-specific key [machine] needs that is missing (injected providers).
Map<String, StructuredProvider> withRouteProviderAliases(
  Map<String, StructuredProvider> providers,
  MachineConfig machine,
) {
  final out = Map<String, StructuredProvider>.of(providers);
  for (final r in routeWatchdogProfiles(machine)) {
    final key = routeProviderKey(r.providerId, r.model);
    final base = providers[r.providerId];
    if (base != null && !out.containsKey(key)) out[key] = base;
  }
  return out;
}

/// The providers of [machine] whose API key is set in [env]; providers with
/// a missing key (or an invalid spec) are omitted with a warning. Each
/// provider gets the watchdog of its provider-default model profile (null
/// keeps the core default); every exact-route profile with a watchdog gets
/// its own instance under `routeProviderKey`. Keys are never logged.
({Map<String, StructuredProvider> providers, List<String> warnings}) buildProviders(
  MachineConfig machine,
  Map<String, String> env, {
  http.Client? httpClient,
}) {
  final providers = <String, StructuredProvider>{};
  final apiKeys = <String, String>{};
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
        watchdog: machine.models[spec.id]?.streamWatchdog,
      );
      apiKeys[spec.id] = key;
    } on ArgumentError catch (error) {
      warnings.add('provider "${spec.id}" omitted: $error');
    }
  }
  for (final r in routeWatchdogProfiles(machine)) {
    final spec = machine.providers[r.providerId];
    final key = apiKeys[r.providerId];
    if (spec == null || key == null) continue;
    try {
      providers[routeProviderKey(r.providerId, r.model)] = createProvider(
        id: spec.id,
        kind: spec.kind,
        apiKey: key,
        baseUrl: spec.baseUrl,
        streaming: spec.streaming,
        httpClient: httpClient,
        watchdog: r.profile.streamWatchdog,
      );
    } on ArgumentError catch (error) {
      warnings.add('route "${r.providerId}:${r.model}" keeps the provider default watchdog: $error');
    }
  }
  return (providers: providers, warnings: warnings);
}

/// Resolves a role to provider/model/maxTokens/extraBody from the run's routing
/// (`wpOverrides[role#wp] ?? overrides[role] ?? routing[role]`, then for a role
/// in `kInheritedRoutingRoles` without an own entry the route of its parent
/// role, else `routing.default`) and the machine's model profiles; also holds
/// the fallback chains of the run file.
class RunStageResolver implements StageConfigResolver {
  /// Creates a resolver; [overrides] are run-wide reroutes, [wpOverrides] WP-scoped reroutes, [fallback] the `routing.fallback` lists.
  RunStageResolver(
    this.routing,
    this.machine, {
    Map<String, RouteSpec>? overrides,
    Map<String, RouteSpec>? wpOverrides,
    Map<String, List<RouteSpec>>? fallback,
  }) : overrides = overrides ?? <String, RouteSpec>{},
       wpOverrides = wpOverrides ?? <String, RouteSpec>{},
       fallback = fallback ?? const <String, List<RouteSpec>>{};

  static final RegExp _routePattern = RegExp(r'([A-Za-z0-9._-]+):(\S+)');

  /// Separator between role and WP index in a WP override key (`implement#3`).
  static const String wpKeySeparator = '#';

  /// Role -> route of the run file.
  final Map<String, RouteSpec> routing;

  /// The machine (provider kind and model profiles).
  final MachineConfig machine;

  /// Role -> route chosen by a human for the rest of the run (mutable).
  final Map<String, RouteSpec> overrides;

  /// `role#wp` -> route chosen by a human or the chain walk for one work package only (mutable).
  final Map<String, RouteSpec> wpOverrides;

  /// Role (or `default`) -> ordered fallback routes after the primary route (set by the step context).
  Map<String, List<RouteSpec>> fallback;

  /// The WP override key of [role] and work package [wp] (`role#wp`).
  static String wpKey(String role, int wp) => '$role$wpKeySeparator$wp';

  static RouteSpec _as(String role, RouteSpec r) => RouteSpec(role: role, providerId: r.providerId, model: r.model);

  /// The route of [role]: the override of work package [wp] first, then the run-wide override, the run file; a role
  /// that inherits another role (derive, fix) without an own entry then resolves like that role (its overrides
  /// included) and the route is re-labelled to [role]; `default` last.
  RouteSpec? routeFor(String role, {int? wp}) {
    if (wp != null) {
      final scoped = wpOverrides[wpKey(role, wp)];
      if (scoped != null) return scoped;
    }
    final own = overrides[role] ?? routing[role];
    if (own != null) return own;
    final parent = kInheritedRoutingRoles[role];
    if (parent != null) {
      final inherited = routeFor(parent, wp: wp);
      return inherited == null ? null : _as(role, inherited);
    }
    return routing['default'];
  }

  RouteSpec? _fileRouteFor(String role) {
    final own = routing[role];
    if (own != null) return own;
    final parent = kInheritedRoutingRoles[role];
    return parent != null ? _fileRouteFor(parent) : routing['default'];
  }

  /// The ordered chain of [role]: its run-file primary route, then its fallback routes (own list, else the
  /// `default` list when the role inherits its primary route); entries equal to the primary or duplicated are
  /// dropped, every entry carries [role]. A role that inherits another role (derive, fix) without an own routing
  /// entry and without an own list uses the chain of that role. Length 1 means no chain; empty without any route.
  List<RouteSpec> chainFor(String role) {
    final parent = kInheritedRoutingRoles[role];
    final own = fallback[role];
    if (parent != null && !routing.containsKey(role) && own == null) {
      return [for (final r in chainFor(parent)) _as(role, r)];
    }
    final primary = _fileRouteFor(role);
    if (primary == null) return const <RouteSpec>[];
    final List<RouteSpec> extra;
    if (own != null) {
      extra = own;
    } else if (role != 'default' && !routing.containsKey(role)) {
      extra = fallback['default'] ?? const <RouteSpec>[];
    } else {
      extra = const <RouteSpec>[];
    }
    final seen = <String>{primary.label};
    return [
      _as(role, primary),
      for (final r in extra)
        if (seen.add(r.label)) _as(role, r),
    ];
  }

  /// The chain entry of [role] after [current] (matched by label); null when [current] is last or not in the chain.
  RouteSpec? nextInChain(String role, RouteSpec current) {
    final chain = chainFor(role);
    final i = chain.indexWhere((r) => r.label == current.label);
    if (i < 0 || i + 1 >= chain.length) return null;
    return chain[i + 1];
  }

  /// Switches [RouteSpec.role] to [route] for the rest of the run.
  void setOverride(RouteSpec route) => overrides[route.role] = route;

  /// Switches [RouteSpec.role] to [route] for work package [wp] only.
  void setWpOverride(RouteSpec route, int wp) => wpOverrides[wpKey(route.role, wp)] = route;

  /// The overrides as role -> `providerId:model` (persisted in the run folder).
  Map<String, String> get overrideLabels => {for (final e in overrides.entries) e.key: e.value.label};

  /// The WP overrides as `role#wp` -> `providerId:model` (persisted in the run state).
  Map<String, String> get wpOverrideLabels => {for (final e in wpOverrides.entries) e.key: e.value.label};

  /// The first `providerId:model` token of [text] as a route of [role], or null.
  static RouteSpec? parseRoute(String role, String text) {
    final m = _routePattern.firstMatch(text.trim());
    if (m == null) return null;
    return RouteSpec(role: role, providerId: m.group(1)!, model: m.group(2)!);
  }

  /// Parses persisted role -> `providerId:model` labels (invalid entries are dropped).
  static Map<String, RouteSpec> overridesFromLabels(Map<String, String> labels) {
    final out = <String, RouteSpec>{};
    for (final e in labels.entries) {
      final route = parseRoute(e.key, e.value);
      if (route != null) out[e.key] = route;
    }
    return out;
  }

  /// Parses persisted `role#wp` -> `providerId:model` labels (invalid keys or routes are dropped).
  static Map<String, RouteSpec> wpOverridesFromLabels(Map<String, String> labels) {
    final out = <String, RouteSpec>{};
    for (final e in labels.entries) {
      final idx = e.key.lastIndexOf(wpKeySeparator);
      if (idx <= 0) continue;
      final role = e.key.substring(0, idx).trim();
      final wp = int.tryParse(e.key.substring(idx + 1).trim());
      if (role.isEmpty || wp == null) continue;
      final route = parseRoute(role, e.value);
      if (route != null) out[wpKey(role, wp)] = route;
    }
    return out;
  }

  /// Adds persisted [run] and [wp] labels that are not known yet (live overrides win).
  void seedLabels({Map<String, String> run = const {}, Map<String, String> wp = const {}}) {
    for (final e in overridesFromLabels(run).entries) {
      overrides.putIfAbsent(e.key, () => e.value);
    }
    for (final e in wpOverridesFromLabels(wp).entries) {
      wpOverrides.putIfAbsent(e.key, () => e.value);
    }
  }

  /// The stage config of routing [role] (for work package [wp], or on the
  /// explicit [route]): the provider key of the route (its route-specific
  /// instance when an exact-route profile sets a watchdog), maxTokens from
  /// the route profile's maxOutputTokens (else the provider-kind default),
  /// extraBody from the profile for [profileRole] (default: the inherited
  /// role of [role] for derive and fix, else [role]; role entry merged over
  /// default); throws StateError without a route.
  StageConfig configFor(String role, {String? profileRole, int? wp, RouteSpec? route}) {
    final resolved = route ?? routeFor(role, wp: wp);
    if (resolved == null) {
      throw StateError('no route for role "$role" and no default route in the run file');
    }
    final kind = machine.providers[resolved.providerId]?.kind;
    final profile = machine.profileFor(resolved.label);
    return StageConfig(
      providerId: providerKeyForRoute(machine, resolved),
      model: resolved.model,
      maxTokens: profile.maxOutputTokens ?? kDefaultMaxTokensByKind[kind] ?? 0,
      extraBody: profile.extraBodyFor(profileRole ?? kInheritedRoutingRoles[role] ?? role),
    );
  }

  @override
  Future<StageConfig> resolve(String stage) async => configFor(stage);
}

/// Resolves every stage name to one fixed routing [role]; a stage named after
/// a budget role that is no routing role (derive_skeleton, derive_details)
/// uses that name as its profile role for the extraBody lookup.
class FixedRoleResolver implements StageConfigResolver {
  /// Creates a resolver.
  FixedRoleResolver(this.inner, this.role);

  /// The run resolver.
  final RunStageResolver inner;

  /// The role all stages map to.
  final String role;

  /// The work package of the next resolved call (null outside a work package).
  int? wp;

  /// A route for the next resolved call only (a reroute_wp or a one-shot fallback outside a work package); null uses the routing.
  RouteSpec? callRoute;

  /// The profile role of [stage]: the stage itself for a budget role that is no routing role, else the inherited
  /// role of [role] (implement for derive and fix), else [role].
  String profileRoleFor(String stage) =>
      kBudgetRoles.contains(stage) && !kRoutingRoles.contains(stage) ? stage : (kInheritedRoutingRoles[role] ?? role);

  @override
  Future<StageConfig> resolve(String stage) async =>
      inner.configFor(role, profileRole: profileRoleFor(stage), wp: wp, route: callRoute);
}

/// Size metadata of one request, recorded when the call fails (and estimated before every call).
class CallRequestMeta {
  /// Creates the metadata; [estimatedInputTokens] and [inputLimitTokens] are only set by the preflight.
  const CallRequestMeta({
    required this.schemaName,
    required this.systemChars,
    required this.inputChars,
    this.fileCount = 0,
    this.fileChars = 0,
    this.sectionCount = 0,
    this.sectionChars = 0,
    this.imageCount = 0,
    this.estimatedInputTokens,
    this.inputLimitTokens,
  });

  /// The metadata of a request built from these call arguments.
  factory CallRequestMeta.of({
    required StructuredCallPart part,
    required String input,
    List<FileAttachment> files = const [],
    List<String> contextSections = const [],
    List<ContextImage> images = const [],
  }) {
    var fileChars = 0;
    for (final f in files) {
      fileChars += f.path.length + f.content.length;
    }
    var sectionChars = 0;
    for (final s in contextSections) {
      sectionChars += s.length;
    }
    return CallRequestMeta(
      schemaName: part.outputName,
      systemChars: part.systemInstructions.length,
      inputChars: input.length,
      fileCount: files.length,
      fileChars: fileChars,
      sectionCount: contextSections.length,
      sectionChars: sectionChars,
      imageCount: images.length,
    );
  }

  /// The output schema name.
  final String schemaName;

  /// Chars of the system instructions.
  final int systemChars;

  /// Chars of the input text.
  final int inputChars;

  /// Attached files.
  final int fileCount;

  /// Chars of the attached files (paths plus contents).
  final int fileChars;

  /// Context sections.
  final int sectionCount;

  /// Chars of the context sections.
  final int sectionChars;

  /// Context images.
  final int imageCount;

  /// The preflight input token estimate carried into the record (null when not set).
  final int? estimatedInputTokens;

  /// The route input limit carried into the record (null when not set).
  final int? inputLimitTokens;

  /// Chars of the user turn: input, files and sections.
  int get userChars => inputChars + fileChars + sectionChars;

  /// Chars of the whole request: system instructions plus the user turn.
  int get totalChars => systemChars + userChars;

  /// Estimated input tokens of the whole request at [charsPerToken] (rounded up).
  int inputTokensEstimate(double charsPerToken) => estimateTokensForChars(totalChars, charsPerToken: charsPerToken);

  /// A copy carrying the preflight [estimate] and, when known, the route [limit].
  CallRequestMeta withEstimate(int estimate, {int? limit}) => CallRequestMeta(
    schemaName: schemaName,
    systemChars: systemChars,
    inputChars: inputChars,
    fileCount: fileCount,
    fileChars: fileChars,
    sectionCount: sectionCount,
    sectionChars: sectionChars,
    imageCount: imageCount,
    estimatedInputTokens: estimate,
    inputLimitTokens: limit ?? inputLimitTokens,
  );

  /// Rough token estimate of [chars] (chars / 4, rounded up).
  static int estimateTokens(int chars) => (chars + 3) ~/ 4;

  /// JSON representation for a FAILED call record.
  Map<String, Object?> toJson({int? maxOutputTokens}) => {
    'schemaName': schemaName,
    'systemChars': systemChars,
    'systemTokensEstimate': estimateTokens(systemChars),
    'userChars': userChars,
    'userTokensEstimate': estimateTokens(userChars),
    'inputChars': inputChars,
    'fileCount': fileCount,
    'fileChars': fileChars,
    'sectionCount': sectionCount,
    'sectionChars': sectionChars,
    'imageCount': imageCount,
    'maxOutputTokens': maxOutputTokens,
    if (estimatedInputTokens != null) 'inputTokensEstimate': estimatedInputTokens,
    if (inputLimitTokens != null) 'inputLimitTokens': inputLimitTokens,
  };
}

/// Thrown (and recorded) by the preflight when a request's estimated input exceeds the input limit of its route; the provider receives nothing.
class RequestTooLargeException extends AiApiException {
  /// Creates the refusal with message `request too large: estimate > limit`.
  RequestTooLargeException({required this.estimateTokens, required this.limitTokens})
    : super(
        0,
        'request too large: $estimateTokens > $limitTokens',
        failureCategory: AiFailureCategory.unknownFailure,
        retryable: false,
        phase: 'preflight',
        detailsCode: kRequestTooLargeCode,
      );

  /// The estimated input tokens of the refused request.
  final int estimateTokens;

  /// The input limit of the route in tokens.
  final int limitTokens;
}

/// What the sink recorded about the last failed call.
class CallFailureInfo {
  /// Creates the record.
  const CallFailureInfo({required this.file, this.providerId, this.model, this.attempts = 0, required this.error});

  /// The FAILED record in the run folder.
  final String file;

  /// Provider id (null when the route could not be resolved).
  final String? providerId;

  /// Model (null when the route could not be resolved).
  final String? model;

  /// Provider attempts made.
  final int attempts;

  /// The final error.
  final Object error;

  /// `providerId:model`, or a placeholder when unresolved.
  String get routeLabel => providerId == null ? '(unresolved route)' : '$providerId:$model';
}

/// Thrown by a call_failure runner when an implement WP call failed with a chain cause (OUTPUT_TRUNCATED,
/// OUTPUT_DEGENERATE, provider_failure) and the WP moved to the next route of its fallback chain (or, without a
/// chain, when the rescue mode asks the WpExecutor to handle an exhausted output); the WpExecutor handles it,
/// every other caller treats it like abort. Also handed to `CallFailureStageRunner.diagnoseExhausted` when the
/// last chain route failed (then [nextRoute] is null).
class RescueRequested implements Exception {
  /// Creates the request.
  const RescueRequested({
    required this.wp,
    required this.stage,
    required this.failedCallFile,
    required this.error,
    this.rawTail,
    this.code = '',
    this.failedRoute,
    this.nextRoute,
    this.cause = '',
  });

  /// The work package of the failed call.
  final int wp;

  /// The stage of the failed call.
  final String stage;

  /// The FAILED call record in the run folder ('' when not recorded).
  final String failedCallFile;

  /// The final error of the call.
  final Object error;

  /// The tail of the raw provider response (null when the provider returned none).
  final String? rawTail;

  /// The failure code (detailsCode or finish reason).
  final String code;

  /// The route the failed call ran on (null when unknown).
  final RouteSpec? failedRoute;

  /// The chain route the WP runs on from now on (null when there is no chain or it is exhausted).
  final RouteSpec? nextRoute;

  /// The chain cause: OUTPUT_TRUNCATED, OUTPUT_DEGENERATE or provider_failure.
  final String cause;

  @override
  String toString() =>
      'RescueRequested: WP $wp $stage call ended $code on ${failedRoute?.label ?? '(unknown route)'}'
      '${nextRoute == null ? '' : ' - next route ${nextRoute!.label}'} (failed call: $failedCallFile)';
}

/// The error fields a FAILED record carries (including the provider finish reason); non-core errors get nulls.
Map<String, Object?> describeCallError(Object error) {
  if (error is AiApiException) {
    return {
      'class': error.runtimeType.toString(),
      'statusCode': error.statusCode,
      'detailsCode': error.detailsCode,
      'finishReason': error.finishReason,
      'phase': error.phase,
      'retryable': error.retryable,
      'failureCategory': error.failureCategory.name,
      'message': capText(error.message, 4000),
    };
  }
  return {
    'class': error.runtimeType.toString(),
    'statusCode': null,
    'detailsCode': null,
    'finishReason': null,
    'phase': null,
    'retryable': null,
    'failureCategory': null,
    'message': capText('$error', 4000),
  };
}

/// The usage the provider reported for the failed call [error], or null.
CallUsage? usageOfError(Object error) => error is AiApiException ? error.usage : null;

/// The FAILED record tail length of [role]: [kImplementFailedRawTailChars] for implement and fix (fix WPs run
/// through the same WpExecutor path), else [kFailedRawTailChars].
int failedTailCharsFor(String role) =>
    role == kRescuableStage || role == 'fix' ? kImplementFailedRawTailChars : kFailedRawTailChars;

/// The last [maxChars] chars of the raw response of [error], or null.
String? rawResponseTailOf(Object error, {int maxChars = kFailedRawTailChars}) {
  if (error is! AiApiException) return null;
  final raw = error.rawResponse;
  if (raw == null || raw.isEmpty) return null;
  return raw.length > maxChars ? raw.substring(raw.length - maxChars) : raw;
}

/// Writes every AI call into the run trail: call_started / call_retry /
/// call_finished events (with the `route` label, the `fallback` flag, the
/// `stage` and - for an implement-stage call inside a work package - the `wp`
/// number), `calls/seq_step_role.json` records (and `_FAILED.json` records for
/// failed calls), cost accounting (also for failed calls whose usage the
/// provider reported) and cost_update events. Successful records and events
/// carry the request input token estimate next to the provider's input tokens.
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
    this.charsPerToken = kDefaultCharsPerToken,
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

  /// Characters per token of the request estimates in the records (the call_failure runner sets the machine value).
  double charsPerToken;

  final Set<String> _unpriced;

  CallRequestMeta? _pending;
  CallFailureInfo? _lastFailure;

  /// The last failed call this sink recorded (null when none failed).
  CallFailureInfo? get lastFailure => _lastFailure;

  /// Remembers the request metadata of the next call (used by its FAILED record).
  void prepareRequest(CallRequestMeta meta) => _pending = meta;

  /// The work package a call of [stage] with [tags] ran in: the `wp` tag of an implement-stage call, the same rule
  /// the chain walk uses; null for every other call (derive details, diagnosis, review, ...) even with a `wp` tag.
  static int? wpOfCall(String stage, Map<String, Object?> tags) =>
      stage == kRescuableStage ? CallFailureStageRunner.wpOf(tags) : null;

  static String _safe(String raw) {
    final s = raw.replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '-');
    return s.isEmpty ? '-' : s;
  }

  static String? _provider(StageConfig? c) => c == null ? null : baseProviderIdOf(c.providerId);

  static String? _route(StageConfig? c) => c == null ? null : '${_provider(c)}:${c.model}';

  static bool _fallback(Map<String, Object?> tags) => tags[kFallbackTag] == true;

  String _callFile({String suffix = ''}) =>
      'calls/${folder.nextSeq.toString().padLeft(4, '0')}_${_safe(step)}_${_safe(role)}$suffix.json';

  int _estimateOf(StructuredRequest request) => CallRequestMeta.of(
    part: request.part,
    input: request.input,
    files: request.files,
    contextSections: request.contextSections,
    images: request.images,
  ).inputTokensEstimate(charsPerToken);

  void _warnUnpriced(CallUsage usage, double? costUsd) {
    if (costUsd == null && (usage.inputTokens > 0 || usage.billableOutputTokens > 0) && _unpriced.add(usage.model)) {
      folder.append(RunEventType.warning, {
        'message': 'no price known for model "${usage.model}" - its calls count as \$0 against the cost fuse',
        'model': usage.model,
      }, step: step);
    }
  }

  void _addCost(double callCost) {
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
  void onStarted(String stage, StageConfig c, Map<String, Object?> tags) {
    folder.append(RunEventType.callStarted, {
      'role': role,
      'stage': stage,
      'provider': _provider(c),
      'model': c.model,
      'route': _route(c),
      'fallback': _fallback(tags),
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
    _pending = null;
    final usage = r.result.usage;
    final costUsd = priceTable.costUsd(usage);
    _warnUnpriced(usage, costUsd);
    final estimate = _estimateOf(r.request);
    final file = _callFile();
    folder.writeJson(file, redactor.redactJson(_record(r, costUsd, estimate)));
    final wp = wpOfCall(r.stage, r.tags);
    folder.append(RunEventType.callFinished, {
      'role': role,
      'stage': r.stage,
      'wp': ?wp,
      'ok': true,
      'provider': _provider(r.config),
      'model': r.config.model,
      'route': _route(r.config),
      'fallback': _fallback(r.tags),
      'attempts': r.attempts,
      'inputTokens': usage.inputTokens,
      'inputTokensEstimate': estimate,
      'outputTokens': usage.outputTokens,
      'thoughtsTokens': usage.thoughtsTokens,
      'durationMs': usage.durationMs,
      'costUsd': costUsd,
      'file': file,
    }, step: step);
    _addCost(costUsd ?? 0);
  }

  @override
  void onFailed(String stage, StageConfig? c, Object error, int attempts, Map<String, Object?> tags) {
    final pending = _pending;
    _pending = null;
    final file = _callFile(suffix: '_FAILED');
    final described = describeCallError(error);
    final usage = usageOfError(error);
    final costUsd = usage == null ? null : priceTable.costUsd(usage);
    if (usage != null) _warnUnpriced(usage, costUsd);
    final provider = _provider(c);
    final String costNote;
    if (usage == null) {
      costNote = 'unknown - the provider reported no usage for this failed call, so it adds no cost';
    } else if (costUsd == null) {
      costNote = 'no price known for model "${usage.model}" - the reported usage counts as \$0';
    } else {
      costNote = 'computed from the usage the provider reported for the failed call';
    }
    folder.writeJson(
      file,
      redactor.redactJson({
        'stage': stage,
        'step': step,
        'role': role,
        'ok': false,
        'provider': provider,
        'model': c?.model,
        'maxTokens': c?.maxTokens,
        'attempts': attempts,
        'tags': {for (final e in tags.entries) e.key: '${e.value}'},
        'error': described,
        'request': pending?.toJson(maxOutputTokens: c?.maxTokens),
        'rawResponseTail': rawResponseTailOf(error, maxChars: failedTailCharsFor(role)),
        'usage': usage?.toJson(),
        'usageNote': usage == null ? kUsageNotReportedNote : null,
        'costUsd': costUsd,
        'costNote': costNote,
      }),
    );
    _lastFailure = CallFailureInfo(
      file: file,
      providerId: provider,
      model: c?.model,
      attempts: attempts,
      error: error,
    );
    final wp = wpOfCall(stage, tags);
    final estimate = pending?.estimatedInputTokens;
    folder.append(RunEventType.callFinished, {
      'error': capText('$error', 2000),
      'role': role,
      'stage': stage,
      'wp': ?wp,
      'ok': false,
      'provider': provider,
      'model': c?.model,
      'route': _route(c),
      'fallback': _fallback(tags),
      'attempts': attempts,
      'errorClass': described['class'],
      'detailsCode': described['detailsCode'],
      'finishReason': described['finishReason'],
      'inputTokens': usage?.inputTokens,
      'inputTokensEstimate': ?estimate,
      'outputTokens': usage?.outputTokens,
      'thoughtsTokens': usage?.thoughtsTokens,
      'costUsd': costUsd,
      'file': file,
    }, step: step);
    if (usage != null) _addCost(costUsd ?? 0);
  }

  Map<String, Object?> _record(CallRecord r, double? costUsd, int estimate) {
    final request = r.request;
    final extra = r.config.extraBody;
    return {
      'stage': r.stage,
      'step': step,
      'role': role,
      'provider': _provider(r.config),
      'model': r.config.model,
      'maxTokens': r.config.maxTokens,
      if (extra != null && extra.isNotEmpty) 'extraBodyKeys': extra.keys.toList(),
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
      'inputTokensEstimate': estimate,
      'costUsd': costUsd,
    };
  }
}

/// What a human chose on a call_failure escalation.
enum CallFailureChoice {
  /// The same call runs again on the same route.
  retry,

  /// The role switches to a new route for the rest of the run; the call runs again.
  reroute,

  /// Only the current work package (or, outside one, the repeated call) switches to a new route; the call runs again.
  rerouteWp,

  /// The error is rethrown; the step fails as without the escalation.
  abort,
}

/// A StageRunner that walks the fallback chain of its role and turns a
/// finally failed call into a call_failure escalation. Before every provider
/// call the request is estimated with the machine chars-per-token ratio; a
/// request above the input limit of its route is refused (FAILED record,
/// nothing sent) and handled like any other failure. Inside a work package
/// an implement call that failed with a chain cause moves that WP to the next
/// chain route (sticky, persisted) and throws RescueRequested; outside a work
/// package a failed call is retried once on the next chain route (that call
/// only). When there is no chain, or it is exhausted (lastrung summary, the
/// last route diagnosed first via [diagnoseExhausted]), the escalation offers
/// retry, reroute (run-wide, persisted), reroute_wp (this WP, or the repeated
/// call outside one) and abort. RunCancelled always propagates; a call tagged
/// `noEscalate` rethrows unasked.
class CallFailureStageRunner extends StageRunner {
  /// Creates the runner for [role] on the shared [runResolver]; route-specific provider keys missing from [providers] alias the provider-default instance.
  CallFailureStageRunner({
    required this.runResolver,
    required this.role,
    required Map<String, StructuredProvider> providers,
    required this.callSink,
    required this.escalate,
    this.isCancelled,
    super.sleep,
  }) : super(
         resolver: FixedRoleResolver(runResolver, role),
         sink: callSink,
         providers: withRouteProviderAliases(providers, runResolver.machine),
       ) {
    callSink.charsPerToken = runResolver.machine.limits.charsPerToken;
  }

  /// The run resolver (shared by all runners; holds the overrides and the chains).
  final RunStageResolver runResolver;

  /// The routed role.
  final String role;

  /// The sink recording the calls (and the FAILED records).
  final EventCallLogSink callSink;

  /// Hands an escalation to a human and waits (StepContext.escalate).
  final Future<EscalationAnswer> Function(Escalation escalation) escalate;

  /// True when the run is cancelled (a failure then propagates unasked).
  final bool Function()? isCancelled;

  /// Called after a reroute, a WP reroute or a chain walk changed the overrides of [runResolver] (the step context persists them in the run state).
  void Function(RunStageResolver resolver)? onRoutesChanged;

  /// Rescue mode of the implement step (off, ask, auto), set by the WpExecutor per call; the chain decides the
  /// walk, the mode only matters without a chain: then an exhausted WP implement call throws RescueRequested
  /// (no next route) unless the mode is off.
  String rescueMode = kRescueOff;

  /// Diagnoses the failed call on the LAST route of an exhausted WP chain before the lastrung escalation (set by the
  /// WpExecutor per call; null skips it); called only for OUTPUT_TRUNCATED and OUTPUT_DEGENERATE, never retried,
  /// returns the diagnosed cause (null or a throw keeps the raw cause).
  Future<String?> Function(RescueRequested request)? diagnoseExhausted;

  /// Per-WP route causes for the lastrung list: wp index as string, then route label, then cause (shared via the blackboard).
  Map<String, Map<String, String>> routeCauses = <String, Map<String, String>>{};

  FixedRoleResolver get _fixed => resolver as FixedRoleResolver;

  static const List<String> _contextMarkers = [
    'context length',
    'context_length',
    'context window',
    'too many tokens',
    'prompt is too long',
  ];

  static const List<String> _truncationMarkers = [
    'output_truncated',
    'max_tokens',
    'max_output_tokens',
    'maxtokens',
    'truncated',
  ];

  static const Set<String> _truncationFinishReasons = {'length', 'max_tokens', 'max_output_tokens'};

  /// The work package index of the call [tags] (`wp`), or null outside a work package.
  static int? wpOf(Map<String, Object?> tags) {
    final raw = tags['wp'];
    if (raw == null) return null;
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    return int.tryParse('$raw'.trim());
  }

  /// True when [error] says the call exhausted its output: OUTPUT_TRUNCATED, OUTPUT_DEGENERATE or a truncation finish reason.
  static bool isRescuableFailure(Object error) {
    if (error is! AiApiException) return false;
    final code = (error.detailsCode ?? '').trim().toLowerCase();
    final finish = (error.finishReason ?? '').trim().toLowerCase();
    return code.contains('output_truncated') ||
        code == kOutputDegenerateCode.toLowerCase() ||
        code.contains('output_degenerate') ||
        _truncationFinishReasons.contains(finish);
  }

  /// The chain cause of [error]: OUTPUT_DEGENERATE, OUTPUT_TRUNCATED, provider_failure (a retryable failure or
  /// timeout that survived the core retries) or null for everything else (400, 401, StateError, ...).
  static String? chainCauseOf(Object error) {
    if (error is AiApiException) {
      final code = (error.detailsCode ?? '').trim().toLowerCase();
      if (code == kOutputDegenerateCode.toLowerCase() || code.contains('output_degenerate')) return 'OUTPUT_DEGENERATE';
      if (isRescuableFailure(error)) return 'OUTPUT_TRUNCATED';
      if (error.retryable) return 'provider_failure';
      return null;
    }
    if (error is TimeoutException) return 'provider_failure';
    return null;
  }

  /// The recommended option for [error]: retry for OUTPUT_DEGENERATE (checked
  /// first), reroute for OUTPUT_TRUNCATED, a truncation finish reason or
  /// context length (reroute_wp when [inWp]), retry for transport and
  /// 5xx/408/429, abort otherwise.
  static String recommendationFor(Object error, {bool inWp = false}) {
    final base = _baseRecommendation(error);
    return inWp && base == 'reroute' ? 'reroute_wp' : base;
  }

  static String _baseRecommendation(Object error) {
    final api = error is AiApiException ? error : null;
    final code = (api?.detailsCode ?? '').trim().toLowerCase();
    final finish = (api?.finishReason ?? '').trim().toLowerCase();
    final text = '$error'.toLowerCase();
    if (code == kOutputDegenerateCode.toLowerCase() || code.contains('output_degenerate')) return 'retry';
    if (code.contains('output_truncated') || _truncationFinishReasons.contains(finish)) return 'reroute';
    if (_contextMarkers.any((m) => code.contains(m) || text.contains(m))) return 'reroute';
    if (_truncationMarkers.any((m) => code.contains(m) || text.contains(m))) return 'reroute';
    if (error is TimeoutException) return 'retry';
    if (api != null) {
      final s = api.statusCode;
      if (api.failureCategory == AiFailureCategory.networkFailure || s >= 500 || s == 408 || s == 429) {
        return 'retry';
      }
    }
    return 'abort';
  }

  /// Stores the diagnosed [cause] of work package [wp] on [routeLabel] so the lastrung list shows it.
  void recordDiagnosis(int wp, String routeLabel, String cause) =>
      routeCauses.putIfAbsent('$wp', () => <String, String>{})[routeLabel] = cause;

  void _emit(String type, Map<String, Object?> data) =>
      callSink.folder.append(type, data, step: callSink.step == '-' ? null : callSink.step);

  bool _onChainRoute(int wp, RouteSpec? callRoute) {
    final route = callRoute ?? runResolver.routeFor(role, wp: wp);
    if (route == null) return false;
    return runResolver.chainFor(role).indexWhere((c) => c.label == route.label) > 0;
  }

  RescueRequested _chainRequest(String stage, Object error, int wp, RouteSpec? failed, RouteSpec? next, String cause) {
    final api = error is AiApiException ? error : null;
    final code = (api?.detailsCode ?? '').trim();
    final finish = (api?.finishReason ?? '').trim();
    return RescueRequested(
      wp: wp,
      stage: stage,
      failedCallFile: callSink.lastFailure?.file ?? '',
      error: error,
      rawTail: rawResponseTailOf(error, maxChars: kImplementFailedRawTailChars),
      code: code.isNotEmpty ? code : (finish.isNotEmpty ? finish : cause),
      failedRoute: failed,
      nextRoute: next,
      cause: cause,
    );
  }

  /// Refuses the attempt on [route] before any provider call when the estimated input of [meta] exceeds the route
  /// input limit: writes the FAILED record (estimate and limit included) and throws the refusal.
  Future<void> _preflight(String stage, CallRequestMeta meta, RouteSpec? route, Map<String, Object?> tags) async {
    if (route == null) return;
    final machine = runResolver.machine;
    final estimate = meta.inputTokensEstimate(machine.limits.charsPerToken);
    final limit = machine.inputLimitFor(route.label);
    if (estimate <= limit) return;
    final refusal = RequestTooLargeException(estimateTokens: estimate, limitTokens: limit);
    StageConfig? config;
    try {
      config = await _fixed.resolve(stage);
    } catch (_) {
      config = null;
    }
    callSink.prepareRequest(meta.withEstimate(estimate, limit: limit));
    callSink.onFailed(stage, config, refusal, 0, tags);
    throw refusal;
  }

  @override
  Future<StructuredResult> execute({
    required String stage,
    required StructuredCallPart part,
    required String input,
    List<ContextImage> images = const [],
    List<FileAttachment> files = const [],
    List<String> contextSections = const [],
    String? reasoningEffort,
    Map<String, Object?> tags = const {},
  }) async {
    final meta = CallRequestMeta.of(
      part: part,
      input: input,
      files: files,
      contextSections: contextSections,
      images: images,
    );
    final wp = wpOf(tags);
    final inWp = wp != null && stage == kRescuableStage;
    final noEscalate = tags[kNoEscalateTag] == true;
    RouteSpec? callRoute;
    RouteSpec? fallbackFrom;
    RouteSpec? fallbackRoute;
    try {
      while (true) {
        callSink.prepareRequest(meta);
        _fixed
          ..wp = wp
          ..callRoute = callRoute;
        final onFallback = inWp
            ? _onChainRoute(wp, callRoute)
            : (fallbackRoute != null && callRoute?.label == fallbackRoute.label);
        final callTags = onFallback ? <String, Object?>{...tags, kFallbackTag: true} : tags;
        try {
          await _preflight(stage, meta, callRoute ?? runResolver.routeFor(role, wp: wp), callTags);
          return await super.execute(
            stage: stage,
            part: part,
            input: input,
            images: images,
            files: files,
            contextSections: contextSections,
            reasoningEffort: reasoningEffort,
            tags: callTags,
          );
        } on RunCancelled {
          rethrow;
        } catch (error) {
          if (isCancelled?.call() ?? false) rethrow;
          if (noEscalate) rethrow;
          final failureInfo = callSink.lastFailure;
          var recommendation = recommendationFor(error, inWp: wp != null);
          var lead = '';
          var heading = '';
          var lines = <String>[];
          if (inWp) {
            final cause = chainCauseOf(error);
            final chain = runResolver.chainFor(role);
            final failed = callRoute ?? runResolver.routeFor(role, wp: wp);
            if (cause != null && chain.length > 1 && failed != null) {
              final causes = routeCauses.putIfAbsent('$wp', () => <String, String>{});
              causes[failed.label] = cause;
              final next = runResolver.nextInChain(role, failed);
              if (next != null) {
                runResolver.setWpOverride(next, wp);
                onRoutesChanged?.call(runResolver);
                _emit(RunEventType.info, {
                  'message':
                      'call_failure: WP $wp failed on ${failed.label} ($cause) - the WP moves to the next fallback '
                      'route ${next.label} for all its remaining attempts',
                  'role': role,
                  'stage': stage,
                  'wp': wp,
                  'route': next.label,
                  'failedRoute': failed.label,
                  'cause': cause,
                });
                throw _chainRequest(stage, error, wp, failed, next, cause);
              }
              if (chain.last.label == failed.label) {
                final diagnose = diagnoseExhausted;
                if (diagnose != null && (cause == 'OUTPUT_TRUNCATED' || cause == 'OUTPUT_DEGENERATE')) {
                  String? diagnosed;
                  try {
                    diagnosed = await diagnose(_chainRequest(stage, error, wp, failed, null, cause));
                  } on RunCancelled {
                    rethrow;
                  } catch (diagnosisError) {
                    if (isCancelled?.call() ?? false) rethrow;
                    diagnosed = null;
                    _emit(RunEventType.warning, {
                      'message':
                          'call_failure: diagnosis of the last route ${failed.label} of WP $wp failed '
                          '($diagnosisError) - the raw cause $cause is kept',
                      'role': role,
                      'wp': wp,
                    });
                  }
                  final d = diagnosed?.trim() ?? '';
                  if (d.isNotEmpty) causes[failed.label] = d;
                }
                lead = kAllRoutesFailedSummary;
                heading = 'Routes tried (implement fallback chain of WP $wp):';
                lines = [for (final r in chain) '- ${r.label}: ${causes[r.label] ?? '(cause not recorded)'}'];
                recommendation = 'reroute_wp';
              }
            } else if (chain.length <= 1 && rescueMode != kRescueOff && isRescuableFailure(error)) {
              _emit(RunEventType.info, {
                'message':
                    'call_failure: WP $wp exhausted its output on ${failed?.label ?? '(unknown route)'} without a '
                    'fallback chain - handed to the rescue ($rescueMode)',
                'role': role,
                'stage': stage,
                'wp': wp,
              });
              throw _chainRequest(stage, error, wp, failed, null, cause ?? 'OUTPUT_TRUNCATED');
            }
          } else if (fallbackRoute == null) {
            final current = callRoute ?? runResolver.routeFor(role, wp: wp);
            final next = current == null ? null : runResolver.nextInChain(role, current);
            if (next != null) {
              fallbackFrom = current;
              fallbackRoute = next;
              callRoute = next;
              _emit(RunEventType.info, {
                'message':
                    'call_failure: the $role call ($stage) failed on ${current!.label} - retried once on the fallback '
                    'route ${next.label} (this call only)',
                'role': role,
                'stage': stage,
                'route': next.label,
                'failedRoute': current.label,
              });
              continue;
            }
          } else if (callRoute?.label == fallbackRoute.label) {
            heading = 'Routes tried (one-shot fallback of this call):';
            lines = ['- ${fallbackFrom?.label ?? '(unknown)'}: failed', '- ${fallbackRoute.label}: failed (fallback)'];
          }
          final decision = await _decide(
            stage,
            error,
            wp,
            failure: failureInfo,
            recommendation: recommendation,
            lead: lead,
            routesHeading: heading,
            routeLines: lines,
          );
          switch (decision.choice) {
            case CallFailureChoice.abort:
              rethrow;
            case CallFailureChoice.retry:
              break;
            case CallFailureChoice.reroute:
              callRoute = null;
            case CallFailureChoice.rerouteWp:
              callRoute = wp == null ? decision.route : null;
          }
        }
      }
    } finally {
      _fixed.callRoute = null;
    }
  }

  Future<({CallFailureChoice choice, RouteSpec? route})> _decide(
    String stage,
    Object error,
    int? wp, {
    CallFailureInfo? failure,
    required String recommendation,
    String lead = '',
    String routesHeading = '',
    List<String> routeLines = const [],
  }) async {
    final failed = failure ?? callSink.lastFailure;
    var note = '';
    while (true) {
      final answer = await escalate(
        _escalation(
          stage,
          error,
          failed,
          recommendation,
          note,
          wp,
          lead: lead,
          routesHeading: routesHeading,
          routeLines: routeLines,
        ),
      );
      final option = (answer.optionId ?? '').trim().toLowerCase().replaceAll('-', '_');
      final text = answer.text.trim();
      final route = RunStageResolver.parseRoute(role, text);
      final choice = option.isNotEmpty ? option : (route != null ? 'reroute' : text.toLowerCase());
      if (choice == 'retry') {
        _emit(RunEventType.info, {'message': 'call_failure: retrying the $role call', 'role': role, 'stage': stage});
        return (choice: CallFailureChoice.retry, route: null);
      }
      if (choice == 'reroute' || choice == 'reroute_wp') {
        if (route == null) {
          note = 'The previous answer chose $choice but gave no route ("$text"). Give it as providerId:model.';
          _emit(RunEventType.warning, {'message': 'call_failure: $choice without a route - asking again', 'role': role});
          continue;
        }
        if (!runResolver.machine.providers.containsKey(route.providerId)) {
          note =
              'The previous answer named provider "${route.providerId}", which machine.yaml does not define '
              '(providers: ${runResolver.machine.providers.keys.join(', ')}).';
          _emit(RunEventType.warning, {
            'message': 'call_failure: unknown provider ${route.providerId} - asking again',
            'role': role,
            'route': route.label,
          });
          continue;
        }
        if (choice == 'reroute') {
          runResolver.setOverride(route);
          callSink.folder.writeRoutingOverrides(runResolver.overrideLabels);
          onRoutesChanged?.call(runResolver);
          _emit(RunEventType.info, {
            'message': 'call_failure: role $role rerouted to ${route.label} for the rest of the run',
            'role': role,
            'route': route.label,
            'stage': stage,
          });
          return (choice: CallFailureChoice.reroute, route: route);
        }
        if (wp != null) {
          runResolver.setWpOverride(route, wp);
          onRoutesChanged?.call(runResolver);
          _emit(RunEventType.info, {
            'message': 'call_failure: role $role rerouted to ${route.label} for WP $wp only',
            'role': role,
            'route': route.label,
            'stage': stage,
            'wp': wp,
          });
        } else {
          _emit(RunEventType.info, {
            'message': 'call_failure: the repeated $role call runs on ${route.label} (this call only)',
            'role': role,
            'route': route.label,
            'stage': stage,
          });
        }
        return (choice: CallFailureChoice.rerouteWp, route: route);
      }
      _emit(RunEventType.info, {'message': 'call_failure: abort - the step fails', 'role': role, 'stage': stage});
      return (choice: CallFailureChoice.abort, route: null);
    }
  }

  Escalation _escalation(
    String stage,
    Object error,
    CallFailureInfo? failure,
    String recommendation,
    String note,
    int? wp, {
    String lead = '',
    String routesHeading = '',
    List<String> routeLines = const [],
  }) {
    final described = describeCallError(error);
    final message = capText('${described['message'] ?? error}'.replaceAll(RegExp(r'\s+'), ' ').trim(), 300);
    final routeLabel = failure?.routeLabel ?? runResolver.routeFor(role, wp: wp)?.label ?? '(no route)';
    final file = failure?.file ?? '(not recorded)';
    final usage = usageOfError(error);
    final usageLine = usage == null
        ? kUsageNotReportedNote
        : 'input ${usage.inputTokens}, output ${usage.outputTokens}, thoughts ${usage.thoughtsTokens} tokens';
    final context = StringBuffer();
    if (routeLines.isNotEmpty) {
      if (lead.isNotEmpty) context.writeln('${lead[0].toUpperCase()}${lead.substring(1)}.');
      if (routesHeading.isNotEmpty) context.writeln(routesHeading);
      for (final l in routeLines) {
        context.writeln(l);
      }
      context.writeln();
    }
    context
      ..writeln('- Step: ${callSink.step}')
      ..writeln('- Role: $role (stage $stage)');
    if (wp != null) context.writeln('- Work package: $wp');
    context
      ..writeln('- Route: $routeLabel')
      ..writeln('- Attempts: ${failure?.attempts ?? 0}')
      ..writeln('- Error: ${described['class']} code=${described['detailsCode']} '
          'finishReason=${described['finishReason']} phase=${described['phase']} '
          'retryable=${described['retryable']} status=${described['statusCode']}')
      ..writeln('- Message: $message')
      ..writeln('- Failed call record: $file')
      ..writeln('- Usage on failure: $usageLine')
      ..writeln()
      ..writeln('Machine providers: ${runResolver.machine.providers.keys.join(', ')}')
      ..writeln("Reroute (run-wide): answer with option `reroute` and the new route as text, e.g. `--text 'providerId:model'`. "
          'The role keeps that route for the rest of the run (also after resume).');
    if (wp != null) {
      context.writeln(
        'Reroute this WP: answer with option `reroute_wp` and the new route as text. Only work package $wp '
        '(all its further attempts and fix rounds) runs on that route, also after resume; '
        "later work packages keep the role's route.",
      );
    } else {
      context.writeln(
        'Reroute this call: no work package is involved, so option `reroute_wp` with the new route as text '
        "reroutes the repeated call only; later calls keep the role's route.",
      );
    }
    if (note.isNotEmpty) {
      context
        ..writeln()
        ..writeln('Note: $note');
    }
    final base =
        'The $role call of step ${callSink.step}${wp == null ? '' : ' (WP $wp)'} on $routeLabel failed for good: $message. '
        'Retry, reroute (run-wide), reroute_wp (this ${wp == null ? 'call' : 'WP'} only) or abort? (failed call: $file)';
    return Escalation(
      escalationClass: EscalationClass.callFailure,
      question: lead.isEmpty ? base : '$lead. $base',
      context: context.toString(),
      options: kCallFailureEscalationOptions,
      recommendation: recommendation,
    );
  }
}
