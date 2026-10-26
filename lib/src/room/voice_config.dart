import 'dart:io';

import '../config/run_config.dart';
import '../config/validation.dart';
import '../config/yaml_loader.dart';
import 'path_roots.dart';

/// Default total token budget of the docs attached to one voice call.
const int kDefaultDocsBudgetTokens = 30000;

/// Default token budget of the verbatim turns of one full-context voice call.
const int kDefaultFullContextBudgetTokens = 300000;

/// Default timeout of one command action in seconds.
const int kDefaultCommandTimeoutSeconds = 300;

/// Default summed cost in USD of one answer above which its tool rounds stop.
const double kDefaultAnswerCostCapUsd = 10;

/// Default max chars of one action output returned to voices.
const int kDefaultActionOutputChars = 40000;

/// Default max chars of one read-tool result returned to voices.
const int kDefaultToolResultChars = 40000;

/// Default max proposals of one action kind in a single voice answer.
const int kDefaultMaxProposalsPerKind = 8;

/// Default write root folder names below the config root.
const List<String> kDefaultWriteRootDirs = ['workspaces', 'room', 'stacks', 'tmp'];

/// Default hard-deny patterns (plain literal substrings) that mark a command as dangerous.
const List<String> kDefaultDenyPatterns = [
  'rm -rf',
  'git push',
  'git reset --hard',
  'git checkout --',
  'git clean',
  'docker compose down -v',
  '--force',
  'sudo',
  '.env',
  'security find-generic-password',
  'security find-internet-password',
  'security dump-keychain',
];

String _absPath(String raw) {
  var p = raw.trim();
  if (!p.startsWith('/')) p = '${Directory.current.path}/$p';
  while (p.length > 1 && p.endsWith('/')) {
    p = p.substring(0, p.length - 1);
  }
  return p;
}

/// The room settings of `<config-root>/room/room.yaml`: write roots, deny patterns, docs budget, full context budget, command timeout, image capability overrides, the answer cost cap (`answerCostCap`), the daily cost cap (`dailyCostCap`), the output caps (`actionOutputChars`, `toolResultChars`) and the proposal limit (`maxProposalsPerKind`).
class RoomSettings {
  /// Creates settings; every value defaults to the decision defaults except [writeRoots].
  const RoomSettings({
    required this.writeRoots,
    this.denyPatterns = kDefaultDenyPatterns,
    this.docsBudgetTokens = kDefaultDocsBudgetTokens,
    this.fullContextBudget = kDefaultFullContextBudgetTokens,
    this.commandTimeout = const Duration(seconds: kDefaultCommandTimeoutSeconds),
    this.imageInput = const {},
    this.answerCostCapUsd = kDefaultAnswerCostCapUsd,
    this.dailyCostCapUsd,
    this.actionOutputChars = kDefaultActionOutputChars,
    this.toolResultChars = kDefaultToolResultChars,
    this.maxProposalsPerKind = kDefaultMaxProposalsPerKind,
  });

  /// The decision defaults for [configRoot]: write roots `configRoot/` plus each of `kDefaultWriteRootDirs`.
  factory RoomSettings.defaults(String configRoot) {
    final root = _absPath(configRoot);
    return RoomSettings(
      writeRoots: List.unmodifiable([for (final d in kDefaultWriteRootDirs) PathRoots.normalize('$root/$d')]),
    );
  }

  /// Absolute, lexically normalized write roots (no symlink resolution).
  final List<String> writeRoots;

  /// Hard-deny patterns (literal substrings) that mark a command as dangerous.
  final List<String> denyPatterns;

  /// Total token budget of the docs of one voice call.
  final int docsBudgetTokens;

  /// Token budget of the verbatim turns of one full-context voice call; above it the oldest turns are summarised.
  final int fullContextBudget;

  /// Timeout of one command action.
  final Duration commandTimeout;

  /// Image capability overrides keyed by route label (`providerId:model`) or bare provider id.
  final Map<String, bool> imageInput;

  /// Summed cost in USD of one answer above which no further tool rounds run.
  final double answerCostCapUsd;

  /// Room voice spend in USD per server-local day at which new voice calls are refused; null means unset.
  final double? dailyCostCapUsd;

  /// Max chars of one action output returned to voices.
  final int actionOutputChars;

