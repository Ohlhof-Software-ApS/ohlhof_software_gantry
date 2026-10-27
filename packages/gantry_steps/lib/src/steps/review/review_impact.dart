import 'dart:math' as math;

import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_upper/gantry_platform_upper.dart';
import 'package:ohlhof_software_ai_core/call.dart' show StructuredCallPart;
import 'package:ohlhof_software_ai_core/schema.dart';

import '../implement/implement_parts.dart' show kGantryPreamble;
import 'review_parts.dart';

/// Maximum number of targeted impact calls per review.
const int kImpactMaxCalls = 4;

/// Maximum number of usage sites one impact call receives.
const int kImpactMaxSites = 40;

/// Lines shown before and after a usage site.
const int kImpactSiteContextLines = 1;

/// The stage the impact calls run on (same route and logging as the review mappers).
const String kReviewImpactStage = 'review';

/// The one question an impact call answers.
const String kReviewImpactQuestion = 'Do these API changes break these usages?';

const Set<String> _dartKeywords = {
  'abstract', 'as', 'assert', 'async', 'await', 'base', 'break', 'case', 'catch', 'class', 'const', 'continue', //
  'covariant', 'default', 'deferred', 'do', 'dynamic', 'else', 'enum', 'export', 'extends', 'extension',
  'external', 'factory', 'false', 'final', 'finally', 'for', 'get', 'hide', 'if', 'implements', 'import', 'in',
  'interface', 'is', 'late', 'library', 'mixin', 'new', 'null', 'on', 'operator', 'part', 'required', 'rethrow',
  'return', 'sealed', 'set', 'show', 'static', 'super', 'switch', 'sync', 'this', 'throw', 'true', 'try',
  'typedef', 'var', 'void', 'while', 'with', 'yield',
};

const Set<String> _typeKeywords = {'class', 'enum', 'mixin', 'typedef', 'extension'};

final RegExp _identRe = RegExp(r'[A-Za-z_$][A-Za-z0-9_$]*');
final RegExp _accessorRe = RegExp(r'\b(?:get|set)\s+([A-Za-z_$][A-Za-z0-9_$]*)');
final RegExp _genericRe = RegExp(r'<[^<>]*>');
final RegExp _trailingNameRe = RegExp(r'([A-Za-z_$][A-Za-z0-9_$]*(?:\.[A-Za-z_$][A-Za-z0-9_$]*)*)\s*$');

String? _packageFolder(List<String> paths) {
  if (paths.isEmpty) return null;
  String? folder;
  for (final raw in paths) {
    final segs = normalizeRelPath(raw).split('/');
    if (segs.length < 4 || segs[1] != 'packages' || segs[0].isEmpty || segs[2].isEmpty) return null;
    final f = '${segs[0]}/packages/${segs[2]}';
    if (folder != null && folder != f) return null;
    folder = f;
  }
  return folder;
}

/// The package name when every path lies below the same `project/packages/pkg` folder, else null.
String? impactPackageOf(List<String> unitPaths) {
  final folder = _packageFolder(unitPaths);
  if (folder == null) return null;
  return folder.substring(folder.lastIndexOf('/') + 1);
}

bool _validName(String n) => n.isNotEmpty && !n.startsWith('_') && !_dartKeywords.contains(n);

List<String> _namesOf(String signature) {
  final sig = signature.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (sig.isEmpty) return const [];
  final tokens = [for (final m in _identRe.allMatches(sig)) m.group(0)!];
  final typeAt = tokens.indexWhere(_typeKeywords.contains);
  if (typeAt >= 0) {
    for (var i = typeAt + 1; i < tokens.length; i++) {
      if (!_dartKeywords.contains(tokens[i])) return [tokens[i]];
    }
    return const [];
  }
  final acc = _accessorRe.firstMatch(sig);
  if (acc != null) return [acc.group(1)!];
  var text = sig;
  final paren = text.indexOf('(');
  if (paren >= 0) {
    text = text.substring(0, paren);
  } else {
    final eq = text.indexOf('=');
    if (eq >= 0) text = text.substring(0, eq);
    if (text.endsWith(';')) text = text.substring(0, text.length - 1);
  }
  var previous = '';
  while (previous != text) {
    previous = text;
    text = text.replaceAll(_genericRe, '');
  }
  final m = _trailingNameRe.firstMatch(text.trim());
  if (m == null) return const [];
  final parts = m.group(1)!.split('.');
  if (parts.length == 1) return [parts.single];
  return [parts.last, parts.first];
}

