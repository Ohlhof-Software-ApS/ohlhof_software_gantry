import 'dart:math' as math;

import 'package:gantry_platform_base/gantry_platform_base.dart';

import 'surface_extractor.dart';

/// Maximum nesting depth of followed export directives below the barrel.
const int kBarrelMaxExportDepth = 8;

/// One export directive of a Dart library: its URI plus the show and hide combinators.
class BarrelExport {
  /// Creates an export record.
  const BarrelExport({required this.uri, this.show, this.hide = const {}});

  /// The exported URI as written (the first URI of a conditional export).
  final String uri;

  /// Names of the show combinators (intersected); null means no show combinator.
  final Set<String>? show;

  /// Names of the hide combinators (united); empty means none.
  final Set<String> hide;

  /// True when [name] passes this directive: no show or listed in it, and not hidden.
  bool allows(String name) {
    final s = show;
    return (s == null || s.contains(name)) && !hide.contains(name);
  }

  @override
  String toString() => 'BarrelExport($uri, show: $show, hide: $hide)';
}

final RegExp _exportRe = RegExp(r'''\bexport\s+(['"])([^'"]*)\1([^;]*);''');
final RegExp _conditionalRe = RegExp(r'''\bif\s*\([^)]*\)\s*(['"])[^'"]*\1''');
final RegExp _identRe = RegExp(r'[A-Za-z_$][\w$]*');
final RegExp _genericRe = RegExp(r'<[^<>]*>');
final RegExp _schemeRe = RegExp(r'^[A-Za-z][\w+.-]*:');
final RegExp _getterNameRe = RegExp(r'\bget\s+([A-Za-z_$][\w$]*)');
final RegExp _typeDeclRe = RegExp(
  r'^(?:(?:abstract|final|sealed|base|interface|mixin)\s+)*(class|enum|mixin|typedef|extension\s+type|extension)\s+([A-Za-z_$][\w$]*)',
);

String _collapse(String s) => s.replaceAll(RegExp(r'\s+'), ' ').trim();

bool _indented(String raw) => raw.isNotEmpty && (raw[0] == ' ' || raw[0] == '\t');

String _stripComments(String s) {
  final sb = StringBuffer();
  var i = 0;
  String? quote;
  while (i < s.length) {
    final ch = s[i];
    if (quote != null) {
      sb.write(ch);
      if (ch == '\\' && i + 1 < s.length) {
        sb.write(s[i + 1]);
        i += 2;
        continue;
      }
      if (ch == quote || ch == '\n') quote = null;
      i++;
      continue;
    }
    if (ch == "'" || ch == '"') {
      quote = ch;
      sb.write(ch);
      i++;
      continue;
    }
    if (s.startsWith('//', i)) {
      final nl = s.indexOf('\n', i);
      if (nl < 0) break;
      i = nl;
      continue;
    }
    if (s.startsWith('/*', i)) {
      var depth = 0;
      while (i < s.length) {
        if (s.startsWith('/*', i)) {
          depth++;
          i += 2;
        } else if (s.startsWith('*/', i)) {
          depth--;
          i += 2;
          if (depth == 0) break;
        } else {
          i++;
        }
      }
      sb.write(' ');
      continue;
    }
    sb.write(ch);
    i++;
  }
  return sb.toString();
}

/// The export directives of Dart [content] in order (comments ignored, imports and parts skipped); never throws.
List<BarrelExport> parseBarrelExports(String content) {
  final out = <BarrelExport>[];
  try {
    final text = _stripComments(content);
    for (final m in _exportRe.allMatches(text)) {
      final uri = (m.group(2) ?? '').trim();
      if (uri.isEmpty) continue;
      final rest = (m.group(3) ?? '').replaceAll(_conditionalRe, ' ');
      Set<String>? show;
      final hide = <String>{};
      String? mode;
      var group = <String>{};
      void flush() {
        if (mode == 'show') {
          final current = show;
          show = current == null ? group : current.intersection(group);
        } else if (mode == 'hide') {
          hide.addAll(group);
        }
      }

      for (final t in _identRe.allMatches(rest)) {
        final w = t.group(0)!;
        if (w == 'show' || w == 'hide') {
          flush();
          mode = w;
          group = <String>{};
        } else if (mode != null) {
          group.add(w);
        }
      }
      flush();
      final s = show;
      out.add(BarrelExport(uri: uri, show: s == null ? null : Set.unmodifiable(s), hide: Set.unmodifiable(hide)));
    }
  } catch (_) {
    return out;
  }
  return out;
}