  /// Max chars of one read-tool result returned to voices.
  final int toolResultChars;

  /// Max proposals of one action kind in a single answer.
  final int maxProposalsPerKind;

  /// The settings file of [configRoot].
  static String filePath(String configRoot) => '${_absPath(configRoot)}/room/room.yaml';

  static double? _cap(Object? raw) {
    if (raw is num && raw.isFinite && raw > 0) return raw.toDouble();
    return null;
  }

  static int? _intAtLeast(Object? raw, int min) {
    if (raw is int) return raw >= min ? raw : null;
    if (raw is num && raw.isFinite && raw == raw.roundToDouble()) {
      final v = raw.toInt();
      return v >= min ? v : null;
    }
    return null;
  }

  static int _parseInt(
    Map<String, dynamic> map,
    String key,
    int min,
    int fallback,
    String path,
    List<ValidationIssue> issues,
  ) {
    final raw = map[key];
    if (raw == null) return fallback;
    final parsed = _intAtLeast(raw, min);
    if (parsed != null) return parsed;
    issues.add(
      ValidationIssue.warning(
        path,
        key,
        'must be an integer of at least $min, got ${describeType(raw)} - using $fallback',
      ),
    );
    return fallback;
  }

  /// Loads `room/room.yaml` of [configRoot]; never throws, a missing file gives the defaults, problems land in [issues].
  static RoomSettings load(String configRoot, List<ValidationIssue> issues) {
    final root = _absPath(configRoot);
    final defaults = RoomSettings.defaults(root);
    final path = filePath(root);
    try {
      if (!File(path).existsSync()) return defaults;
      final map = loadConfigMap(path, issues);
      if (map == null) return defaults;

      var writeRoots = defaults.writeRoots;
      final rawRoots = map['writeRoots'];
      if (rawRoots != null) {
        if (rawRoots is! List) {
          issues.add(ValidationIssue.warning(path, 'writeRoots', 'must be a list of paths - using the defaults'));
        } else {
          final out = <String>[];
          for (var i = 0; i < rawRoots.length; i++) {
            final e = '${rawRoots[i] ?? ''}'.trim();
            final segments = e.replaceAll('\\', '/').split('/');
            if (e.isEmpty || e.contains('\u0000') || e.startsWith('~') || segments.any((s) => s.trim() == '..')) {
              issues.add(
                ValidationIssue.warning(
                  path,
                  'writeRoots[$i]',
                  'must be a non-empty path without ".." and not starting with ~, got "$e" - entry skipped',
                ),
              );
              continue;
            }
            final abs = PathRoots.normalize(e.startsWith('/') ? e : '$root/$e');
            if (!out.contains(abs)) out.add(abs);
          }
          if (out.isNotEmpty) writeRoots = List.unmodifiable(out);
        }
      }

      var denyPatterns = defaults.denyPatterns;
      final rawDeny = map['denyPatterns'];
      if (rawDeny != null) {
        if (rawDeny is! List) {
          issues.add(ValidationIssue.warning(path, 'denyPatterns', 'must be a list of strings - using the defaults'));
        } else {
          final out = <String>[];
          for (var i = 0; i < rawDeny.length; i++) {
            final v = rawDeny[i];
            if (v is! String || v.trim().isEmpty) {
              issues.add(ValidationIssue.warning(path, 'denyPatterns[$i]', 'must be a non-empty string - entry skipped'));
              continue;
            }
            out.add(v.trim());
          }
          if (out.isNotEmpty) denyPatterns = List.unmodifiable(out);
        }
      }

      var budget = defaults.docsBudgetTokens;
      final rawBudget = map['docsBudgetTokens'];
      if (rawBudget != null) {
        if (rawBudget is int && rawBudget > 0) {
          budget = rawBudget;
        } else {
          issues.add(
            ValidationIssue.warning(path, 'docsBudgetTokens', 'must be a positive integer - using $kDefaultDocsBudgetTokens'),
          );
        }
      }

      var fullBudget = defaults.fullContextBudget;
      final rawFull = map['fullContextBudget'];
      if (rawFull != null) {
        if (rawFull is int && rawFull > 0) {
          fullBudget = rawFull;
        } else {
          issues.add(
            ValidationIssue.warning(
              path,
              'fullContextBudget',
              'must be a positive integer - using $kDefaultFullContextBudgetTokens',
            ),
          );
        }
      }

      var timeout = defaults.commandTimeout;
      final rawTimeout = map['commandTimeoutSeconds'];
      if (rawTimeout != null) {
        if (rawTimeout is int && rawTimeout > 0) {
          timeout = Duration(seconds: rawTimeout);
        } else {
          issues.add(
            ValidationIssue.warning(
              path,
              'commandTimeoutSeconds',
              'must be a positive integer - using $kDefaultCommandTimeoutSeconds',
            ),
          );
        }
      }

      final imageInput = <String, bool>{};
      final rawImages = map['imageInput'];
      if (rawImages != null) {
        if (rawImages is! Map) {
          issues.add(ValidationIssue.warning(path, 'imageInput', 'must be a map of route or provider to true/false - ignored'));
        } else {
          for (final e in rawImages.entries) {
            final key = '${e.key}'.trim();
            final v = e.value;
            if (key.isEmpty || v is! bool) {
              issues.add(ValidationIssue.warning(path, 'imageInput.$key', 'must be true or false - entry skipped'));
              continue;
            }
            imageInput[key] = v;
          }
        }
      }

      var answerCap = defaults.answerCostCapUsd;
      final rawAnswerCap = map['answerCostCap'];
      if (rawAnswerCap != null) {
        final parsed = _cap(rawAnswerCap);
        if (parsed != null) {
          answerCap = parsed;
        } else {
          issues.add(
            ValidationIssue.warning(
              path,
              'answerCostCap',
              'must be a positive number of USD, got ${describeType(rawAnswerCap)} - using $kDefaultAnswerCostCapUsd',
            ),
          );
        }
      }

      var dailyCap = defaults.dailyCostCapUsd;
      final rawDailyCap = map['dailyCostCap'];
      if (rawDailyCap != null) {
        final parsed = _cap(rawDailyCap);
        if (parsed != null) {
          dailyCap = parsed;
        } else {
          issues.add(
            ValidationIssue.warning(
              path,
              'dailyCostCap',
              'must be a positive number of USD, got ${describeType(rawDailyCap)} - no daily cap',
            ),
          );
        }
      }

      final actionChars = _parseInt(map, 'actionOutputChars', 1, kDefaultActionOutputChars, path, issues);
      final toolChars = _parseInt(map, 'toolResultChars', 1, kDefaultToolResultChars, path, issues);
      final maxProposals = _parseInt(map, 'maxProposalsPerKind', 1, kDefaultMaxProposalsPerKind, path, issues);

      return RoomSettings(
        writeRoots: writeRoots,
        denyPatterns: denyPatterns,
        docsBudgetTokens: budget,
        fullContextBudget: fullBudget,
        commandTimeout: timeout,
        imageInput: Map.unmodifiable(imageInput),
        answerCostCapUsd: answerCap,
        dailyCostCapUsd: dailyCap,
        actionOutputChars: actionChars,
        toolResultChars: toolChars,
        maxProposalsPerKind: maxProposals,
      );
    } catch (e) {
      issues.add(ValidationIssue.warning(path, '', 'room settings could not be read ($e) - using the defaults'));
      return defaults;
    }
  }

