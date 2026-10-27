import 'package:gantry_platform_base/gantry_platform_base.dart';

import 'surface_extractor.dart';

/// Resolves import specifiers to snapshot paths (`<project>/<rel path>`),
/// ported from Micro Shaper v2.
///
/// Only files that exist in the snapshot resolve; SDK, node_modules and files
/// outside the scopes are null.
///
/// Dart: relative specifiers against the importing file's folder;
/// `package:<pkg>/rest` -> `<project>/lib/rest` where project is
/// [packageToProject]`[pkg]` (pubspec name) or a project folder named `pkg`;
/// fallback: the snapshot file ending in `lib/rest`, preferring the importing
/// file's project. TS/JS: relative, `@/` and `~/` -> `<project>/src`;
/// `.ts .tsx .js .jsx .mjs .d.ts` and `/index.*` are tried.
class ImportResolver {
  /// Creates a resolver over [files]; [map] provides cached import lists.
  ImportResolver(
    List<SourceFile> files, {
    SurfaceMap? map,
    Map<String, String> packageToProject = const {},
  }) : _content = <String, String>{for (final f in files) normalizeRelPath(f.path): f.content},
       packageToProject = Map.unmodifiable(packageToProject) {
    if (map != null) {
      for (final e in map.entries) {
        _imports[normalizeRelPath(e.path)] = e.imports;
      }
    }
  }

  /// Dart package name -> project folder.
  final Map<String, String> packageToProject;

  final Map<String, String> _content;
  final Map<String, List<String>> _imports = <String, List<String>>{};
  late final Set<String> _projects = {for (final p in _content.keys) firstPathSegment(p)};

  static const List<String> _tsExtensions = ['.ts', '.tsx', '.js', '.jsx', '.mjs', '.d.ts'];
  static const List<String> _tsIndexFiles = ['/index.ts', '/index.tsx', '/index.js', '/index.jsx'];
  static final RegExp _pubspecNameRe = RegExp(r'''^name:\s*['"]?([A-Za-z0-9_]+)['"]?\s*(?:#.*)?$''');

  /// The top-level `name:` of a pubspec (simple line scan), or null.
  static String? pubspecName(String content) {
    for (final raw in content.split('\n')) {
      if (raw.startsWith(' ') || raw.startsWith('\t')) continue;
      final m = _pubspecNameRe.firstMatch(raw.trimRight());
      if (m != null) return m.group(1);
    }
    return null;
  }

  /// All snapshot paths.
  Set<String> get paths => _content.keys.toSet();

  /// True when [path] is in the snapshot.
  bool exists(String path) => _content.containsKey(normalizeRelPath(path));

  /// Raw specifiers of a snapshot file (from the map when given, extracted on
  /// demand otherwise); empty for unknown files.
  List<String> importsOf(String path) {
    final p = normalizeRelPath(path);
    final cached = _imports[p];
    if (cached != null) return cached;
    final content = _content[p];
    if (content == null) return const <String>[];
    final list = SurfaceExtractor.extractImports(p, content);
    _imports[p] = list;
    return list;
  }

  /// Snapshot path for [specifier] as seen from [fromPath], or null.
  String? resolve(String fromPath, String specifier) {
    final from = normalizeRelPath(fromPath);
    final spec = specifier.trim();
    if (spec.isEmpty) return null;

    switch (SurfaceExtractor.languageOf(from)) {
      case 'dart':
        return _resolveDart(from, spec);
      case 'ts':
        return _resolveTs(from, spec);
      default:
        return null;
    }
  }

  /// Transitive imports of [seeds] up to [depth] hops: only snapshot paths,
  /// never the seeds themselves.
  Set<String> closure(Iterable<String> seeds, {int depth = 1}) {
    final seedSet = seeds.map(normalizeRelPath).where((p) => p.isNotEmpty).toSet();
    var frontier = seedSet.where(_content.containsKey).toSet();
    final out = <String>{};

    for (var d = 0; d < depth && frontier.isNotEmpty; d++) {
      final next = <String>{};
      for (final p in frontier) {
        for (final spec in importsOf(p)) {
          final r = resolve(p, spec);
          if (r == null || seedSet.contains(r) || out.contains(r)) continue;
          next.add(r);
        }
      }
      out.addAll(next);
      frontier = next;
    }

    return out;
  }

  // ---------------------------------------------------------------------
  // Dart
  // ---------------------------------------------------------------------

  String? _resolveDart(String from, String spec) {
    if (spec.startsWith('dart:')) return null;

    if (spec.startsWith('package:')) {
      final body = spec.substring('package:'.length);
      final slash = body.indexOf('/');
      if (slash <= 0) return null;
      final pkg = body.substring(0, slash);
      final rest = body.substring(slash + 1);

      final project = packageToProject[pkg] ?? (_projects.contains(pkg) ? pkg : null);
      if (project != null) {
        final direct = '$project/lib/$rest';
        if (_content.containsKey(direct)) return direct;
      }

      final target = 'lib/$rest';
      final candidates = _content.keys.where((p) => p == target || p.endsWith('/$target')).toList()..sort();
      if (candidates.isEmpty) return null;
      for (final c in candidates) {
        if (firstPathSegment(c) == pkg) return c;
      }
      final fromFirst = firstPathSegment(from);
      for (final c in candidates) {
        if (firstPathSegment(c) == fromFirst) return c;
      }
      return candidates.first;
    }

    final joined = _join(_dirname(from), spec);
    if (joined == null) return null;
    return _content.containsKey(joined) ? joined : null;
  }

  // ---------------------------------------------------------------------
  // TS / JS
  // ---------------------------------------------------------------------

  String? _resolveTs(String from, String spec) {
    String? base;
    if (spec == '.' || spec == '..' || spec.startsWith('./') || spec.startsWith('../')) {
      base = _join(_dirname(from), spec);
    } else if (spec.startsWith('@/') || spec.startsWith('~/')) {
      if (!from.contains('/')) return null;
      base = _join('${firstPathSegment(from)}/src', spec.substring(2));
    } else {
      return null;
    }
    if (base == null || base.isEmpty) return null;
    return _tryTs(base);
  }

  String? _tryTs(String base) {
    if (_content.containsKey(base)) return base;

    for (final ext in const ['.js', '.jsx', '.mjs']) {
      if (base.endsWith(ext)) {
        final stem = base.substring(0, base.length - ext.length);
        for (final alt in const ['.ts', '.tsx']) {
          if (_content.containsKey('$stem$alt')) return '$stem$alt';
        }
      }
    }

    for (final ext in _tsExtensions) {
      if (_content.containsKey('$base$ext')) return '$base$ext';
    }
    for (final idx in _tsIndexFiles) {
      if (_content.containsKey('$base$idx')) return '$base$idx';
    }
    return null;
  }

  // ---------------------------------------------------------------------
  // Path math
  // ---------------------------------------------------------------------

  static String _dirname(String p) {
    final idx = p.lastIndexOf('/');
    return idx == -1 ? '' : p.substring(0, idx);
  }

  /// Joins [rel] onto [dir] resolving `.` and `..`; null when `..` escapes.
  static String? _join(String dir, String rel) {
    final parts = <String>[];
    if (dir.isNotEmpty) parts.addAll(dir.split('/').where((s) => s.isNotEmpty));
    for (final seg in rel.replaceAll('\\', '/').split('/')) {
      if (seg.isEmpty || seg == '.') continue;
      if (seg == '..') {
        if (parts.isEmpty) return null;
        parts.removeLast();
        continue;
      }
      parts.add(seg);
    }
    return parts.join('/');
  }
}
