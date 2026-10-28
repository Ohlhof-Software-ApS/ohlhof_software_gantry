import 'package:gantry_platform_base/gantry_platform_base.dart';

import 'barrel_surface.dart';
import 'surface_extractor.dart';

/// Heading of the contract diff section in review.md.
const String kContractDiffSectionHeading = '## Contract diff';

/// Heading of the contract diff block a review mapper call receives.
const String kContractDiffBlockHeading = '## Contract changes of other touched units';

/// The last line of a contract diff block that was cut to its character limit.
const String kContractDiffTruncatedMarker = '... (contract diff truncated)';

/// Default character limit of the contract diff block of one mapper call.
const int kContractDiffBlockMaxChars = 6000;

/// The review.md text of a unit whose contract diff could not be computed.
const String kContractDiffNotComputed = '(not computed)';

/// One public member whose signature changed between base and head.
class ContractChange {
  /// Creates a change record.
  const ContractChange({required this.before, required this.after});

  /// The normalised signature at the run base.
  final String before;

  /// The normalised signature at the branch head.
  final String after;

  /// JSON representation.
  Map<String, Object?> toJson() => {'before': before, 'after': after};
}

/// The public surface diff of one file: added, removed and changed member signatures.
class FileContractDiff {
  /// Creates a file diff.
  const FileContractDiff({
    required this.path,
    this.added = const [],
    this.removed = const [],
    this.changed = const [],
  });

  /// Project-prefixed path of the file.
  final String path;

  /// Signatures that exist only at the head (head file order).
  final List<String> added;

  /// Signatures that exist only at the base (base file order).
  final List<String> removed;

  /// Members whose signature changed (base file order).
  final List<ContractChange> changed;

  /// True when nothing was added, removed or changed.
  bool get isEmpty => added.isEmpty && removed.isEmpty && changed.isEmpty;

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'path': path,
    'added': added,
    'removed': removed,
    'changed': [for (final c in changed) c.toJson()],
  };
}

/// The public surface diff of one review unit: only its non-empty file diffs, sorted by path.
class UnitContractDiff {
  /// Creates a unit diff; computed and empty means no public surface change.
  const UnitContractDiff({
    required this.project,
    required this.unit,
    this.files = const [],
    this.computed = true,
    this.reason = '',
  });

  /// A unit diff that could not be computed (no base or head snapshot, or an error), with the [reason].
  const UnitContractDiff.notComputed({required this.project, required this.unit, this.reason = ''})
    : files = const [],
      computed = false;

  /// The project name.
  final String project;

  /// The unit name ('' for a whole project).
  final String unit;

  /// Non-empty file diffs sorted by path.
  final List<FileContractDiff> files;

  /// False when the diff could not be computed (no base or head snapshot, or an error); true otherwise.
  final bool computed;

  /// Why the diff was not computed ('' when computed).
  final String reason;

  /// `project` when the unit is empty, else `project/unit`.
  String get label => unit.isEmpty ? project : '$project/$unit';

  /// True when no file of the unit changed its public surface (also true for a not computed unit).
  bool get isEmpty => files.isEmpty;

  /// True when the diff was computed and at least one file changed its public surface.
  bool get hasChanges => computed && files.isNotEmpty;

  /// JSON representation; `reason` only appears when set.
  Map<String, Object?> toJson() => {
    'project': project,
    'unit': unit,
    'files': [for (final f in files) f.toJson()],
    'computed': computed,
    if (reason.isNotEmpty) 'reason': reason,
  };
}

const Set<SurfaceMemberKind> _typeKinds = {
  SurfaceMemberKind.klass,
  SurfaceMemberKind.enumeration,
  SurfaceMemberKind.typeAlias,
  SurfaceMemberKind.interface,
  SurfaceMemberKind.component,
};

const Set<String> _modifierWords = {
  'abstract',
  'sealed',
  'final',
  'base',
  'interface',
  'class',
  'enum',
  'mixin',
  'extension',
  'typedef',
  'type',
  'export',
  'default',
  'const',
  'function',
};

