import 'package:gantry_platform_base/gantry_platform_base.dart';

import 'surface_extractor.dart';

/// Heading of the contract diff section in review.md.
const String kContractDiffSectionHeading = '## Contract diff';

/// Heading of the contract diff block a review mapper call receives.
const String kContractDiffBlockHeading = '## Contract changes of other touched units';

/// The last line of a contract diff block that was cut to its character limit.
const String kContractDiffTruncatedMarker = '... (contract diff truncated)';

/// Default character limit of the contract diff block of one mapper call.
const int kContractDiffBlockMaxChars = 6000;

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
  /// Creates a unit diff.
  const UnitContractDiff({required this.project, required this.unit, this.files = const []});

  /// The project name.
  final String project;

  /// The unit name ('' for a whole project).
  final String unit;

  /// Non-empty file diffs sorted by path.
  final List<FileContractDiff> files;

  /// `project` when the unit is empty, else `project/unit`.
  String get label => unit.isEmpty ? project : '$project/$unit';

  /// True when no file of the unit changed its public surface.
  bool get isEmpty => files.isEmpty;

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'project': project,
    'unit': unit,
    'files': [for (final f in files) f.toJson()],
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

List<({String key, String sig})> _surface(SourceFile? f) {
  if (f == null) return const [];
  try {
    final out = <({String key, String sig})>[];
    for (final m in SurfaceExtractor.extract(f).members) {
      if (!m.isExported) continue;
      final sig = _normalize(m.signature);
      out.add((key: '${m.kind.label}:${_memberName(m.kind, sig)}', sig: sig));
    }
    return out;
  } catch (_) {
    return const [];
  }
}

/// The public surface diff of one file between [base] (null: not present at base, all added) and [head] (null: deleted on the branch, all removed); signatures only, never docs; never throws.
FileContractDiff diffFileContract({required String path, SourceFile? base, SourceFile? head}) {
  final b = _surface(base);
  final h = _surface(head);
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

/// The public surface diff of one review unit: base and head files paired by path (union, sorted), only non-empty file diffs kept.
UnitContractDiff computeUnitContractDiff({
  required String project,
  required String unit,
  required List<SourceFile> baseFiles,
  required List<SourceFile> headFiles,
}) {
  final baseBy = {for (final f in baseFiles) normalizeRelPath(f.path): f};
  final headBy = {for (final f in headFiles) normalizeRelPath(f.path): f};
  final paths = {...baseBy.keys, ...headBy.keys}.toList()..sort();
  final files = <FileContractDiff>[];
  for (final p in paths) {
    final d = diffFileContract(path: p, base: baseBy[p], head: headBy[p]);
    if (!d.isEmpty) files.add(d);
  }
  return UnitContractDiff(project: project, unit: unit, files: List.unmodifiable(files));
}

/// The content of contract-diff.json: every touched unit (empty ones included) under `units`.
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

/// The review.md section of [units]: heading, one subsection per unit with its file changes.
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
    if (u.isEmpty) {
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