/// The distinct identifier names of every added, removed and changed signature of [diff], in order.
List<String> impactChangedSymbols(UnitContractDiff diff) {
  final out = <String>[];
  void add(String sig) {
    for (final n in _namesOf(sig)) {
      if (_validName(n) && !out.contains(n)) out.add(n);
    }
  }

  for (final f in diff.files) {
    f.added.forEach(add);
    f.removed.forEach(add);
    for (final c in f.changed) {
      add(c.before);
      add(c.after);
    }
  }
  return out;
}

bool _pubspecDeclares(String pubspec, String pkg) {
  final keyRe = RegExp('^\\s+${RegExp.escape(pkg)}\\s*:');
  var inSection = false;
  int? sectionIndent;
  for (final raw in pubspec.split('\n')) {
    final line = raw.replaceAll('\r', '');
    final t = line.trim();
    if (t.isEmpty || t.startsWith('#')) continue;
    final indent = line.length - line.trimLeft().length;
    if (indent == 0) {
      inSection = t == 'dependencies:' || t == 'dev_dependencies:';
      sectionIndent = null;
      continue;
    }
    if (!inSection) continue;
    sectionIndent ??= indent;
    if (indent != sectionIndent) continue;
    if (keyRe.hasMatch(line)) return true;
  }
  return false;
}

bool _importsUnit(ImportResolver resolver, String path, String? pkg, Set<String> unitSet) {
  for (final spec in resolver.importsOf(path)) {
    if (pkg != null && spec.startsWith('package:$pkg/')) return true;
    final r = resolver.resolve(path, spec);
    if (r != null && unitSet.contains(r)) return true;
  }
  return false;
}

/// The other units (sorted) that depend on [unit]: by package pubspec when both are packages and the dependent's pubspec is known, else by measured imports.
List<String> impactDependents({
  required String unit,
  required Map<String, List<String>> unitFiles,
  required List<SourceFile> files,
  Map<String, String> pubspecs = const {},
  Map<String, String> packageToProject = const {},
}) {
  final own = [for (final p in unitFiles[unit] ?? const <String>[]) normalizeRelPath(p)];
  if (own.isEmpty) return const [];
  final ownSet = own.toSet();
  final pkg = impactPackageOf(own);
  ImportResolver? resolver;
  final out = <String>[];
  for (final e in unitFiles.entries) {
    if (e.key == unit || e.value.isEmpty) continue;
    final paths = [for (final p in e.value) normalizeRelPath(p)];
    final folder = _packageFolder(paths);
    final pubspec = folder == null ? null : pubspecs[folder];
    if (pkg != null && pubspec != null) {
      if (_pubspecDeclares(pubspec, pkg)) out.add(e.key);
      continue;
    }
    resolver ??= ImportResolver(files, packageToProject: packageToProject);
    final r = resolver;
    if (paths.any((p) => _importsUnit(r, p, pkg, ownSet))) out.add(e.key);
  }
  out.sort();
  return out;
}

/// One usage site of a changed symbol in a dependent unit.
class ImpactUsageSite {
  /// Creates a site.
  const ImpactUsageSite({required this.path, required this.line, required this.symbol, required this.text});

  /// Project-prefixed path of the file.
  final String path;

  /// 1-based line of the usage.
  final int line;

  /// The changed symbol used here.
  final String symbol;

  /// The trimmed line plus its context lines, joined by ` | `.
  final String text;

  /// JSON representation.
  Map<String, Object?> toJson() => {'path': path, 'line': line, 'symbol': symbol, 'text': text};

  /// One prompt line: `- path:line [symbol] text`.
  String toPromptLine() => '- $path:$line [$symbol] $text';
}

/// The usage sites of the changed symbols in one dependent unit, capped.
class ImpactUsage {
  /// Creates a usage record.
  const ImpactUsage({this.sites = const [], this.droppedSites = 0, this.importingFiles = const []});

  /// The kept usage sites, sorted by path, line and symbol.
  final List<ImpactUsageSite> sites;

  /// Number of sites beyond the cap.
  final int droppedSites;

  /// Dependent files that import the changed unit.
  final List<String> importingFiles;

  /// Distinct paths of the kept sites, sorted.
  List<String> get paths => ({for (final s in sites) s.path}.toList()..sort());

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'sites': [for (final s in sites) s.toJson()],
    'droppedSites': droppedSites,
    'importingFiles': importingFiles,
  };
}

