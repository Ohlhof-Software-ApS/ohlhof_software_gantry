import 'dart:io';

import '../config/run_config.dart';
import '../config/validation.dart';
import '../config/yaml_loader.dart';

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

  /// Doc paths relative to the config root, attached to every call.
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

/// The voices of the room, loaded from `configRoot/room/voices.yaml` with built-in defaults.
class VoiceConfig {
  VoiceConfig._({
    required this.configRoot,
    required Map<String, VoiceSpec> voices,
    required this.nudgeThreshold,
    required List<ValidationIssue> issues,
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

  /// The voices file of [configRoot].
  static String filePath(String configRoot) => '${_absRoot(configRoot)}/room/voices.yaml';

  /// The built-in voices with [defaultRoute] (may be null).
  factory VoiceConfig.defaults(String configRoot, {RouteSpec? defaultRoute}) => VoiceConfig._(
    configRoot: _absRoot(configRoot),
    voices: _builtIns(defaultRoute),
    nudgeThreshold: defaultNudgeThreshold,
    issues: const [],
  );

  static String _absRoot(String raw) {
    var p = raw.trim();
    if (!p.startsWith('/')) p = '${Directory.current.path}/$p';
    while (p.length > 1 && p.endsWith('/')) {
      p = p.substring(0, p.length - 1);
    }
    return p;
  }

  static Map<String, VoiceSpec> _builtIns(RouteSpec? route) => {
    for (final id in defaultVoiceIds) id: VoiceSpec(id: id, route: route, memory: _builtInPolicies[id]!),
  };

  static bool _badDocPath(String p) {
    final n = p.replaceAll('\\', '/').trim();
    return n.isEmpty || n.startsWith('/') || n.split('/').contains('..');
  }

  /// Loads the voices file of [configRoot]; never throws, problems become [issues].
  static VoiceConfig load(String configRoot) {
    final root = _absRoot(configRoot);
    final path = filePath(root);
    if (!File(path).existsSync()) return VoiceConfig.defaults(root);
    final issues = <ValidationIssue>[];
    final map = loadConfigMap(path, issues);
    if (map == null) {
      return VoiceConfig._(
        configRoot: root,
        voices: _builtIns(null),
        nudgeThreshold: defaultNudgeThreshold,
        issues: issues,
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
            issues.add(ValidationIssue.error(path, '$kp.docs', 'must be a list of paths relative to the config root'));
            continue;
          }
          for (var d = 0; d < rawDocs.length; d++) {
            final doc = '${rawDocs[d] ?? ''}'.trim();
            if (_badDocPath(doc)) {
              issues.add(
                ValidationIssue.error(path, '$kp.docs[$d]', 'must be a relative path without "..", got "$doc" - entry skipped'),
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
    return VoiceConfig._(configRoot: root, voices: voices, nudgeThreshold: threshold, issues: issues);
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
