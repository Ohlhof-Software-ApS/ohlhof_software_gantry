import 'package:ohlhof_software_ai_core/providers.dart' show kProviderKinds;
import 'package:ohlhof_software_ai_core/usage.dart';

import '../context/token_estimate.dart';
import 'model_profile.dart';
import 'validation.dart';

/// Runner kinds a machine can declare.
const List<String> kRunnerKinds = ['local', 'codemagic'];

/// One AI provider the machine can reach; the key itself stays in the
/// environment and is never read into the config.
class ProviderSpec {
  /// Provider id used by run routing (`<id>:<model>`).
  final String id;

  /// anthropic | gemini | openai | openai_compatible.
  final String kind;

  /// Name of the environment variable holding the API key (never the key).
  final String keyEnv;

  /// Optional API base (required for openai_compatible).
  final String? baseUrl;

  /// Whether openai_compatible calls stream via SSE.
  final bool streaming;

  /// Creates a provider spec.
  const ProviderSpec({
    required this.id,
    required this.kind,
    required this.keyEnv,
    this.baseUrl,
    this.streaming = true,
  });

  /// Parses one `providers.<id>` entry; null when unusable (issues recorded).
  static ProviderSpec? fromValue(
    String id,
    Object? value,
    String file,
    String keyPath,
    List<ValidationIssue> issues,
  ) {
    final map = asStringMap(value, file, keyPath, issues);
    if (map == null) return null;
    final r = FieldReader(map, file, keyPath, issues);
    r.warnUnknownKeys(const ['kind', 'keyEnv', 'baseUrl', 'streaming']);
    final kind = r.oneOf('kind', kProviderKinds, required: true);
    final keyEnv = r.envName('keyEnv', required: true);
    final baseUrl = r.str('baseUrl');
    if (kind == 'openai_compatible' && baseUrl == null) {
      r.error('baseUrl', 'is required for kind openai_compatible');
    }
    final streaming = r.boolOr('streaming', true);
    if (kind == null || keyEnv == null) return null;
    return ProviderSpec(id: id, kind: kind, keyEnv: keyEnv, baseUrl: baseUrl, streaming: streaming);
  }
}

/// A named toolchain command (e.g. `dart: fvm dart`) used by gate templates.
class ToolchainSpec {
  /// Toolchain name, also the gate placeholder (`{dart}`).
  final String name;

  /// Command prefix the placeholder expands to.
  final String cmd;

  /// Optional command printing the toolchain version (doctor).
  final String? versionCmd;

  /// Creates a toolchain spec.
  const ToolchainSpec({required this.name, required this.cmd, this.versionCmd});

  /// Parses a `toolchains.<name>` entry: a plain string or `{cmd, versionCmd}`.
  static ToolchainSpec? fromValue(
    String name,
    Object? value,
    String file,
    String keyPath,
    List<ValidationIssue> issues,
  ) {
    if (value is String) {
      if (value.trim().isEmpty) {
        issues.add(ValidationIssue.error(file, keyPath, 'must not be empty'));
        return null;
      }
      return ToolchainSpec(name: name, cmd: value.trim());
    }
    final map = asStringMap(value, file, keyPath, issues, expected: 'a command string or a map {cmd, versionCmd}');
    if (map == null) return null;
    final r = FieldReader(map, file, keyPath, issues);
    r.warnUnknownKeys(const ['cmd', 'versionCmd']);
    final cmd = r.str('cmd', required: true);
    final versionCmd = r.str('versionCmd');
    if (cmd == null) return null;
    return ToolchainSpec(name: name, cmd: cmd, versionCmd: versionCmd);
  }
}

/// Where gate commands run: on this machine or on a remote CI runner.
class RunnerSpec {
  /// Runner id referenced by workspace projects.
  final String id;

  /// local | codemagic.
  final String kind;

  /// Free labels (e.g. `macos`, `ios`).
  final List<String> labels;

  /// Environment variable holding the runner API token (codemagic).
  final String? tokenEnv;

  /// Optional API base of the runner service.
  final String? baseUrl;

  /// Creates a runner spec.
  const RunnerSpec({
    required this.id,
    required this.kind,
    this.labels = const [],
    this.tokenEnv,
    this.baseUrl,
  });

  /// Parses a `runners.<id>` entry.
  static RunnerSpec? fromValue(
    String id,
    Object? value,
    String file,
    String keyPath,
    List<ValidationIssue> issues,
  ) {
    final map = asStringMap(value, file, keyPath, issues);
    if (map == null) return null;
    final r = FieldReader(map, file, keyPath, issues);
    r.warnUnknownKeys(const ['kind', 'labels', 'tokenEnv', 'baseUrl']);
    final kind = r.oneOf('kind', kRunnerKinds, required: true);
    final labels = r.stringList('labels');
    final tokenEnv = r.envName('tokenEnv');
    final baseUrl = r.str('baseUrl');
    if (kind == 'codemagic' && tokenEnv == null) {
      r.error('tokenEnv', 'is required for kind codemagic');
    }
    if (kind == null) return null;
    return RunnerSpec(id: id, kind: kind, labels: List.unmodifiable(labels), tokenEnv: tokenEnv, baseUrl: baseUrl);
  }
}