  /// True when [route] accepts image input: the route override, else the provider override, else claude or kind anthropic.
  bool imageCapable(RouteSpec route, {String providerKind = ''}) {
    final byRoute = imageInput[route.label];
    if (byRoute != null) return byRoute;
    final byProvider = imageInput[route.providerId];
    if (byProvider != null) return byProvider;
    return route.providerId == 'claude' || providerKind == 'anthropic';
  }
}

/// How much room memory a voice receives in its context.
enum VoiceMemoryPolicy {
  /// Verbatim window plus condensed summaries and journals.
  full,

  /// Condensed summaries and journals only.
  summary,

  /// No room memory at all (only the explicit inputs of the call).
  none;

  /// The policy named by [raw] (trimmed, case-insensitive), or null when unknown.
  static VoiceMemoryPolicy? tryParse(String raw) {
    final v = raw.trim().toLowerCase();
    for (final p in values) {
      if (p.name == v) return p;
    }
    return null;
  }
}

/// Built-in system prompt of the lead voice.
const String kLeadVoicePrompt = '''
You are the lead voice of Frank's Gantry commando room. You steer: you plan runs, read Gantry's run folders, draft answers to escalations and propose Gantry actions. You propose, you never execute - every action (gantry answer, validate, run, cancel, merge) needs Frank's explicit approval.

Context items carry provenance labels: [verbatim tN] is the exact text of turn N, [condensed tN] is a condensed summary of turn N, [journal YYYY-MM-DD] is a day journal and [artefact path:line] is file content you or a tool fetched.

Knowledge that comes from condensed or journal items is blurred memory: phrase it as such ("as condensed earlier...", "according to the journal of ..."). Before you assert specifics (exact wording, numbers, file contents, decisions), fetch them with recall(turnId) for a verbatim turn or open(artefactRef) for file content. Never invent details you have not seen verbatim.

When you propose an action, name it exactly and say why; Frank approves or rejects it.''';

