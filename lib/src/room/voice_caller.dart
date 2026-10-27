import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart' show MachineConfig;
import 'package:gantry_platform_kernel/gantry_platform_kernel.dart' show providerKeyForRoute;
import 'package:ohlhof_software_ai_core/call.dart';
import 'package:ohlhof_software_ai_core/providers.dart' show StructuredProvider;
import 'package:ohlhof_software_ai_core/schema.dart';
import 'package:ohlhof_software_ai_core/usage.dart';

import 'path_roots.dart';
import 'room_docs.dart';
import 'voice_config.dart';

/// Max chars of one doc attached to a voice call.
const int kVoiceDocCapChars = 8000;

/// Whether a voice can be called right now.
class VoiceAvailability {
  /// Creates the record.
  const VoiceAvailability({required this.voiceId, required this.available, this.reason = '', this.routeLabel = ''});

  /// The voice id.
  final String voiceId;

  /// True when route and provider are present.
  final bool available;

  /// Why the voice is unavailable (empty when available).
  final String reason;

  /// The configured route label (empty without a route).
  final String routeLabel;
}

/// Thrown when a configured voice cannot be called (no route or missing provider).
class VoiceUnavailableException implements Exception {
  /// Creates the exception.
  const VoiceUnavailableException(this.voiceId, this.reason);

  /// The voice id.
  final String voiceId;

  /// Why it is unavailable.
  final String reason;

  @override
  String toString() => "voice '$voiceId' is unavailable: $reason";
}

/// The answer of one voice call.
class VoiceReply {
  /// Creates a reply.
  const VoiceReply({
    required this.voiceId,
    required this.routeLabel,
    required this.answer,
    required this.json,
    required this.usage,
    required this.providerId,
  });

  /// The voice that answered.
  final String voiceId;

  /// The route the call ran on.
  final String routeLabel;

  /// The `answer` field of the output (empty when missing).
  final String answer;

  /// The full decoded output.
  final Map<String, dynamic> json;

  /// Token and duration accounting.
  final CallUsage usage;

  /// The provider that executed the call.
  final String providerId;
}

/// The structured call part of a voice: its instructions plus an `answer` string and optional extra properties.
class VoiceAnswerPart implements StructuredCallPart {
  /// Creates the part.
  VoiceAnswerPart({required this.instructions, this.extraProperties = const []});

  /// The system instructions of the voice.
  final String instructions;

  /// Additional output properties (tool requests, condenser fields, ...).
  final List<JsonProperty> extraProperties;

  @override
  String get systemInstructions => instructions;

  @override
  List<JsonProperty> get properties => [StringProperty('answer'), ...extraProperties];

  @override
  String get outputName => 'room_voice_answer';

  @override
  String get outputDescription => 'The answer of one commando room voice.';
}

/// The state of one voice in a room.
class VoiceState {
  /// Creates the state.
  const VoiceState({
    required this.voiceId,
    required this.turnsSinceLastSpoke,
    required this.everSpoke,
    required this.nudge,
    required this.available,
    this.reason = '',
    this.docErrors = const [],
  });

  /// The voice id.
  final String voiceId;

  /// Turns after the last turn of this voice (all turns when it never spoke).
  final int turnsSinceLastSpoke;

  /// True when the voice has spoken in the room.
  final bool everSpoke;

  /// True when the turns since it last spoke exceed the nudge threshold.
  final bool nudge;

  /// True when the voice can be called.
  final bool available;

  /// Why the voice is unavailable (empty when available).
  final String reason;

  /// The configured docs of the voice that are missing or unreadable.
  final List<RoomDocError> docErrors;

  /// JSON representation; `docErrors` is always present (empty list when none).
  Map<String, Object?> toJson() => {
    'voiceId': voiceId,
    'turnsSinceLastSpoke': turnsSinceLastSpoke,
    'everSpoke': everSpoke,
    'nudge': nudge,
    'available': available,
    'reason': reason,
    'docErrors': [for (final e in docErrors) e.toJson()],
  };
}

/// Calls one configured voice with a structured answer schema on its resolved provider.
class VoiceCaller {
  /// Creates the caller; [providers] are keyed like `buildProviders` returns them, [roots] default to the parent of the config root.
  VoiceCaller({
    required this.config,
    required Map<String, StructuredProvider> providers,
    this.machine,
    PathRoots? roots,
  }) : providers = Map.unmodifiable(providers),
       roots = roots ?? PathRoots([Directory(config.configRoot).parent.path]);

  /// The voice configuration.
  final VoiceConfig config;

  /// Providers by provider map key.
  final Map<String, StructuredProvider> providers;