/// Machine-wide limits.
class MachineLimits {
  /// Runs the server executes in parallel.
  final int maxConcurrentRuns;

  /// Wall-time budget of one run (time in waiting_human excluded).
  final Duration maxRunWallTime;

  /// Default timeout of one shell command.
  final Duration commandTimeout;

  /// Characters per token of request estimates (default 2.2).
  final double charsPerToken;

  /// Estimated input budget of one review mapper call (default 700000; the run file overrides it).
  final int reviewBudgetTokens;

  /// Estimated input of one review mapper call above which doctor and the review step warn (default 500000).
  final int reviewWarnTokens;

  /// Creates limits.
  const MachineLimits({
    this.maxConcurrentRuns = 2,
    this.maxRunWallTime = const Duration(hours: 6),
    this.commandTimeout = const Duration(minutes: 20),
    this.charsPerToken = kDefaultCharsPerToken,
    this.reviewBudgetTokens = kDefaultReviewBudgetTokens,
    this.reviewWarnTokens = kDefaultReviewWarnTokens,
  });

  /// Parses `limits` (defaults when [r] is null).
  static MachineLimits fromReader(FieldReader? r) {
    if (r == null) return const MachineLimits();
    r.warnUnknownKeys(const [
      'maxConcurrentRuns',
      'maxRunWallTime',
      'commandTimeout',
      'charsPerToken',
      'reviewBudgetTokens',
      'reviewWarnTokens',
    ]);
    return MachineLimits(
      maxConcurrentRuns: r.intOr('maxConcurrentRuns', 2, min: 1),
      maxRunWallTime: r.durationOr('maxRunWallTime', const Duration(hours: 6)),
      commandTimeout: r.durationOr('commandTimeout', const Duration(minutes: 20)),
      charsPerToken: _charsPerToken(r),
      reviewBudgetTokens: r.intOr('reviewBudgetTokens', kDefaultReviewBudgetTokens, min: 1),
      reviewWarnTokens: r.intOr('reviewWarnTokens', kDefaultReviewWarnTokens, min: 1),
    );
  }

  static double _charsPerToken(FieldReader r) {
    final value = r.number('charsPerToken');
    if (value == null) return kDefaultCharsPerToken;
    if (!value.isFinite || value <= 0) {
      r.error('charsPerToken', 'must be a positive number of characters per token, got $value');
      return kDefaultCharsPerToken;
    }
    return value;
  }
}

/// SMTP notification settings; all secrets are environment variable names.
class MailSpec {
  /// Env var with the SMTP host.
  final String hostEnv;

  /// Env var with the SMTP port (optional).
  final String? portEnv;

  /// Env var with the SMTP user.
  final String userEnv;

  /// Env var with the SMTP password.
  final String passEnv;

  /// Recipient address.
  final String to;

  /// Sender address (optional, defaults to the SMTP user).
  final String? from;

  /// Creates a mail spec.
  const MailSpec({
    required this.hostEnv,
    this.portEnv,
    required this.userEnv,
    required this.passEnv,
    required this.to,
    this.from,
  });

  /// Parses `mail`; null when incomplete (issues recorded).
  static MailSpec? fromReader(FieldReader r) {
    r.warnUnknownKeys(const ['hostEnv', 'portEnv', 'userEnv', 'passEnv', 'to', 'from']);
    final hostEnv = r.envName('hostEnv', required: true);
    final portEnv = r.envName('portEnv');
    final userEnv = r.envName('userEnv', required: true);
    final passEnv = r.envName('passEnv', required: true);
    final to = r.str('to', required: true);
    final from = r.str('from');
    if (hostEnv == null || userEnv == null || passEnv == null || to == null) return null;
    return MailSpec(hostEnv: hostEnv, portEnv: portEnv, userEnv: userEnv, passEnv: passEnv, to: to, from: from);
  }
}

/// `machine/machine.yaml`: what this machine has (providers, toolchains,
/// runners, limits, prices, model profiles).
class MachineConfig {
  /// The file this config was loaded from.
  final String file;

  /// Machine name (logs, reports).
  final String name;

  /// Gantry home: run folders live under `<home>/runs`.
  final String home;

  /// Providers by id.
  final Map<String, ProviderSpec> providers;

  /// Toolchains by name.
  final Map<String, ToolchainSpec> toolchains;

  /// Runners by id; always contains `local`.
  final Map<String, RunnerSpec> runners;

  /// Machine limits.
  final MachineLimits limits;

  /// Explicit PATH entries for child processes (optional).
  final List<String> pathDirs;

  /// Mail notification settings (optional).
  final MailSpec? mail;

