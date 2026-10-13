import 'dart:convert';
import 'dart:io';

import 'package:yaml/yaml.dart';

import '../config/stack_profile.dart';
import '../config/workspace_config.dart';
import '../context/surface_extractor.dart';
import '../sandbox/git_client.dart' show ChangedFile;
import 'diagnostics.dart';

/// SDK packages a Flutter project may import without declaring them.
const List<String> kFlutterSdkPackages = ['flutter', 'flutter_test', 'sky_engine'];

/// Node built-in modules (bare specifiers that are never packages).
const Set<String> kNodeBuiltins = {
  'assert', 'buffer', 'child_process', 'cluster', 'console', 'crypto', 'dgram', 'dns', 'events', 'fs', //
  'http', 'http2', 'https', 'module', 'net', 'os', 'path', 'perf_hooks', 'process', 'querystring',
  'readline', 'stream', 'string_decoder', 'timers', 'tls', 'tty', 'url', 'util', 'v8', 'vm',
  'worker_threads', 'zlib',
};

/// A changed file imports a package its manifest does not declare.
class ImportViolation {
  /// Creates a violation.
  const ImportViolation({required this.project, required this.file, required this.package, required this.manifest});

  /// Project.
  final String project;

  /// Project-relative file that imports the package.
  final String file;

  /// The undeclared package.
  final String package;

  /// pubspec.yaml | package.json.
  final String manifest;

  /// Project-prefixed file path.
  String get path => '$project/$file';

  /// The violation as a static-level signature.
  Signature toSignature() => Signature(
    tool: 'import_check',
    file: path,
    code: 'undeclared_package',
    message: 'package "$package" is imported but not declared in $manifest',
  );

  /// The manual task (manifests are Frank's; a WP never edits them).
  String get manualTask => manifest == 'package.json'
      ? 'Add "$package" to $project/package.json (npm install $package) - imported by $path'
      : 'Add $package to $project/pubspec.yaml (pub add $package) - imported by $path';

  /// JSON representation (a manifest_change hint).
  Map<String, Object?> toJson() => {
    'project': project,
    'file': file,
    'package': package,
    'manifest': manifest,
    'task': manualTask,
  };
}

/// Checks that changed files only import declared packages.
abstract final class ImportManifestCheck {
  static final RegExp _packageUri = RegExp(r'^package:([A-Za-z0-9_]+)/');

  /// The own package name plus dependencies/dev_dependencies keys of a
  /// pubspec; null when it does not parse.
  static Set<String>? declaredDartPackages(String pubspecContent) {
    try {
      final doc = loadYaml(pubspecContent);
      if (doc is! Map) return null;
      final out = <String>{};
      final name = doc['name'];
      if (name is String && name.trim().isNotEmpty) out.add(name.trim());
      for (final key in const ['dependencies', 'dev_dependencies']) {
        final deps = doc[key];
        if (deps is Map) out.addAll(deps.keys.map((k) => '$k'));
      }
      return out;
    } catch (_) {
      return null;
    }
  }

  /// dependencies/devDependencies/peerDependencies keys of a package.json;
  /// null when it does not parse.
  static Set<String>? declaredNodePackages(String packageJsonContent) {
    try {
      final doc = jsonDecode(packageJsonContent);
      if (doc is! Map) return null;
      final out = <String>{};
      for (final key in const ['dependencies', 'devDependencies', 'peerDependencies']) {
        final deps = doc[key];
        if (deps is Map) out.addAll(deps.keys.map((k) => '$k'));
      }
      return out;
    } catch (_) {
      return null;
    }
  }

  /// The package of a bare TS/JS specifier (`@scope/pkg/sub` -> `@scope/pkg`,
  /// `pkg/sub` -> `pkg`); null for relative, alias, `node:` and built-ins.
  static String? bareSpecifierPackage(String specifier) {
    var s = specifier.trim();
    final q = s.indexOf('?');
    if (q >= 0) s = s.substring(0, q);
    if (s.isEmpty || s.startsWith('.') || s.startsWith('/') || s.startsWith('@/') || s.startsWith('~/')) {
      return null;
    }
    if (s.contains(':')) return null;
    final parts = s.split('/');
    final String pkg;
    if (s.startsWith('@')) {
      if (parts.length < 2 || parts[1].isEmpty) return null;
      pkg = '${parts[0]}/${parts[1]}';
    } else {
      pkg = parts.first;
    }
    if (kNodeBuiltins.contains(pkg)) return null;
    return pkg;
  }