final RegExp _identRe = RegExp(r'[A-Za-z_$][A-Za-z0-9_$]*');
final RegExp _genericRe = RegExp(r'<[^<>]*>');
final RegExp _wsRe = RegExp(r'\s+');
final RegExp _typeDeclLineRe = RegExp(
  r'^(?:(?:abstract|final|sealed|base|interface|mixin)\s+)*(?:class|enum|extension|mixin)\s+([A-Za-z_]\w*)',
);

String _normalize(String s) => s.replaceAll(_wsRe, ' ').trim();

String _memberName(SurfaceMemberKind kind, String signature) {
  if (_typeKinds.contains(kind)) {
    final tokens = signature.split(' ');
    var i = 0;
    while (i < tokens.length && _modifierWords.contains(tokens[i])) {
      i++;
    }
    final m = _identRe.firstMatch(tokens.skip(i).join(' '));
    return m?.group(0) ?? signature;
  }
  var text = signature;
  final paren = text.indexOf('(');
  final assign = text.indexOf(' =');
  final semi = text.indexOf(';');
  if (paren >= 0) {
    text = text.substring(0, paren);
  } else if (assign >= 0) {
    text = text.substring(0, assign);
  } else if (semi >= 0) {
    text = text.substring(0, semi);
  }
  var previous = '';
  while (previous != text) {
    previous = text;
    text = text.replaceAll(_genericRe, '');
  }
  final matches = _identRe.allMatches(text).toList();
  return matches.isEmpty ? signature : matches.last.group(0)!;
}

bool _lineMatches(String line, String sig) {
  if (line.isEmpty || sig.isEmpty) return false;
  if (line.startsWith(sig) || sig.startsWith(line)) return true;
  return sig.length >= 24 && line.startsWith(sig.substring(0, 24));
}

/// Every surface member of [f] with its owner: the member itself for top-level declarations, the enclosing type
/// declaration for indented class members.
List<({SurfaceMember member, String owner, bool topLevel})> _ownedMembers(SourceFile f) {
  final members = SurfaceExtractor.extract(f).members;
  final lines = f.content.split('\n');
  final collapsed = [for (final l in lines) _normalize(l)];
  final ownerAt = List<String?>.filled(lines.length, null);
  String? current;
  for (var i = 0; i < lines.length; i++) {
    final raw = lines[i];
    if (raw.isNotEmpty && !raw.startsWith(' ') && !raw.startsWith('\t')) {
      final m = _typeDeclLineRe.firstMatch(raw.trim());
      if (m != null) current = m.group(1);
    }
    ownerAt[i] = current;
  }
  final out = <({SurfaceMember member, String owner, bool topLevel})>[];
  var cursor = 0;
  for (final m in members) {
    final sig = _normalize(m.signature);
    final name = _memberName(m.kind, sig);
    var found = -1;
    for (var j = cursor; j < lines.length; j++) {
      if (_lineMatches(collapsed[j], sig)) {
        found = j;
        break;
      }
    }
    if (found < 0) {
      out.add((member: m, owner: name, topLevel: true));
      continue;
    }
    cursor = found + 1;
    final indented = lines[found].startsWith(' ') || lines[found].startsWith('\t');
    out.add((member: m, owner: indented ? (ownerAt[found] ?? name) : name, topLevel: !indented));
  }
  return out;
}

Set<String> _topLevelNames(SourceFile f) {
  try {
    return {
      for (final o in _ownedMembers(f))
        if (o.member.isExported && !o.owner.startsWith('_')) o.owner,
    };
  } catch (_) {
    return <String>{};
  }
}