  /// Price overrides by model prefix.
  final Map<String, TokenPrice> prices;

  /// Model profiles keyed by `providerId:model` (exact route) or `providerId` (provider default).
  final Map<String, ModelProfile> models;

  /// Creates a machine config.
  const MachineConfig({
    required this.file,
    required this.name,
    required this.home,
    this.providers = const {},
    this.toolchains = const {},
    this.runners = const {'local': RunnerSpec(id: 'local', kind: 'local')},
    this.limits = const MachineLimits(),
    this.pathDirs = const [],
    this.mail,
    this.prices = const {},
    this.models = const {},
  });

  /// Toolchain name -> command, for gate template rendering.
  Map<String, String> get toolchainCommands => {for (final t in toolchains.values) t.name: t.cmd};

  /// Built-in prices merged with this machine's overrides.
  PriceTable get priceTable => PriceTable.defaults().merge(prices);

  /// The profile of [route] (`providerId:model`): the exact route entry, else the provider default, else the built-ins.
  ModelProfile profileFor(String route) {
    final r = route.trim();
    final exact = models[r];
    if (exact != null) return exact;
    final idx = r.indexOf(':');
    final provider = (idx < 0 ? r : r.substring(0, idx)).trim();
    return models[provider] ?? ModelProfile.builtIn;
  }

  /// The input limit in tokens of [route] (`providerId:model`), resolved like [profileFor] (default 1000000).
  int inputLimitFor(String route) => profileFor(route).effectiveInputLimitTokens;

  /// Parses `machine.yaml`; null when unusable (issues recorded).
  static MachineConfig? fromMap(Map<String, dynamic> map, String file, List<ValidationIssue> issues) {
    checkFormatVersion(map, file, issues);
    final r = FieldReader(map, file, '', issues);
    r.warnUnknownKeys(const [
      'gantry',
      'name',
      'home',
      'providers',
      'toolchains',
      'runners',
      'limits',
      'pathDirs',
      'mail',
      'prices',
      'models',
    ]);
    final name = r.str('name', required: true);
    final home = r.str('home', required: true);
    final providers = r.mapOf('providers', (id, v, kp) => ProviderSpec.fromValue(id, v, file, kp, issues));
    final toolchains = r.mapOf('toolchains', (n, v, kp) => ToolchainSpec.fromValue(n, v, file, kp, issues));
    final runners = r.mapOf('runners', (id, v, kp) => RunnerSpec.fromValue(id, v, file, kp, issues));
    runners.putIfAbsent('local', () => const RunnerSpec(id: 'local', kind: 'local'));
    final limits = MachineLimits.fromReader(r.child('limits'));
    final pathDirs = r.stringList('pathDirs');
    final mailReader = r.child('mail');
    final mail = mailReader == null ? null : MailSpec.fromReader(mailReader);
    final prices = r.mapOf<TokenPrice>('prices', (model, v, kp) {
      final m = asStringMap(v, file, kp, issues, expected: 'a map {in, out} in \$ per million tokens');
      if (m == null) return null;
      final pr = FieldReader(m, file, kp, issues);
      pr.warnUnknownKeys(const ['in', 'out']);
      final input = pr.number('in', required: true, min: 0);
      final output = pr.number('out', required: true, min: 0);
      if (input == null || output == null) return null;
      return TokenPrice(input, output);
    }, simpleKeys: false);
    final rawProviders = map['providers'];
    final providerIds = rawProviders is Map ? {for (final k in rawProviders.keys) '$k'} : providers.keys.toSet();
    final models = r.mapOf<ModelProfile>('models', (key, v, kp) {
      final idx = key.indexOf(':');
      final providerId = (idx < 0 ? key : key.substring(0, idx)).trim();
      final model = idx < 0 ? '' : key.substring(idx + 1).trim();
      if (providerId.isEmpty || (idx >= 0 && model.isEmpty)) {
        issues.add(ValidationIssue.error(file, kp, 'must be keyed by "providerId:model" or "providerId", got "$key"'));
        return null;
      }
      if (!providerIds.contains(providerId)) {
        final known = providerIds.toList()..sort();
        issues.add(
          ValidationIssue.error(
            file,
            kp,
            'unknown provider "$providerId" (machine providers: ${known.isEmpty ? '(none)' : known.join(', ')})',
          ),
        );
        return null;
      }
      return ModelProfile.fromValue(key, v, file, kp, issues);
    }, simpleKeys: false);
    if (name == null || home == null) return null;
    return MachineConfig(
      file: file,
      name: name,
      home: home,
      providers: Map.unmodifiable(providers),
      toolchains: Map.unmodifiable(toolchains),
      runners: Map.unmodifiable(runners),
      limits: limits,
      pathDirs: List.unmodifiable(pathDirs),
      mail: mail,
      prices: Map.unmodifiable(prices),
      models: Map.unmodifiable(models),
    );
  }
}