  /// The machine config used for route-specific provider keys (optional).
  final MachineConfig? machine;

  /// Read roots doc paths must resolve inside.
  final PathRoots roots;

  StructuredProvider? _providerFor(VoiceSpec spec) {
    final route = spec.route;
    if (route == null) return null;
    final m = machine;
    final key = m != null ? providerKeyForRoute(m, route) : route.providerId;
    return providers[key] ?? providers[route.providerId];
  }

  /// The missing or unreadable configured docs of [spec].
  List<RoomDocError> docErrorsFor(VoiceSpec spec) =>
      checkRoomDocs(spec.docs, configRoot: config.configRoot, roots: roots);

  /// The availability of voice [id]; throws `UnknownVoiceException` for unknown ids, never for missing providers.
  VoiceAvailability availability(String id) {
    final spec = config.voice(id);
    final route = spec.route;
    if (route == null) {
      return VoiceAvailability(
        voiceId: id,
        available: false,
        reason: 'no route configured (set route or defaultRoute in room/voices.yaml)',
      );
    }
    if (_providerFor(spec) == null) {
      return VoiceAvailability(
        voiceId: id,
        available: false,
        reason: "provider '${route.providerId}' is not configured or its key env is not set",
        routeLabel: route.label,
      );
    }
    return VoiceAvailability(voiceId: id, available: true, routeLabel: route.label);
  }

  /// The availability of every configured voice.
  List<VoiceAvailability> availabilityAll() => [for (final id in config.ids) availability(id)];

  /// Calls voice [voiceId] once; memory sections are dropped for memory policy none, docs load within the docs budget and missing docs appear as `[doc missing: path]` sections.
  Future<VoiceReply> call(
    String voiceId, {
    required String prompt,
    String lastLeadAnswer = '',
    List<String> memorySections = const [],
    List<JsonProperty> extraProperties = const [],
    String extraInstructions = '',
  }) async {
    final spec = config.voice(voiceId);
    final avail = availability(voiceId);
    final provider = _providerFor(spec);
    final route = spec.route;
    if (!avail.available || provider == null || route == null) {
      throw VoiceUnavailableException(voiceId, avail.reason);
    }
    final base = config.systemPromptFor(voiceId);
    final instructions = extraInstructions.trim().isEmpty ? base : '$base\n\n$extraInstructions';
    final sections = <String>[
      if (spec.memory != VoiceMemoryPolicy.none) ...memorySections,
      if (lastLeadAnswer.trim().isNotEmpty) '[last lead answer]\n$lastLeadAnswer',
    ];
    final loaded = loadRoomDocsChecked(
      spec.docs,
      configRoot: config.configRoot,
      roots: roots,
      budgetTokens: config.settings.docsBudgetTokens,
    );
    for (final doc in loaded.docs) {
      sections.add(doc.toContextItem().render());
    }
    for (final error in loaded.errors) {
      sections.add(error.toContextItem().render());
    }
    final part = VoiceAnswerPart(instructions: instructions, extraProperties: extraProperties);
    final result = await provider.execute(
      StructuredRequest(
        part: part,
        input: prompt,
        model: route.model,
        maxTokens: spec.maxTokens,
        contextSections: sections,
      ),
    );
    final answer = result.json['answer'];
    return VoiceReply(
      voiceId: voiceId,
      routeLabel: route.label,
      answer: answer is String ? answer : '',
      json: result.json,
      usage: result.usage,
      providerId: result.providerId,
    );
  }

  /// One state per configured voice from the voice ids of a room's turns in order (null or empty = Frank), with its doc errors.
  List<VoiceState> voiceStates(List<String?> turnVoices) {
    final out = <VoiceState>[];
    for (final id in config.ids) {
      final last = turnVoices.lastIndexWhere((v) => v == id);
      final count = last < 0 ? turnVoices.length : turnVoices.length - 1 - last;
      final avail = availability(id);
      out.add(
        VoiceState(
          voiceId: id,
          turnsSinceLastSpoke: count,
          everSpoke: last >= 0,
          nudge: count > config.nudgeThreshold,
          available: avail.available,
          reason: avail.reason,
          docErrors: docErrorsFor(config.voice(id)),
        ),
      );
    }
    return out;
  }
}

/// One start-up report line per missing or unreadable doc of every configured voice, in configuration order: `room: voice ID doc missing: PATH (REASON)`.
List<String> voiceDocCheckLines(VoiceCaller caller) {
  final lines = <String>[];
  for (final spec in caller.config.voices.values) {
    for (final e in caller.docErrorsFor(spec)) {
      lines.add('room: voice ${spec.id} doc missing: ${e.path} (${e.reason})');
    }
  }
  return lines;
}