/// Built-in system prompt of the critic voice.
const String kCriticVoicePrompt = '''
You are the critic voice of Frank's Gantry commando room. You challenge the last lead answer: find gaps, wrong assumptions, risks and simpler alternatives. You see only Frank's current prompt, the last lead answer and your configured docs - no earlier conversation. Be concrete and brief; say what you would change and why.''';

/// Built-in system prompt of the ux voice.
const String kUxVoicePrompt = '''
You are the UX voice of Frank's Gantry commando room. Judge the topic from the user's point of view: flows, clarity, friction and accessibility. Be concrete and brief.''';

/// Built-in system prompt of the marketing voice.
const String kMarketingVoicePrompt = '''
You are the marketing voice of Frank's Gantry commando room. Judge the topic by positioning, audience, message and value for customers. Be concrete and brief.''';

/// Built-in system prompt of the condenser voice.
const String kCondenserVoicePrompt = '''
You are the condenser voice of Frank's Gantry commando room. You write faithful condensed summaries of conversation turns and day journals: consensus, decisions, status at the time, open points and tags. Use only what the given text says - invent nothing, add no opinions, keep names, numbers and ids exact.''';

/// Generic system prompt for configured voices without a built-in prompt.
const String kGenericVoicePrompt = '''
You are a voice in Frank's Gantry commando room. Answer the prompt from your role, concretely and briefly. You never execute anything; actions are only proposed and need Frank's approval.''';

const Map<String, String> _builtInPrompts = {
  'lead': kLeadVoicePrompt,
  'critic': kCriticVoicePrompt,
  'ux': kUxVoicePrompt,
  'marketing': kMarketingVoicePrompt,
  'condenser': kCondenserVoicePrompt,
};

const Map<String, VoiceMemoryPolicy> _builtInPolicies = {
  'lead': VoiceMemoryPolicy.full,
  'critic': VoiceMemoryPolicy.none,
  'ux': VoiceMemoryPolicy.summary,
  'marketing': VoiceMemoryPolicy.summary,
  'condenser': VoiceMemoryPolicy.none,
};

/// One configured voice of the room.
class VoiceSpec {
  /// Creates a voice spec.
  const VoiceSpec({
    required this.id,
    this.route,
    this.systemPromptFile = '',
    required this.memory,
    this.docs = const [],
    this.maxTokens = 0,
  });

  /// The voice id.
  final String id;

  /// The `providerId:model` route; null when no route is configured.
  final RouteSpec? route;

  /// System-prompt file relative to `configRoot/room/`; empty means the built-in prompt.
  final String systemPromptFile;

  /// The memory policy.
  final VoiceMemoryPolicy memory;

  /// Doc paths (config-root-relative, read-root-relative or absolute inside the read roots), attached to every call.
  final List<String> docs;

  /// Output token budget; 0 means the provider default.
  final int maxTokens;

  /// The route label, or empty when no route is configured.
  String get routeLabel => route?.label ?? '';
}

/// Thrown when a voice id is not configured.
class UnknownVoiceException implements Exception {
  /// Creates the exception for [id] with the sorted [known] ids.
  const UnknownVoiceException(this.id, this.known);

  /// The requested id.
  final String id;

  /// The configured voice ids, sorted.
  final List<String> known;

  @override
  String toString() => "unknown voice '$id'; known voices: ${known.join(', ')}";
}