/// The usage sites of [symbols] in the [dependentFiles] that import the unit of [unitPaths] (resolved imports plus word-boundary grep, import/export lines skipped), capped at [maxSites].
ImpactUsage impactUsageSites({
  required List<String> symbols,
  required List<String> unitPaths,
  required List<SourceFile> dependentFiles,
  required List<SourceFile> files,
  Map<String, String> packageToProject = const {},
  int maxSites = kImpactMaxSites,
}) {
  final own = [for (final p in unitPaths) normalizeRelPath(p)];
  if (symbols.isEmpty || own.isEmpty || dependentFiles.isEmpty) return const ImpactUsage();
  final ownSet = own.toSet();
  final pkg = impactPackageOf(own);
  final resolver = ImportResolver(files, packageToProject: packageToProject);
  final importing = [
    for (final f in dependentFiles)
      if (_importsUnit(resolver, normalizeRelPath(f.path), pkg, ownSet)) f,
  ];
  if (importing.isEmpty) return const ImpactUsage();
  final patterns = {for (final s in symbols) s: RegExp('\\b${RegExp.escape(s)}\\b')};
  final all = <ImpactUsageSite>[];
  for (final f in importing) {
    final path = normalizeRelPath(f.path);
    final lines = f.content.split('\n');
    for (var i = 0; i < lines.length; i++) {
      final t = lines[i].trim();
      if (t.startsWith('import ') || t.startsWith('export ')) continue;
      for (final e in patterns.entries) {
        if (!e.value.hasMatch(lines[i])) continue;
        final from = math.max(0, i - kImpactSiteContextLines);
        final to = math.min(lines.length - 1, i + kImpactSiteContextLines);
        final ctx = [
          for (var j = from; j <= to; j++)
            if (lines[j].trim().isNotEmpty) lines[j].trim(),
        ];
        all.add(ImpactUsageSite(path: path, line: i + 1, symbol: e.key, text: ctx.join(' | ')));
      }
    }
  }
  all.sort((a, b) {
    final c = a.path.compareTo(b.path);
    if (c != 0) return c;
    final l = a.line.compareTo(b.line);
    return l != 0 ? l : a.symbol.compareTo(b.symbol);
  });
  final cap = maxSites < 0 ? 0 : maxSites;
  final kept = all.take(cap).toList();
  return ImpactUsage(
    sites: List.unmodifiable(kept),
    droppedSites: all.length - kept.length,
    importingFiles: List.unmodifiable([for (final f in importing) normalizeRelPath(f.path)]),
  );
}

/// One planned impact call: a changed unit, one dependent unit, the API diff and the usage sites.
class ImpactCandidate {
  /// Creates a candidate.
  const ImpactCandidate({
    required this.project,
    required this.changedUnit,
    required this.dependentUnit,
    required this.diff,
    required this.usage,
  });

  /// The project of both units.
  final String project;

  /// The unit whose exported API changed.
  final String changedUnit;

  /// The unit that depends on it.
  final String dependentUnit;

  /// The contract diff of the changed unit.
  final UnitContractDiff diff;

  /// The usage sites in the dependent unit.
  final ImpactUsage usage;

  /// `changedUnit -> dependentUnit`.
  String get label => '$changedUnit -> $dependentUnit';

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'project': project,
    'changedUnit': changedUnit,
    'dependentUnit': dependentUnit,
    'label': label,
    'diff': diff.toJson(),
    'usage': usage.toJson(),
  };
}

/// The impact calls of one review: the calls to run and the candidates dropped beyond the cap.
class ImpactPlan {
  /// Creates a plan.
  const ImpactPlan({this.calls = const [], this.dropped = const []});

  /// The calls to run (at most the cap).
  final List<ImpactCandidate> calls;

  /// Candidates beyond the cap (never run, logged as a warning).
  final List<ImpactCandidate> dropped;

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'calls': [for (final c in calls) c.toJson()],
    'dropped': [for (final c in dropped) c.toJson()],
  };
}

/// Plans one impact call per dependent unit with usage sites of every non-empty diff (in diff order, dependents sorted); the first [maxCalls] run, the rest are dropped.
ImpactPlan planImpactCalls({
  required List<UnitContractDiff> diffs,
  required Map<String, List<String>> unitFiles,
  required List<SourceFile> files,
  Map<String, String> pubspecs = const {},
  Map<String, String> packageToProject = const {},
  int maxCalls = kImpactMaxCalls,
  int maxSites = kImpactMaxSites,
}) {
  final candidates = <ImpactCandidate>[];
  for (final d in diffs) {
    if (d.isEmpty) continue;
    final own = unitFiles[d.unit] ?? const <String>[];
    if (own.isEmpty) continue;
    final symbols = impactChangedSymbols(d);
    if (symbols.isEmpty) continue;
    final dependents = impactDependents(
      unit: d.unit,
      unitFiles: unitFiles,
      files: files,
      pubspecs: pubspecs,
      packageToProject: packageToProject,
    );
    for (final dep in dependents) {
      final depSet = {for (final p in unitFiles[dep] ?? const <String>[]) normalizeRelPath(p)};
      final usage = impactUsageSites(
        symbols: symbols,
        unitPaths: own,
        dependentFiles: [
          for (final f in files)
            if (depSet.contains(normalizeRelPath(f.path))) f,
        ],
        files: files,
        packageToProject: packageToProject,
        maxSites: maxSites,
      );
      if (usage.sites.isEmpty) continue;
      candidates.add(
        ImpactCandidate(project: d.project, changedUnit: d.unit, dependentUnit: dep, diff: d, usage: usage),
      );
    }
  }
  final cap = maxCalls < 0 ? 0 : maxCalls;
  return ImpactPlan(
    calls: List.unmodifiable(candidates.take(cap)),
    dropped: List.unmodifiable(candidates.skip(cap)),
  );
}