  /// The URIs of the import and export directives in the directive prologue
  /// of Dart [content] (conditional import URIs included), in order. The scan
  /// skips a script line, blank lines, line/block/doc comments, annotations,
  /// library and part directives, and stops at the first other token - so
  /// import text inside later string literals is never read.
  static List<String> dartDirectiveUris(String content) {
    final s = content;
    final n = s.length;
    var i = 0;
    if (s.startsWith('#!')) {
      final nl = s.indexOf('\n');
      i = nl < 0 ? n : nl + 1;
    }
    final out = <String>[];
    while (true) {
      i = _skipTrivia(s, i);
      if (i >= n) break;
      if (s[i] == '@') {
        final end = _skipAnnotation(s, i);
        if (end < 0) break;
        i = end;
        continue;
      }
      final word = _identifierAt(s, i);
      if (word != 'import' && word != 'export' && word != 'library' && word != 'part') break;
      final directive = _readDirective(s, i + word.length);
      if (directive == null) break;
      if (word == 'import' || word == 'export') out.addAll(directive.strings);
      i = directive.end;
    }
    return out;
  }

  static bool _isIdentChar(int c) =>
      (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F || c == 0x24;

  static String _identifierAt(String s, int start) {
    var i = start;
    while (i < s.length && _isIdentChar(s.codeUnitAt(i))) {
      i++;
    }
    return s.substring(start, i);
  }

  static int _skipTrivia(String s, int start) {
    var i = start;
    final n = s.length;
    while (i < n) {
      final c = s.codeUnitAt(i);
      if (c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0xFEFF) {
        i++;
        continue;
      }
      if (c == 0x2F && i + 1 < n) {
        final d = s.codeUnitAt(i + 1);
        if (d == 0x2F) {
          final nl = s.indexOf('\n', i);
          i = nl < 0 ? n : nl + 1;
          continue;
        }
        if (d == 0x2A) {
          i = _skipBlockComment(s, i);
          continue;
        }
      }
      break;
    }
    return i;
  }

  static int _skipBlockComment(String s, int start) {
    var depth = 0;
    var i = start;
    final n = s.length;
    while (i < n) {
      if (s.startsWith('/*', i)) {
        depth++;
        i += 2;
        continue;
      }
      if (s.startsWith('*/', i)) {
        depth--;
        i += 2;
        if (depth == 0) return i;
        continue;
      }
      i++;
    }
    return n;
  }

  static int _skipAnnotation(String s, int start) {
    var i = start + 1;
    final n = s.length;
    final nameStart = i;
    while (i < n && (_isIdentChar(s.codeUnitAt(i)) || s.codeUnitAt(i) == 0x2E)) {
      i++;
    }
    if (i == nameStart) return -1;
    final j = _skipTrivia(s, i);
    if (j < n && s[j] == '(') return _skipParens(s, j);
    return i;
  }

  static int _skipParens(String s, int start) {
    var depth = 0;
    var i = start;
    final n = s.length;
    while (i < n) {
      final ch = s[i];
      if (ch == "'" || ch == '"') {
        i = _readString(s, i).end;
        continue;
      }
      if (s.startsWith('//', i) || s.startsWith('/*', i)) {
        i = _skipTrivia(s, i);
        continue;
      }
      if (ch == '(') {
        depth++;
      } else if (ch == ')') {
        depth--;
        if (depth == 0) return i + 1;
      }
      i++;
    }
    return -1;
  }

  static ({String value, int end}) _readString(String s, int start) {
    final q = s[start];
    final n = s.length;
    final fence = q * 3;
    if (s.startsWith(fence, start)) {
      final close = s.indexOf(fence, start + 3);
      if (close < 0) return (value: s.substring(start + 3), end: n);
      return (value: s.substring(start + 3, close), end: close + 3);
    }
    final sb = StringBuffer();
    var i = start + 1;
    while (i < n) {
      final ch = s[i];
      if (ch == '\\' && i + 1 < n) {
        sb.write(s[i + 1]);
        i += 2;
        continue;
      }
      if (ch == q) return (value: sb.toString(), end: i + 1);
      if (ch == '\n') break;
      sb.write(ch);
      i++;
    }
    return (value: sb.toString(), end: i);
  }

  static ({List<String> strings, int end})? _readDirective(String s, int start) {
    final strings = <String>[];
    var i = start;
    final n = s.length;
    while (i < n) {
      final ch = s[i];
      if (ch == "'" || ch == '"') {
        final lit = _readString(s, i);
        strings.add(lit.value);
        i = lit.end;
        continue;
      }
      if (s.startsWith('//', i) || s.startsWith('/*', i)) {
        i = _skipTrivia(s, i);
        continue;
      }
      if (ch == ';') return (strings: strings, end: i + 1);
      i++;
    }
    return null;
  }

  static List<MapEntry<String, String>> _sorted(Map<String, String> files) =>
      files.entries.toList()..sort((a, b) => a.key.compareTo(b.key));

  /// Dart: every `package:x/` import or export in the directive prologue of
  /// [files] (project-relative path -> content) must be the own package, a
  /// declared dependency or (with [flutter]) a Flutter SDK package.
  static List<ImportViolation> checkDart({
    required String project,
    required String pubspecContent,
    required Map<String, String> files,
    bool flutter = false,
  }) {
    final declared = declaredDartPackages(pubspecContent);
    if (declared == null) return const <ImportViolation>[];
    final allowed = {...declared, if (flutter) ...kFlutterSdkPackages};
    final out = <ImportViolation>[];
    final seen = <String>{};
    for (final e in _sorted(files)) {
      if (!e.key.endsWith('.dart')) continue;
      for (final uri in dartDirectiveUris(e.value)) {
        final m = _packageUri.firstMatch(uri.trim());
        if (m == null) continue;
        final pkg = m.group(1)!;
        if (allowed.contains(pkg) || !seen.add('${e.key}|$pkg')) continue;
        out.add(ImportViolation(project: project, file: e.key, package: pkg, manifest: 'pubspec.yaml'));
      }
    }
    return out;
  }

  /// TS/JS: every bare import of [files] must be declared in package.json.
  static List<ImportViolation> checkTs({
    required String project,
    required String packageJsonContent,
    required Map<String, String> files,
  }) {
    final declared = declaredNodePackages(packageJsonContent);
    if (declared == null) return const <ImportViolation>[];
    final out = <ImportViolation>[];
    final seen = <String>{};
    for (final e in _sorted(files)) {
      if (SurfaceExtractor.languageOf(e.key) != 'ts') continue;
      for (final spec in SurfaceExtractor.extractImports(e.key, e.value)) {
        final pkg = bareSpecifierPackage(spec);
        if (pkg == null || declared.contains(pkg) || !seen.add('${e.key}|$pkg')) continue;
        out.add(ImportViolation(project: project, file: e.key, package: pkg, manifest: 'package.json'));
      }
    }
    return out;
  }

  /// The check of one project over its [changed] files in worktree [root].
  /// A missing or unparsable manifest yields no violations (doctor reports it).
  static List<ImportViolation> forProject({
    required ProjectSpec project,
    required StackProfile stack,
    required String root,
    required List<ChangedFile> changed,
  }) {
    if (stack.importCheck == 'none') return const <ImportViolation>[];
    final manifestFile = File('$root/${stack.manifest}');
    if (!manifestFile.existsSync()) return const <ImportViolation>[];
    final manifest = manifestFile.readAsStringSync();
    final files = <String, String>{};
    for (final c in changed) {
      if (c.status == 'deleted') continue;
      final f = File('$root/${c.path}');
      if (!f.existsSync()) continue;
      try {
        files[c.path] = f.readAsStringSync();
      } catch (_) {
        // Binary or unreadable files carry no imports.
      }
    }
    if (stack.importCheck == 'dart') {
      final flutter = stack.stack == 'flutter' || stack.toolchain == 'flutter';
      return checkDart(project: project.name, pubspecContent: manifest, files: files, flutter: flutter);
    }
    return checkTs(project: project.name, packageJsonContent: manifest, files: files);
  }
}
