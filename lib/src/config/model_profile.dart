import 'package:ohlhof_software_ai_core/providers.dart' show OpenAiCompatibleProvider, StreamWatchdog;

import '../context/token_estimate.dart';
import 'validation.dart';

/// Roles that have their own output budget (output tokens including reasoning).
const List<String> kBudgetRoles = [
  'investigate',
  'derive_skeleton',
  'derive_details',
  'implement',
  'triage',
  'review',
];

/// Built-in output budgets per role, used when no profile or no role entry exists (sized for a 64k cap).
const Map<String, int> kDefaultPlanningBudgets = {
  'investigate': 16000,
  'derive_skeleton': 8000,
  'derive_details': 8000,
  'implement': 20000,
  'triage': 12000,
  'review': 12000,
};

/// The extraBody key whose parameters apply to every role.
const String kExtraBodyDefaultKey = 'default';

/// The keys an `extraBody` map of a profile may have.
const List<String> kExtraBodyKeys = [kExtraBodyDefaultKey, ...kBudgetRoles];

/// The stream repetition watchdog settings of a model profile; unset thresholds use the core defaults.
class WatchdogProfile {
  /// Creates watchdog settings.
  const WatchdogProfile({
    this.enabled = true,
    this.checkEveryChars,
    this.windowChars,
    this.maxUnitLength,
    this.minRepeats,
  });

  /// Whether the watchdog runs at all.
  final bool enabled;

  /// New chars between two checks (null = core default).
  final int? checkEveryChars;

  /// Trailing chars checked (null = core default).
  final int? windowChars;

  /// Longest repeated unit that counts as a loop (null = core default).
  final int? maxUnitLength;

  /// Minimum consecutive repetitions that count as a loop (null = core default).
  final int? minRepeats;

  /// The core watchdog these settings describe (only the openai_compatible provider uses it).
  StreamWatchdog toStreamWatchdog() {
    if (!enabled) return const StreamWatchdog.disabled();
    const d = StreamWatchdog();
    return StreamWatchdog(
      checkEveryChars: checkEveryChars ?? d.checkEveryChars,
      windowChars: windowChars ?? d.windowChars,
      maxUnitLength: maxUnitLength ?? d.maxUnitLength,
      minRepeats: minRepeats ?? d.minRepeats,
    );
  }

  /// Parses a `watchdog` value: a boolean or a map of thresholds; null when invalid (issues recorded).
  static WatchdogProfile? fromValue(Object? value, String file, String keyPath, List<ValidationIssue> issues) {
    if (value is bool) return WatchdogProfile(enabled: value);
    final map = asStringMap(
      value,
      file,
      keyPath,
      issues,
      expected: 'true/false or a map {enabled, checkEveryChars, windowChars, maxUnitLength, minRepeats}',
    );
    if (map == null) return null;
    final r = FieldReader(map, file, keyPath, issues);
    r.warnUnknownKeys(const ['enabled', 'checkEveryChars', 'windowChars', 'maxUnitLength', 'minRepeats']);
    return WatchdogProfile(
      enabled: r.boolOr('enabled', true),
      checkEveryChars: r.integer('checkEveryChars', min: 1),
      windowChars: r.integer('windowChars', min: 1),
      maxUnitLength: r.integer('maxUnitLength', min: 1),
      minRepeats: r.integer('minRepeats', min: 2),
    );
  }
}

/// The per-model settings of `machine.yaml` `models`: output fuse, per-role budgets, watchdog, extraBody and input limit.
class ModelProfile {
  /// Creates a profile; [key] is '' for the built-in profile.
  const ModelProfile({
    this.key = '',
    this.maxOutputTokens,
    this.budgets = const {},
    this.watchdog,
    this.extraBody = const {},
    this.inputLimitTokens,
  });

  /// The profile used when neither the exact route nor the provider has one.
  static const ModelProfile builtIn = ModelProfile();

  /// The `models` key this profile came from (`providerId:model` or `providerId`; '' for built-ins).
  final String key;

  /// The output cap of the model including reasoning (null = provider default).
  final int? maxOutputTokens;

  /// Explicit role budgets (already clamped to [maxOutputTokens]).
  final Map<String, int> budgets;

