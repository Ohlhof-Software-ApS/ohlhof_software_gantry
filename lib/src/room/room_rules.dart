import 'dart:io';

/// Folder name below `<configRoot>/room` that holds the prompt rules files.
const String kRoomRulesDirName = 'rules';

/// Rules file replacing the provenance rule block of every voice call input.
const String kRoomRulesProvenanceFile = 'provenance.md';

/// Rules file replacing the memory and provenance block of the lead system prompt.
const String kRoomRulesMemoryFile = 'memory.md';

/// Rules file replacing the tool help of both Tools variants (open and forced).
const String kRoomRulesToolsFile = 'tools.md';

/// The prompt block overrides read from `<configRoot>/room/rules`; a null field means the built-in text applies.
class RoomRules {
  /// Creates rules with the given overrides (null = built-in text).
  const RoomRules({this.provenance, this.memory, this.tools});

  /// Rules without any override: every block uses its built-in text.
  const RoomRules.none() : provenance = null, memory = null, tools = null;

  /// Override of the provenance rule block, or null.
  final String? provenance;

  /// Override of the lead memory and provenance block, or null.
  final String? memory;

  /// Override of the tool help in both Tools variants, or null.
  final String? tools;

  /// The rules folder of [configRoot]: `configRoot/room/rules` (absolute, trailing slashes stripped).
  static String dirPath(String configRoot) {
    var p = configRoot.trim();
    if (!p.startsWith('/')) p = '${Directory.current.path}/$p';
    while (p.length > 1 && p.endsWith('/')) {
      p = p.substring(0, p.length - 1);
    }
    return '$p/room/$kRoomRulesDirName';
  }

  static String? _read(String path) {
    try {
      final file = File(path);
      if (!file.existsSync()) return null;
      final text = file.readAsStringSync().trimRight();
      return text.trim().isEmpty ? null : text;
    } catch (_) {
      return null;
    }
  }

  /// Loads the three rules files of [configRoot]; a missing, unreadable or blank file gives null; never throws.
  static RoomRules load(String configRoot) {
    final String dir;
    try {
      dir = dirPath(configRoot);
    } catch (_) {
      return const RoomRules.none();
    }
    return RoomRules(
      provenance: _read('$dir/$kRoomRulesProvenanceFile'),
      memory: _read('$dir/$kRoomRulesMemoryFile'),
      tools: _read('$dir/$kRoomRulesToolsFile'),
    );
  }

  /// The provenance override, else [builtIn].
  String provenanceOr(String builtIn) => provenance ?? builtIn;

  /// The memory override, else [builtIn].
  String memoryOr(String builtIn) => memory ?? builtIn;

  /// The tools override, else [builtIn].
  String toolsOr(String builtIn) => tools ?? builtIn;
}