/// The package folder `project/packages/pkg` of a project-prefixed [path] below it, or null.
String? packageDirOf(String path) {
  final segs = normalizeRelPath(path).split('/');
  if (segs.length < 4) return null;
  if (segs[0].isEmpty || segs[1] != 'packages' || segs[2].isEmpty) return null;
  return '${segs[0]}/packages/${segs[2]}';
}

/// How the surface of one review unit is rendered for other units.
enum BarrelResolutionKind {
  /// The unit is not inside a package folder: the full surface applies.
  notPackage,

  /// The barrel was resolved: only the exported declarations form the surface.
  resolved,

  /// The unit looked like a package but the barrel could not be resolved: the full surface applies, with a warning.
  fallback,
}

/// The outcome of resolving the barrel of one review unit.
class BarrelResolution {
  /// Creates a resolution.
  const BarrelResolution({
    required this.kind,
    required this.unit,
    this.barrelPath = '',
    this.entries = const <SurfaceEntry>[],
    this.exportedNames = const <String, Set<String>>{},
    this.warning,
  });

  /// notPackage, resolved or fallback.
  final BarrelResolutionKind kind;

  /// The unit name.
  final String unit;

  /// The barrel path ('' when none).
  final String barrelPath;

  /// The filtered entries of the exported source files, sorted by path; empty unless resolved.
  final List<SurfaceEntry> entries;

  /// Source file path to the exported top-level declaration names.
  final Map<String, Set<String>> exportedNames;

  /// The warning text of a fallback (null otherwise).
  final String? warning;

  /// True when the barrel was resolved.
  bool get isResolved => kind == BarrelResolutionKind.resolved;
}

class _UnresolvedExport implements Exception {
  const _UnresolvedExport(this.uri, this.file);

  final String uri;
  final String file;
}

String _dirname(String p) {
  final idx = p.lastIndexOf('/');
  return idx == -1 ? '' : p.substring(0, idx);
}