String? _joinPath(String dir, String rel) {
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

String _dirOf(String path) {
  final i = path.lastIndexOf('/');
  return i < 0 ? '' : path.substring(0, i);
}

String? _resolveExportUri(String from, String uri, String pkg, String libDir) {
  final u = uri.trim();
  if (u.isEmpty || u.startsWith('dart:')) return null;
  if (u.startsWith('package:')) {
    final body = u.substring('package:'.length);
    final slash = body.indexOf('/');
    if (slash <= 0 || body.substring(0, slash) != pkg) return null;
    return _joinPath(libDir, body.substring(slash + 1));
  }
  return _joinPath(_dirOf(from), u);
}

/// Maps each source file reached from the barrel at [barrelPath] to its exported top-level declaration names (show and hide applied, nested exports followed); null when the barrel is not among [files].
Map<String, Set<String>>? barrelExportedNames(String barrelPath, List<SourceFile> files) {
  final byPath = {for (final f in files) normalizeRelPath(f.path): f};
  final barrel = normalizeRelPath(barrelPath);
  if (!byPath.containsKey(barrel)) return null;
  final libDir = _dirOf(barrel);
  final fileName = barrel.substring(barrel.lastIndexOf('/') + 1);
  final pkg = fileName.endsWith('.dart') ? fileName.substring(0, fileName.length - 5) : fileName;
  final cache = <String, Set<String>>{};
  Set<String> topNames(String p) => cache.putIfAbsent(p, () => _topLevelNames(byPath[p]!));
  final out = <String, Set<String>>{};
  final own = topNames(barrel);
  if (own.isNotEmpty) out[barrel] = {...own};
  void visit(String from, List<BarrelExport> chain, Set<String> ancestors) {
    if (chain.length >= kBarrelMaxExportDepth) return;
    for (final e in parseBarrelExports(byPath[from]!.content)) {
      final target = _resolveExportUri(from, e.uri, pkg, libDir);
      if (target == null || !byPath.containsKey(target) || ancestors.contains(target)) continue;
      final next = [...chain, e];
      final names = {
        for (final n in topNames(target))
          if (next.every((x) => x.allows(n))) n,
      };
      out.putIfAbsent(target, () => <String>{}).addAll(names);
      visit(target, next, {...ancestors, target});
    }
  }

  visit(barrel, const <BarrelExport>[], {barrel});
  return out;
}

List<({String key, String sig})> _surface(SourceFile? f, Set<String>? exported) {
  if (f == null) return const [];
  try {
    final out = <({String key, String sig})>[];
    if (exported == null) {
      for (final m in SurfaceExtractor.extract(f).members) {
        if (!m.isExported) continue;
        final sig = _normalize(m.signature);
        out.add((key: '${m.kind.label}:${_memberName(m.kind, sig)}', sig: sig));
      }
      return out;
    }
    if (exported.isEmpty) return const [];
    for (final o in _ownedMembers(f)) {
      final m = o.member;
      if (!m.isExported || !exported.contains(o.owner)) continue;
      final sig = _normalize(m.signature);
      out.add((key: '${m.kind.label}:${_memberName(m.kind, sig)}', sig: sig));
    }
    return out;
  } catch (_) {
    return const [];
  }
}

/// The public surface diff of one file between [base] (null: not present at base, all added) and [head] (null: deleted on the branch, all removed); [baseExported] and [headExported] keep only members owned by those top-level names (null: every public member); signatures only, never docs; never throws.
FileContractDiff diffFileContract({
  required String path,
  SourceFile? base,
  SourceFile? head,
  Set<String>? baseExported,
  Set<String>? headExported,
}) {
  final b = _surface(base, baseExported);
  final h = _surface(head, headExported);
  final baseUsed = List<bool>.filled(b.length, false);
  final headUsed = List<bool>.filled(h.length, false);
  for (var i = 0; i < b.length; i++) {
    for (var j = 0; j < h.length; j++) {
      if (headUsed[j] || h[j].key != b[i].key || h[j].sig != b[i].sig) continue;
      baseUsed[i] = true;
      headUsed[j] = true;
      break;
    }
  }
  final changed = <ContractChange>[];
  for (var i = 0; i < b.length; i++) {
    if (baseUsed[i]) continue;
    for (var j = 0; j < h.length; j++) {
      if (headUsed[j] || h[j].key != b[i].key) continue;
      baseUsed[i] = true;
      headUsed[j] = true;
      changed.add(ContractChange(before: b[i].sig, after: h[j].sig));
      break;
    }
  }
  return FileContractDiff(
    path: path,
    added: [
      for (var j = 0; j < h.length; j++)
        if (!headUsed[j]) h[j].sig,
    ],
    removed: [
      for (var i = 0; i < b.length; i++)
        if (!baseUsed[i]) b[i].sig,
    ],
    changed: changed,
  );
}

/// The public surface diff of one review unit: base and head files paired by path (union, sorted), only non-empty file diffs kept; with [barrelPath] (single-package units) only barrel-exported declarations count, falling back to the unfiltered diff when the head barrel is missing or unresolvable.
UnitContractDiff computeUnitContractDiff({
  required String project,
  required String unit,
  required List<SourceFile> baseFiles,
  required List<SourceFile> headFiles,
  String? barrelPath,
}) {
  final baseBy = {for (final f in baseFiles) normalizeRelPath(f.path): f};
  final headBy = {for (final f in headFiles) normalizeRelPath(f.path): f};
  final paths = {...baseBy.keys, ...headBy.keys}.toList()..sort();
  Map<String, Set<String>>? headMap;
  Map<String, Set<String>>? baseMap;
  if (barrelPath != null) {
    try {
      headMap = barrelExportedNames(barrelPath, headFiles);
      if (headMap != null) baseMap = barrelExportedNames(barrelPath, baseFiles) ?? <String, Set<String>>{};
    } catch (_) {
      headMap = null;
      baseMap = null;
    }
  }
  final filtered = headMap != null && baseMap != null;
  final files = <FileContractDiff>[];
  for (final p in paths) {
    final d = filtered
        ? diffFileContract(
            path: p,
            base: baseBy[p],
            head: headBy[p],
            baseExported: baseMap[p] ?? const <String>{},
            headExported: headMap[p] ?? const <String>{},
          )
        : diffFileContract(path: p, base: baseBy[p], head: headBy[p]);
    if (!d.isEmpty) files.add(d);
  }
  return UnitContractDiff(project: project, unit: unit, files: List.unmodifiable(files));
}

/// The content of contract-diff.json: every touched unit (empty and not computed ones included) under `units`.
Map<String, Object?> contractDiffJson(List<UnitContractDiff> units) => {
  'units': [for (final u in units) u.toJson()],
};

List<String> _fileLines(UnitContractDiff u) => [
  for (final f in u.files) ...[
    '- ${f.path}',
    for (final a in f.added) '  + $a',
    for (final r in f.removed) '  - $r',
    for (final c in f.changed) '  ~ ${c.before} -> ${c.after}',
  ],
];

/// The review.md line of a not computed unit: `(not computed)` plus ` - reason` when a reason is set.
String notComputedLine(UnitContractDiff u) =>
    u.reason.isEmpty ? kContractDiffNotComputed : '$kContractDiffNotComputed - ${u.reason}';

/// The review.md section of [units]: heading, one subsection per unit with its file changes; a not computed unit
/// says so instead of claiming no change.
String renderContractDiffSection(List<UnitContractDiff> units) {
  final sb = StringBuffer()
    ..writeln(kContractDiffSectionHeading)
    ..writeln();
  if (units.isEmpty) {
    sb.writeln('no touched units');
    return sb.toString();
  }
  for (final u in units) {
    sb.writeln('### ${u.label}');
    if (!u.computed) {
      sb.writeln(notComputedLine(u));
    } else if (u.isEmpty) {
      sb.writeln('no public surface change');
    } else {
      for (final l in _fileLines(u)) {
        sb.writeln(l);
      }
    }
    sb.writeln();
  }
  return sb.toString();
}

/// The short block of the other touched units' contract changes for a mapper call; '' when nothing changed, cut at a line boundary to at most [maxChars] including the truncation marker.
String contractDiffPromptBlock(List<UnitContractDiff> others, {int maxChars = kContractDiffBlockMaxChars}) {
  final changed = [
    for (final u in others)
      if (!u.isEmpty) u,
  ];
  if (changed.isEmpty) return '';
  final lines = <String>[kContractDiffBlockHeading];
  for (final u in changed) {
    lines
      ..add('### ${u.label}')
      ..addAll(_fileLines(u));
  }
  final full = lines.join('\n');
  if (full.length <= maxChars) return full;
  const marker = kContractDiffTruncatedMarker;
  if (maxChars <= marker.length) return marker.substring(0, maxChars < 0 ? 0 : maxChars);
  final budget = maxChars - marker.length;
  final sb = StringBuffer();
  for (final l in lines) {
    if (sb.length + l.length + 1 > budget) break;
    sb
      ..write(l)
      ..write('\n');
  }
  sb.write(marker);
  return sb.toString();
}
