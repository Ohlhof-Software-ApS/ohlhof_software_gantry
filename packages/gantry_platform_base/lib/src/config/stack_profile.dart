import 'validation.dart';

/// Values of `importCheck` and `surface`.
const List<String> kCodeLanguages = ['dart', 'ts', 'none'];

/// A stack profile: how Gantry detects, writes and gates one kind of
/// project. Built-ins live in builtin_stacks.dart; a
/// `<config-root>/stacks/<stack>.stack.yaml` replaces a built-in entirely.
class StackProfile {
  /// Stack id (`flutter`, `dart`, `vite-react`, `node-lab`, ...).
  final String stack;

  /// Marker files that identify the stack in a project root.
  final List<String> detect;

  /// Main toolchain name (machine toolchain / gate placeholder).
  final String toolchain;

  /// The manifest file (read-only for every write; packages become manual tasks).
  final String manifest;

  /// Import checker language: dart | ts | none.
  final String importCheck;

  /// Surface extractor language: dart | ts | none.
  final String surface;

  /// Extensions (lower-case, leading dot) generated code may have.
  final List<String> writeExtensions;

  /// Gate level -> command template with `{toolchain}` placeholders.
  final Map<String, String> gates;

  /// Output fragments that classify a gate failure as environment failure.
  final List<String> envPatterns;

  /// Where the profile came from (built-in label or override path).
  final String sourceFile;

  /// Creates a stack profile.
  const StackProfile({
    required this.stack,
    this.detect = const [],
    required this.toolchain,
    required this.manifest,
    this.importCheck = 'none',
    this.surface = 'none',
    this.writeExtensions = const [],
    this.gates = const {},
    this.envPatterns = const [],
    required this.sourceFile,
  });

  static final RegExp _placeholder = RegExp(r'\{([A-Za-z0-9_.-]+)\}');

  /// The gate levels this stack defines.
  Set<String> get gateLevels => gates.keys.toSet();

  /// True when [level] is a gate level of this stack.
  bool hasGate(String level) => gates.containsKey(level);

  /// The command of [level] with every `{name}` replaced by the machine
  /// toolchain command; unknown placeholders expand to their bare name
  /// (`{npx}` -> `npx`). Null when the level does not exist.
  String? renderGate(String level, Map<String, String> toolchainCommands) {
    final template = gates[level];
    if (template == null) return null;
    return template.replaceAllMapped(_placeholder, (m) => toolchainCommands[m.group(1)!] ?? m.group(1)!);
  }

  /// Placeholder names used by [template].
  static Set<String> placeholdersOf(String template) =>
      _placeholder.allMatches(template).map((m) => m.group(1)!).toSet();

  /// Parses a `*.stack.yaml` map; null when unusable (issues recorded).
  static StackProfile? fromMap(Map<String, dynamic> map, String file, List<ValidationIssue> issues) {
    checkFormatVersion(map, file, issues);
    final r = FieldReader(map, file, '', issues);
    r.warnUnknownKeys(const [
      'gantry',
      'stack',
      'detect',
      'toolchain',
      'manifest',
      'importCheck',
      'surface',
      'writeExtensions',
      'gates',
      'envPatterns',
    ]);
    final stack = r.str('stack', required: true);
    if (stack != null && !kSimpleNamePattern.hasMatch(stack)) {
      r.error('stack', '"$stack" is not a valid stack id (letters, digits, _ . -)');
    }
    final detect = r.stringList('detect');
    final toolchain = r.str('toolchain', required: true);
    final manifest = r.str('manifest', required: true);
    final importCheck = r.oneOf('importCheck', kCodeLanguages, fallback: 'none') ?? 'none';
    final surface = r.oneOf('surface', kCodeLanguages, fallback: 'none') ?? 'none';
    final writeExtensions = <String>[];
    for (final raw in r.stringList('writeExtensions')) {
      final lower = raw.toLowerCase();
      final ext = lower.startsWith('.') ? lower : '.$lower';
      if (!writeExtensions.contains(ext)) writeExtensions.add(ext);
    }
    final gates = r.mapOf<String>('gates', (level, v, kp) {
      if (v == null || v is Map || v is List || '$v'.trim().isEmpty) {
        issues.add(
          ValidationIssue.error(file, kp, 'must be a non-empty command template like "{dart} analyze"'),
        );
        return null;
      }
      return '$v'.trim();
    });
    final envPatterns = r.stringList('envPatterns');
    if (stack == null || toolchain == null || manifest == null || !kSimpleNamePattern.hasMatch(stack)) {
      return null;
    }
    return StackProfile(
      stack: stack,
      detect: List.unmodifiable(detect),
      toolchain: toolchain,
      manifest: manifest,
      importCheck: importCheck,
      surface: surface,
      writeExtensions: List.unmodifiable(writeExtensions),
      gates: Map.unmodifiable(gates),
      envPatterns: List.unmodifiable(envPatterns),
      sourceFile: file,
    );
  }
}