String? _join(String dir, String rel) {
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

/// The snapshot path an export of [from] points at; null for foreign URIs (dart:, other packages, other schemes).
String? _exportTarget(String from, String uri, String dir, String pkg) {
  final u = uri.trim();
  if (u.startsWith('dart:')) return null;
  if (u.startsWith('package:')) {
    final body = u.substring('package:'.length);
    final slash = body.indexOf('/');
    if (slash <= 0) return null;
    if (body.substring(0, slash) != pkg) return null;
    return _join('$dir/lib', body.substring(slash + 1)) ?? u;
  }
  if (_schemeRe.hasMatch(u)) return null;
  return _join(_dirname(from), u) ?? u;
}

BarrelResolution _fallback(String unit, String warning, {String barrel = ''}) =>
    BarrelResolution(kind: BarrelResolutionKind.fallback, unit: unit, barrelPath: barrel, warning: warning);

bool _isTypeDecl(SurfaceMember m) => _typeDeclRe.hasMatch(_collapse(m.signature));

String _lastIdent(String text) {
  var t = text;
  var previous = '';
  while (previous != t) {
    previous = t;
    t = t.replaceAll(_genericRe, '');
  }
  final matches = _identRe.allMatches(t).toList();
  return matches.isEmpty ? '' : matches.last.group(0)!;
}

String _declName(SurfaceMember m) {
  final sig = _collapse(m.signature);
  final t = _typeDeclRe.firstMatch(sig);
  if (t != null) {
    final kw = t.group(1)!;
    final name = t.group(2)!;
    if (kw == 'extension' && name == 'on') return '';
    if (kw == 'typedef' && !sig.contains('=')) {
      final paren = sig.indexOf('(');
      return paren > 0 ? _lastIdent(sig.substring(0, paren)) : name;
    }
    return name;
  }
  if (m.kind == SurfaceMemberKind.getter) {
    final g = _getterNameRe.firstMatch(sig);
    if (g != null) return g.group(1)!;
  }
  final paren = sig.indexOf('(');
  final eq = sig.indexOf('=');
  final isField = m.kind == SurfaceMemberKind.constant || m.kind == SurfaceMemberKind.other;
  if (!isField && paren >= 0 && (eq < 0 || paren < eq)) return _lastIdent(sig.substring(0, paren));
  var head = eq >= 0 ? sig.substring(0, eq) : sig;
  if (head.endsWith(';')) head = head.substring(0, head.length - 1);
  return _lastIdent(head);
}

bool _lineMatches(String line, String prefix) =>
    line.isNotEmpty && prefix.isNotEmpty && (line.startsWith(prefix) || (line.length >= 6 && prefix.startsWith(line)));

int? _enclosingHeader(List<String> lines, int at) {
  for (var j = at - 1; j >= 0; j--) {
    final raw = lines[j];
    if (raw.trim().isEmpty || _indented(raw)) continue;
    final t = raw.trim();
    if (t.startsWith('}')) return null;
    if (t.startsWith('//') || t.startsWith('@') || t.startsWith('/*') || t.startsWith('*')) continue;
    return j;
  }
  return null;
}

/// Owner member index per member: itself for top-level members, the enclosing public type for class members, null when
/// the enclosing type is private or unknown.
List<int?> _ownersOf(String content, List<SurfaceMember> members) {
  final lines = content.split('\n');
  final collapsed = [for (final l in lines) _collapse(l)];
  final col0 = [
    for (var i = 0; i < lines.length; i++)
      if (lines[i].isNotEmpty && !_indented(lines[i]) && collapsed[i].isNotEmpty) collapsed[i],
  ];
  final owners = List<int?>.filled(members.length, null);
  final topAtLine = <int, int>{};
  int? lastTop;
  var cursor = 0;
  for (var i = 0; i < members.length; i++) {
    final sig = _collapse(members[i].signature);
    final prefix = sig.substring(0, math.min(40, sig.length));
    var at = -1;
    for (var j = cursor; j < lines.length; j++) {
      if (_lineMatches(collapsed[j], prefix)) {
        at = j;
        break;
      }
    }
    if (at >= 0) cursor = at + 1;
    final top = at >= 0 ? !_indented(lines[at]) : col0.any((l) => _lineMatches(l, prefix));
    if (top) {
      owners[i] = i;
      lastTop = i;
      if (at >= 0) topAtLine[at] = i;
      continue;
    }
    if (at >= 0) {
      final header = _enclosingHeader(lines, at);
      owners[i] = header == null ? null : topAtLine[header];
    } else {
      final t = lastTop;
      owners[i] = t != null && _isTypeDecl(members[t]) ? t : null;
    }
  }
  return owners;
}

({SurfaceEntry entry, List<SurfaceMember> kept, Set<String> names}) _filterFile(
  SourceFile f,
  bool Function(String name) visible,
) {
  final entry = SurfaceExtractor.extract(f);
  final members = entry.members;
  final owners = _ownersOf(f.content, members);
  final keptTops = <int>{};
  final names = <String>{};
  for (var i = 0; i < members.length; i++) {
    if (owners[i] != i) continue;
    final name = _declName(members[i]);
    if (name.isEmpty || name.startsWith('_') || !visible(name)) continue;
    keptTops.add(i);
    names.add(name);
  }
  final kept = [
    for (var i = 0; i < members.length; i++)
      if (owners[i] != null && keptTops.contains(owners[i])) members[i],
  ];
  return (entry: entry, kept: kept, names: names);
}

/// Resolves the barrel of one review unit: single-package units get their exported declarations (show and hide
/// applied, class members grouped under their owner), other units notPackage, unresolvable barrels a fallback with a
/// warning; pure and never throws.
BarrelResolution resolveUnitBarrel({
  required String unit,
  required Iterable<String> unitPaths,
  required List<SourceFile> files,
}) {
  final prefix = "barrel surface fallback for unit '$unit'";
  var barrel = '';
  try {
    final paths = [
      for (final p in unitPaths)
        if (normalizeRelPath(p).isNotEmpty) normalizeRelPath(p),
    ];
    if (paths.isEmpty) return BarrelResolution(kind: BarrelResolutionKind.notPackage, unit: unit);
    final dirs = [for (final p in paths) packageDirOf(p)];
    final known = dirs.whereType<String>().toSet();
    if (known.isEmpty) return BarrelResolution(kind: BarrelResolutionKind.notPackage, unit: unit);
    final dir = dirs.whereType<String>().first;
    if (known.length > 1 || dirs.contains(null)) return _fallback(unit, '$prefix: files outside $dir/');
    final pkg = dir.substring(dir.lastIndexOf('/') + 1);
    barrel = '$dir/lib/$pkg.dart';
    final byPath = <String, SourceFile>{for (final f in files) normalizeRelPath(f.path): f};
    final barrelFile = byPath[barrel];
    if (barrelFile == null) return _fallback(unit, '$prefix: barrel $barrel missing', barrel: barrel);

    final chains = <String, List<List<BarrelExport>>>{};
    void visit(String file, List<BarrelExport> chain, Set<String> visited, int depth) {
      for (final e in parseBarrelExports(byPath[file]!.content)) {
        final target = _exportTarget(file, e.uri, dir, pkg);
        if (target == null) continue;
        if (!byPath.containsKey(target)) throw _UnresolvedExport(e.uri, file);
        final next = [...chain, e];
        chains.putIfAbsent(target, () => <List<BarrelExport>>[]).add(next);
        if (depth < kBarrelMaxExportDepth && !visited.contains(target)) {
          visit(target, next, {...visited, target}, depth + 1);
        }
      }
    }

    visit(barrel, const <BarrelExport>[], {barrel}, 0);
    chains.remove(barrel);
    if (chains.isEmpty) return _fallback(unit, '$prefix: barrel exports nothing resolvable', barrel: barrel);

    final entries = <SurfaceEntry>[];
    final names = <String, Set<String>>{};
    final own = _filterFile(barrelFile, (_) => true);
    if (own.names.isNotEmpty) {
      names[barrel] = Set.unmodifiable(own.names);
      entries.add(own.entry.copyWith(members: List.unmodifiable(own.kept), imports: const <String>[]));
    }
    for (final path in chains.keys.toList()..sort()) {
      final paths = chains[path]!;
      final r = _filterFile(byPath[path]!, (n) => paths.any((c) => c.every((e) => e.allows(n))));
      names[path] = Set.unmodifiable(r.names);
      if (r.kept.isNotEmpty) {
        entries.add(r.entry.copyWith(members: List.unmodifiable(r.kept), imports: const <String>[]));
      }
    }
    entries.sort((a, b) => a.path.compareTo(b.path));
    return BarrelResolution(
      kind: BarrelResolutionKind.resolved,
      unit: unit,
      barrelPath: barrel,
      entries: List.unmodifiable(entries),
      exportedNames: Map.unmodifiable(names),
    );
  } on _UnresolvedExport catch (e) {
    return _fallback(unit, "$prefix: cannot resolve export '${e.uri}' in ${e.file}", barrel: barrel);
  } catch (error) {
    return _fallback(unit, '$prefix: $error', barrel: barrel);
  }
}

/// The rendered surface of all other units for one reviewed unit, with the fallback warnings and the barrel units.
class OtherUnitsSurface {
  /// Creates the result.
  const OtherUnitsSurface({required this.text, this.warnings = const <String>[], this.barrelUnits = const <String>[]});

  /// The surface map section ('' when nothing remains).
  final String text;

  /// One warning per unit whose barrel fell back to the full surface.
  final List<String> warnings;

  /// Names of the units rendered from their barrel.
  final List<String> barrelUnits;

  /// Character length of [text].
  int get chars => text.length;
}

/// The one shared renderer of the other units' surface for a reviewed unit ([unitPaths] excluded): resolved package
/// units contribute only their barrel entries, every other file keeps its full entry; byte-identical to
/// `map.render` when no unit resolves.
OtherUnitsSurface renderOtherUnitsSurface({
  required SurfaceMap map,
  required List<SourceFile> files,
  required Iterable<String> unitPaths,
  required Map<String, List<String>> otherUnits,
  int maxMembersPerFile = 40,
}) {
  final excluded = unitPaths.map(normalizeRelPath).toSet();
  final warnings = <String>[];
  final barrelUnits = <String>[];
  final replaced = <String>{};
  final barrelEntries = <SurfaceEntry>[];
  for (final e in otherUnits.entries) {
    final r = resolveUnitBarrel(unit: e.key, unitPaths: e.value, files: files);
    final w = r.warning;
    if (w != null) warnings.add(w);
    if (!r.isResolved) continue;
    barrelUnits.add(e.key);
    replaced.addAll(e.value.map(normalizeRelPath));
    for (final entry in r.entries) {
      replaced.add(normalizeRelPath(entry.path));
      barrelEntries.add(entry);
    }
  }
  if (barrelUnits.isEmpty) {
    return OtherUnitsSurface(
      text: map.render(excludePaths: excluded, maxMembersPerFile: maxMembersPerFile),
      warnings: List.unmodifiable(warnings),
    );
  }
  final entries = <SurfaceEntry>[
    for (final e in map.entries)
      if (!replaced.contains(normalizeRelPath(e.path))) e,
    ...barrelEntries,
  ]..sort((a, b) => a.path.compareTo(b.path));
  return OtherUnitsSurface(
    text: SurfaceMap(List.unmodifiable(entries)).render(excludePaths: excluded, maxMembersPerFile: maxMembersPerFile),
    warnings: List.unmodifiable(warnings),
    barrelUnits: List.unmodifiable(barrelUnits),
  );
}