const String _kReviewImpactInstructions = '''
$kGantryPreamble
[context]
This is the REVIEW step (impact). One unit changed its exported API. You see the API diff of that unit and the usage sites of the changed symbols in ONE dependent unit; the files of those usage sites are attached in full.
[/context]
[goal]
Answer exactly one question: do these API changes break these usages?
[/goal]
[tasks]
- Report only real breakage as blocker or major: compile errors, or changed semantics a usage relies on.
- Every finding cites 'path:line' of an attached usage file; Gantry drops findings whose citation is not an attached file line.
- Every finding gives triggerKind reachable|hypothetical and a one-line trigger naming the realistic path that breaks.
- No findings when nothing breaks - an empty list is a fine answer.
- summary is one paragraph.
<important>No taste review, no unrelated findings - only whether the API changes break the shown usages.</important>
[/tasks]
[output]
findings => severity, text, path, citation, triggerKind, trigger;
summary => one paragraph;
[/output]
''';

/// Stage impact review: one changed unit API diff plus one dependent unit's usage sites -> breakage findings.
class ReviewImpactPart implements StructuredCallPart {
  /// Creates the part.
  const ReviewImpactPart();

  @override
  String get systemInstructions => _kReviewImpactInstructions;

  @override
  List<JsonProperty> get properties => [
    ArrayProperty(
      'findings',
      itemsType: JsonPropertyType.object,
      objectProperties: {
        'severity': StringProperty('severity'),
        'text': StringProperty('text'),
        'path': StringProperty('path'),
        'citation': StringProperty('citation'),
        'triggerKind': StringProperty('triggerKind'),
        'trigger': StringProperty('trigger'),
      },
    ),
    StringProperty('summary'),
  ];

  @override
  String get outputName => 'review_impact';

  @override
  String get outputDescription =>
      'Whether the exported API changes of one unit break the usage sites in one dependent unit: cited findings and a summary.';

  /// The impact call input: intent, decisions, unit names, the question, the API diff, the usage sites and the attached files note.
  static String buildInput({
    required String intent,
    required ImpactCandidate candidate,
    List<RunDecision> decisions = const [],
  }) {
    final sb = StringBuffer()
      ..writeln('### RUN INTENT ###')
      ..writeln(intent.trim().isEmpty ? '(none)' : intent.trim())
      ..writeln('### END RUN INTENT ###');
    writeDecisionBlock(sb, decisions);
    sb
      ..writeln()
      ..writeln('### REVIEW IMPACT ###')
      ..writeln('Project: ${candidate.project}')
      ..writeln('Changed unit: ${candidate.changedUnit}')
      ..writeln('Dependent unit: ${candidate.dependentUnit}')
      ..writeln('Question: $kReviewImpactQuestion')
      ..writeln('### END ###')
      ..writeln()
      ..writeln('### API DIFF OF ${candidate.changedUnit} ###')
      ..write(renderContractDiffSection([candidate.diff]))
      ..writeln('### END API DIFF ###')
      ..writeln()
      ..writeln('### USAGE SITES IN ${candidate.dependentUnit} ###');
    final usage = candidate.usage;
    if (usage.sites.isEmpty) sb.writeln('(none)');
    for (final s in usage.sites) {
      sb.writeln(s.toPromptLine());
    }
    if (usage.droppedSites > 0) sb.writeln('... ${usage.droppedSites} more usage site(s) not shown');
    sb
      ..writeln('### END USAGE SITES ###')
      ..writeln()
      ..writeln('Attached in full: ${usage.paths.isEmpty ? '(none)' : usage.paths.join(', ')}. Only these files can be cited.');
    return sb.toString();
  }

  /// The findings of an impact answer parsed like mapper findings for [project]; non-map and empty-text entries are skipped.
  static List<ReviewFinding> parseFindings(Map<String, dynamic> json, {required String project}) {
    final raw = json['findings'];
    return [
      if (raw is List)
        for (final f in raw)
          if (f is Map && '${f['text'] ?? ''}'.trim().isNotEmpty)
            ReviewFinding.fromJson(Map<String, dynamic>.from(f), project: project),
    ];
  }
}