  /// Watchdog settings (null = provider default).
  final WatchdogProfile? watchdog;

  /// Extra request parameters by role or `default` (merged only by the openai_compatible provider).
  final Map<String, Map<String, Object?>> extraBody;

  /// The input limit of the route in tokens (null = not set, the default applies).
  final int? inputLimitTokens;

  /// True for the built-in profile.
  bool get isBuiltIn => key.isEmpty;

  /// The input limit of the route: [inputLimitTokens] or the default of 1000000 tokens.
  int get effectiveInputLimitTokens => inputLimitTokens ?? kDefaultInputLimitTokens;

  /// The output budget of [role]: the explicit entry, else the built-in default (an unknown role uses the implement default), never above [maxOutputTokens].
  int budgetFor(String role) {
    final b = budgets[role] ?? kDefaultPlanningBudgets[role] ?? kDefaultPlanningBudgets['implement']!;
    final max = maxOutputTokens;
    return max != null && b > max ? max : b;
  }

  /// Every budget role with its effective budget.
  Map<String, int> get effectiveBudgets => {for (final role in kBudgetRoles) role: budgetFor(role)};

  /// The extra request parameters of [role]: `default` merged with the role entry; null when none.
  Map<String, Object?>? extraBodyFor(String role) {
    final merged = <String, Object?>{...?extraBody[kExtraBodyDefaultKey], ...?extraBody[role]};
    return merged.isEmpty ? null : merged;
  }

  /// The core watchdog of this profile, or null for the provider default.
  StreamWatchdog? get streamWatchdog => watchdog?.toStreamWatchdog();

  /// Parses one `models.KEY` entry; budgets above maxOutputTokens are clamped with a warning, reserved extraBody keys are dropped with a warning; null when unusable.
  static ModelProfile? fromValue(
    String key,
    Object? value,
    String file,
    String keyPath,
    List<ValidationIssue> issues,
  ) {
    final map = asStringMap(value, file, keyPath, issues, expected: 'a map {maxOutputTokens, budgets, watchdog, extraBody}');
    if (map == null) return null;
    final r = FieldReader(map, file, keyPath, issues);
    r.warnUnknownKeys(const ['maxOutputTokens', 'budgets', 'watchdog', 'extraBody', 'inputLimitTokens']);
    final max = r.integer('maxOutputTokens', min: 1);
    final inputLimit = r.integer('inputLimitTokens', min: 1);

    final budgets = <String, int>{};
    final br = r.child('budgets');
    if (br != null) {
      br.warnUnknownKeys(kBudgetRoles);
      for (final role in kBudgetRoles) {
        final v = br.integer(role, min: 1);
        if (v == null) continue;
        if (max != null && v > max) {
          br.warning(role, 'budget $v exceeds maxOutputTokens $max - clamped to $max');
          budgets[role] = max;
        } else {
          budgets[role] = v;
        }
      }
    }

    final watchdog = map['watchdog'] == null
        ? null
        : WatchdogProfile.fromValue(map['watchdog'], file, r.path('watchdog'), issues);

    final extra = <String, Map<String, Object?>>{};
    final er = r.child('extraBody');
    if (er != null) {
      er.warnUnknownKeys(kExtraBodyKeys);
      for (final e in er.data.entries) {
        if (!kExtraBodyKeys.contains(e.key)) continue;
        final m = asStringMap(e.value, file, er.path(e.key), issues, expected: 'a map of provider request parameters');
        if (m == null) continue;
        final kept = <String, Object?>{};
        for (final p in m.entries) {
          if (OpenAiCompatibleProvider.reservedExtraBodyKeys.contains(p.key)) {
            issues.add(
              ValidationIssue.warning(
                file,
                '${er.path(e.key)}.${p.key}',
                'reserved request key - the provider never lets extraBody set it; dropped',
              ),
            );
            continue;
          }
          kept[p.key] = p.value;
        }
        if (kept.isNotEmpty) extra[e.key] = Map.unmodifiable(kept);
      }
    }

    return ModelProfile(
      key: key,
      maxOutputTokens: max,
      budgets: Map.unmodifiable(budgets),
      watchdog: watchdog,
      extraBody: Map.unmodifiable(extra),
      inputLimitTokens: inputLimit,
    );
  }
}
