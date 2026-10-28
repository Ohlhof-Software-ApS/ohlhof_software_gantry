import 'stack_profile.dart';
import 'validation.dart';
import 'yaml_loader.dart';

/// Built-in profile for Flutter apps.
const String kFlutterStackYaml = '''
gantry: 0
stack: flutter
detect: [pubspec.yaml]
toolchain: flutter
manifest: pubspec.yaml
importCheck: dart
surface: dart
writeExtensions: [.dart]
gates:
  static: "{flutter} analyze"
  unit: "{flutter} test"
  integration: "{flutter} test integration_test"
envPatterns:
  - "requires SDK version"
  - "version solving failed"
  - "command not found"
  - "Could not find package"
  - "No connected devices"
''';

/// Built-in profile for pure Dart packages and shelf APIs.
const String kDartStackYaml = '''
gantry: 0
stack: dart
detect: [pubspec.yaml]
toolchain: dart
manifest: pubspec.yaml
importCheck: dart
surface: dart
writeExtensions: [.dart]
gates:
  static: "{dart} analyze --fatal-infos"
  unit: "{dart} test"
envPatterns:
  - "requires SDK version"
  - "version solving failed"
  - "command not found"
  - "Could not find package"
''';

/// Built-in profile for Vite + React + TypeScript apps.
/// Gates install dependencies only when `node_modules` is missing in the worktree.
const String kViteReactStackYaml = '''
gantry: 0
stack: vite-react
detect: [package.json]
toolchain: node
manifest: package.json
importCheck: ts
surface: ts
writeExtensions: [.ts, .tsx, .css, .html, .webmanifest, .json, .svg]
gates:
  static: '([ -d node_modules ] || {npm} ci) && {npx} tsc --noEmit'
  build: '([ -d node_modules ] || {npm} ci) && {npm} run build'
envPatterns:
  - "command not found"
  - "npm ERR! code E"
  - "EACCES"
''';

/// Built-in profile for Node experiments (no gates).
const String kNodeLabStackYaml = '''
gantry: 0
stack: node-lab
detect: [package.json]
toolchain: node
manifest: package.json
importCheck: ts
surface: ts
writeExtensions: [.ts, .js, .mjs]
gates: {}
''';

/// Stack id -> built-in YAML source.
const Map<String, String> kBuiltinStackYaml = {
  'flutter': kFlutterStackYaml,
  'dart': kDartStackYaml,
  'vite-react': kViteReactStackYaml,
  'node-lab': kNodeLabStackYaml,
};

/// The built-in stack profiles, freshly parsed. A broken built-in is a
/// programmer error and throws StateError.
Map<String, StackProfile> builtinStacks() {
  final out = <String, StackProfile>{};
  for (final entry in kBuiltinStackYaml.entries) {
    final issues = <ValidationIssue>[];
    final label = 'builtin:${entry.key}.stack.yaml';
    final map = loadYamlMapString(entry.value, label, issues);
    final profile = map == null ? null : StackProfile.fromMap(map, label, issues);
    if (profile == null || issues.any((i) => i.isError)) {
      throw StateError('built-in stack "${entry.key}" is invalid:\n${issues.join('\n')}');
    }
    out[entry.key] = profile;
  }
  return out;
}