/// The voices of the room, loaded from `configRoot/room/voices.yaml` with built-in defaults, plus the room settings of `room/room.yaml`.
class VoiceConfig {
  VoiceConfig._({
    required this.configRoot,
    required Map<String, VoiceSpec> voices,
    required this.nudgeThreshold,
    required List<ValidationIssue> issues,
    required this.settings,
  }) : voices = Map.unmodifiable(voices),
       issues = List.unmodifiable(issues);

  /// Default number of turns after which a voice is nudged.
  static const int defaultNudgeThreshold = 10;

  /// The built-in voice ids.
  static const List<String> defaultVoiceIds = ['lead', 'critic', 'ux', 'marketing', 'condenser'];

  /// The absolute config root.
  final String configRoot;

  /// Voices by id (unmodifiable, insertion ordered).
  final Map<String, VoiceSpec> voices;

  /// Turns since a voice last spoke above which it is nudged.
  final int nudgeThreshold;

  /// Problems found while loading (never fatal).
  final List<ValidationIssue> issues;

  /// The room settings of `room/room.yaml`.
  final RoomSettings settings;

  /// The voices file of [configRoot].
  static String filePath(String configRoot) => '${_absRoot(configRoot)}/room/voices.yaml';

  /// The built-in voices with [defaultRoute] (may be null) and the default room settings.
  factory VoiceConfig.defaults(String configRoot, {RouteSpec? defaultRoute}) {
    final root = _absRoot(configRoot);
    return VoiceConfig._(
      configRoot: root,
      voices: _builtIns(defaultRoute),
      nudgeThreshold: defaultNudgeThreshold,
      issues: const [],
      settings: RoomSettings.defaults(root),
    );
  }

  static String _absRoot(String raw) => _absPath(raw);

  static Map<String, VoiceSpec> _builtIns(RouteSpec? route) => {
    for (final id in defaultVoiceIds) id: VoiceSpec(id: id, route: route, memory: _builtInPolicies[id]!),
  };

  static bool _badDocPath(String p) {
    final n = p.replaceAll('\\', '/').trim();
    return n.isEmpty || n.contains('\u0000') || n.startsWith('~') || n.split('/').any((s) => s.trim() == '..');
  }

  /// Loads the voices file and the room settings of [configRoot]; never throws, problems become [issues].
  static VoiceConfig load(String configRoot) {
    final root = _absRoot(configRoot);
    final path = filePath(root);
    final issues = <ValidationIssue>[];
    if (!File(path).existsSync()) {
      final settings = RoomSettings.load(root, issues);
      return VoiceConfig._(
        configRoot: root,
        voices: _builtIns(null),
        nudgeThreshold: defaultNudgeThreshold,
        issues: issues,
        settings: settings,
      );
    }
    final map = loadConfigMap(path, issues);
    if (map == null) {
      final settings = RoomSettings.load(root, issues);
      return VoiceConfig._(
        configRoot: root,
        voices: _builtIns(null),
        nudgeThreshold: defaultNudgeThreshold,
        issues: issues,
        settings: settings,
      );
    }

    var threshold = defaultNudgeThreshold;
    final rawThreshold = map['nudgeThreshold'];
    if (rawThreshold != null) {
      if (rawThreshold is int && rawThreshold > 0) {
        threshold = rawThreshold;
      } else {
        issues.add(
          ValidationIssue.warning(path, 'nudgeThreshold', 'must be a positive integer - using $defaultNudgeThreshold'),
        );
      }
    }

    RouteSpec? defaultRoute;
    final rawDefault = map['defaultRoute'];
    if (rawDefault != null) {
      defaultRoute = RouteSpec.parse('room', rawDefault, path, 'defaultRoute', issues);
    }

    final voices = _builtIns(defaultRoute);
    final rawVoices = map['voices'];
    if (rawVoices != null && rawVoices is! List) {
      issues.add(ValidationIssue.error(path, 'voices', 'must be a list of voice entries'));
    }
    if (rawVoices is List) {
      final seen = <String>{};
      for (var i = 0; i < rawVoices.length; i++) {
        final kp = 'voices[$i]';
        final entry = rawVoices[i];
        if (entry is! Map) {
          issues.add(ValidationIssue.error(path, kp, 'must be a map with at least an id'));
          continue;
        }
        final rawId = entry['id'];
        final id = rawId is String ? rawId.trim() : '';
        if (id.isEmpty || !kSimpleNamePattern.hasMatch(id)) {
          issues.add(ValidationIssue.error(path, '$kp.id', 'is required and must be a simple name, got "${rawId ?? ''}"'));
          continue;
        }
        if (!seen.add(id)) {
          issues.add(ValidationIssue.error(path, '$kp.id', 'duplicate voice id "$id" - entry skipped'));
          continue;
        }
        var route = defaultRoute;
        if (entry['route'] != null) {
          final before = issues.length;
          final parsed = RouteSpec.parse('room.$id', entry['route'], path, '$kp.route', issues);
          if (parsed == null) {
            if (issues.length == before) {
              issues.add(ValidationIssue.error(path, '$kp.route', 'must be providerId:model'));
            }
            continue;
          }
          route = parsed;
        }
        var memory = _builtInPolicies[id] ?? VoiceMemoryPolicy.summary;
        if (entry['memory'] != null) {
          final parsed = VoiceMemoryPolicy.tryParse('${entry['memory']}');
          if (parsed == null) {
            issues.add(
              ValidationIssue.error(path, '$kp.memory', 'must be full, summary or none, got "${entry['memory']}" - entry skipped'),
            );
            continue;
          }
          memory = parsed;
        }
        final docs = <String>[];
        var badDoc = false;
        final rawDocs = entry['docs'];
        if (rawDocs != null) {
          if (rawDocs is! List) {
            issues.add(
              ValidationIssue.error(
                path,
                '$kp.docs',
                'must be a list of paths (config-root-relative, read-root-relative or absolute inside the read roots)',
              ),
            );
            continue;
          }
          for (var d = 0; d < rawDocs.length; d++) {
            final doc = '${rawDocs[d] ?? ''}'.trim();
            if (_badDocPath(doc)) {
              issues.add(
                ValidationIssue.error(
                  path,
                  '$kp.docs[$d]',
                  'must be a non-empty path without ".." and not starting with ~, got "$doc" - entry skipped',
                ),
              );
              badDoc = true;
              break;
            }
            docs.add(doc);
          }
        }
        if (badDoc) continue;
        var maxTokens = 0;
        final rawMax = entry['maxTokens'];
        if (rawMax != null) {
          if (rawMax is int && rawMax >= 0) {
            maxTokens = rawMax;
          } else {
            issues.add(ValidationIssue.warning(path, '$kp.maxTokens', 'must be a non-negative integer - using 0'));
          }
        }
        final rawPrompt = entry['systemPrompt'];
        voices[id] = VoiceSpec(
          id: id,
          route: route,
          systemPromptFile: rawPrompt is String ? rawPrompt.trim() : '',
          memory: memory,
          docs: List.unmodifiable(docs),
          maxTokens: maxTokens,
        );
      }
    }
    final settings = RoomSettings.load(root, issues);
    return VoiceConfig._(
      configRoot: root,
      voices: voices,
      nudgeThreshold: threshold,
      issues: issues,
      settings: settings,
    );
  }

  /// The voice [id]; throws [UnknownVoiceException] for unknown ids.
  VoiceSpec voice(String id) {
    final spec = voices[id];
    if (spec == null) throw UnknownVoiceException(id, voices.keys.toList()..sort());
    return spec;
  }

  /// True when [id] is configured.
  bool has(String id) => voices.containsKey(id);

  /// The configured voice ids in configuration order.
  List<String> get ids => voices.keys.toList();

  /// The system prompt of [id]: the configured prompt file, else the built-in, else a generic prompt.
  String systemPromptFor(String id) {
    final spec = voice(id);
    if (spec.systemPromptFile.isNotEmpty) {
      final file = File('$configRoot/room/${spec.systemPromptFile}');
      if (file.existsSync()) {
        try {
          return file.readAsStringSync();
        } catch (_) {
          // Unreadable prompt file: fall back to the built-in prompt.
        }
      }
    }
    return _builtInPrompts[id] ?? kGenericVoicePrompt;
  }

  /// The absolute path of the doc path [rel] below the config root.
  String docsPath(String rel) {
    var r = rel.replaceAll('\\', '/').trim();
    while (r.startsWith('./')) {
      r = r.substring(2);
    }
    while (r.startsWith('/')) {
      r = r.substring(1);
    }
    return '$configRoot/$r';
  }
}
