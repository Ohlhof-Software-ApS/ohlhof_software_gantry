import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:ohlhof_software_ai_core/call.dart' show FileAttachment;

import 'import_resolver.dart';

/// How much of the snapshot one AI call sees.
enum ContextMode {
  /// Every snapshot file attached in full.
  full,

  /// Owned + hub + dossier + contract + import closure in full, the rest as
  /// surface map, within a token budget.
  selected,

  /// No files, surface map of everything.
  surface,

  /// Nothing.
  none;

  /// Mode by name, [selected] when unknown.
  static ContextMode parse(String raw) {
    final s = raw.trim().toLowerCase();
    for (final m in values) {
      if (m.name == s) return m;
    }
    return selected;
  }
}

String _k(int n) => n >= 1000 ? '${(n / 1000).toStringAsFixed(1)}k' : '$n';

/// A file that would have been attached in full but did not fit the budget.
class ContextDrop {
  /// Creates a drop record.
  const ContextDrop({required this.path, required this.group, required this.tokens});

  /// The dropped path.
  final String path;

  /// closure | contract | dossier | hub.
  final String group;

  /// Its estimated token cost.
  final int tokens;

  @override
  String toString() => '$path ($group, ~${_k(tokens)} tokens)';
}

/// The deterministic result of a context selection.
class ContextSelection {
  /// Creates a selection.
  const ContextSelection({
    required this.mode,
    required this.fullFiles,
    required this.surfaceSection,
    required this.budgetTokens,
    required this.estimatedTokens,
    this.dropped = const <ContextDrop>[],
    this.newFiles = const <String>[],
    required this.explanation,
  });

  /// The mode that produced it.
  final ContextMode mode;

  /// Files attached in full.
  final List<SourceFile> fullFiles;

  /// The surface map section for everything else ('' when none).
  final String surfaceSection;

  /// The budget the selection was made against.
  final int budgetTokens;

  /// Full files + surface section, chars / 4 (forUnit uses its chars-per-token ratio instead).
  final int estimatedTokens;

  /// Files dropped to the surface map because of the budget, in drop order.
  final List<ContextDrop> dropped;

  /// Owned paths that do not exist in the snapshot yet.
  final List<String> newFiles;

  /// Preflight text (mode, counts, tokens, drops) for logs and prompts.
  final String explanation;

  /// Paths attached in full.
  List<String> get fullPaths => fullFiles.map((f) => normalizeRelPath(f.path)).toList(growable: false);

  /// True when a surface section exists.
  bool get hasSurface => surfaceSection.trim().isNotEmpty;

  /// The surface section as context sections list (empty when none).
  List<String> get contextSections => hasSurface ? <String>[surfaceSection] : const <String>[];

  /// The full files as core file attachments.
  List<FileAttachment> get attachments => [
    for (final f in fullFiles) FileAttachment(path: f.path, content: f.content, readOnly: f.readOnly),
  ];
}

/// Deterministic context selection — no AI, no randomness, same input gives
/// the same selection. Ported from Micro Shaper v2.
class ContextSelector {
  ContextSelector._();

  /// Default token budget.
  static const int kDefaultBudgetTokens = 150000;

  /// Default characters per provider token for request estimates (measured: 2,447,503 chars counted as 1,024,444 tokens).
  static const double kDefaultCharsPerToken = 2.2;

  /// Groups in budget drop order (owned and extra files are never dropped).
  static const List<String> dropOrder = ['closure', 'contract', 'dossier', 'hub'];

  /// Rough cost of one attached file (content + path + wrapper, chars / 4).
  static int estimateFileTokens(SourceFile f) => (f.content.length + f.path.length + 120) ~/ 4;

  /// Estimated tokens of [chars] at [charsPerToken] (rounded up; an invalid ratio uses the default, negative chars count as 0).
  static int tokensAtRatio(int chars, {double charsPerToken = kDefaultCharsPerToken}) {
    final ratio = charsPerToken.isFinite && charsPerToken > 0 ? charsPerToken : kDefaultCharsPerToken;
    final c = chars < 0 ? 0 : chars;
    return (c / ratio).ceil();
  }

  /// Selects the context of one call.
  ///
  /// selected: groups owned (never dropped; oversize warns), extra (never
  /// dropped), hub, dossier, contract, closure (import depth 1 of
  /// owned+extra+hub). Over budget: closure drops first, then contract,
  /// dossier, hub (largest file first within a group).
  static ContextSelection select({
    required List<SourceFile> files,
    required SurfaceMap map,
    required ContextMode mode,
    required List<String> ownedFiles,
    List<String> hubFiles = const <String>[],
    List<String> dossierFiles = const <String>[],
    List<String> contractFiles = const <String>[],
    List<String> extraFull = const <String>[],
    int budgetTokens = kDefaultBudgetTokens,
    Map<String, String> packageToProject = const {},
  }) {
    switch (mode) {
      case ContextMode.full:
        return _full(files, budgetTokens);
      case ContextMode.surface:
        final surface = map.render();
        final tokens = SurfaceMap.estimateTokensOf(surface);
        return ContextSelection(
          mode: mode,
          fullFiles: const <SourceFile>[],
          surfaceSection: surface,
          budgetTokens: budgetTokens,
          estimatedTokens: tokens,
          explanation:
              'Context preflight — mode: surface · budget ${_k(budgetTokens)} tokens\n'
              '- full files: 0\n'
              '- surface map: ${map.entries.length} file(s) (~${_k(tokens)} tokens)\n'
              '- total ≈ ${_k(tokens)} tokens',
        );
      case ContextMode.none:
        return ContextSelection(
          mode: mode,
          fullFiles: const <SourceFile>[],
          surfaceSection: '',
          budgetTokens: budgetTokens,
          estimatedTokens: 0,
          explanation: 'Context preflight — mode: none · no files, no surface map',
        );
      case ContextMode.selected:
        return _selected(
          files: files,
          map: map,
          owned: ownedFiles,
          extra: extraFull,
          hub: hubFiles,
          dossier: dossierFiles,
          contract: contractFiles,
          budgetTokens: budgetTokens,
          packageToProject: packageToProject,
        );
    }
  }

  /// [paths] (never dropped) + import closure depth 1 in full.
  static ContextSelection forFiles(
    List<SourceFile> files,
    SurfaceMap map,
    Iterable<String> paths, {
    int budgetTokens = kDefaultBudgetTokens,
    Map<String, String> packageToProject = const {},
  }) {
    return _selected(
      files: files,
      map: map,
      owned: const <String>[],
      extra: paths.toList(growable: false),
      hub: const <String>[],
      dossier: const <String>[],
      contract: const <String>[],
      budgetTokens: budgetTokens,
      packageToProject: packageToProject,
    );
  }

  /// All files of project [projectPrefix] in full, the rest as surface map;
  /// an empty prefix means all files. Never drops (review mapper and the
  /// full-per-project fallback knob).
  static ContextSelection forProject(
    List<SourceFile> files,
    SurfaceMap map,
    String projectPrefix, {
    int budgetTokens = kDefaultBudgetTokens,
  }) {
    final prefix = normalizeRelPath(projectPrefix);
    final selected = files.where((f) {
      if (prefix.isEmpty) return true;
      final p = normalizeRelPath(f.path);
      return p == prefix || p.startsWith('$prefix/');
    }).toList()..sort((a, b) => normalizeRelPath(a.path).compareTo(normalizeRelPath(b.path)));

    final fullTokens = selected.fold<int>(0, (s, f) => s + estimateFileTokens(f));
    final excluded = selected.map((f) => normalizeRelPath(f.path)).toSet();
    final surface = map.render(excludePaths: excluded);
    final surfaceTokens = SurfaceMap.estimateTokensOf(surface);
    final total = fullTokens + surfaceTokens;
    final others = map.entries.where((e) => !excluded.contains(normalizeRelPath(e.path))).length;

    final sb = StringBuffer()
      ..writeln(
        'Context preflight — mode: full per project "${prefix.isEmpty ? '(all)' : prefix}" · budget ${_k(budgetTokens)} tokens',
      )
      ..writeln('- full files: ${selected.length} (~${_k(fullTokens)} tokens)')
      ..writeln('- surface map: $others other file(s) (~${_k(surfaceTokens)} tokens)');
    if (total > budgetTokens) {
      sb.writeln('- WARNING: total exceeds the budget; the project is larger than one call comfortably holds');
    }
    sb.write('- total ≈ ${_k(total)} tokens');

    return ContextSelection(
      mode: ContextMode.full,
      fullFiles: List.unmodifiable(selected),
      surfaceSection: surface,
      budgetTokens: budgetTokens,
      estimatedTokens: total,
      explanation: sb.toString(),
    );
  }

  /// Every file of one review unit ([unitPaths]) in full, everything else as surface map (or the precomputed [surface], e.g. barrel surfaces of package units); never drops; estimate at [charsPerToken].
  static ContextSelection forUnit(
    List<SourceFile> files,
    SurfaceMap map,
    Iterable<String> unitPaths, {
    String unitName = '',
    int budgetTokens = kDefaultBudgetTokens,
    double charsPerToken = kDefaultCharsPerToken,
    String? surface,
  }) {
    final wanted = unitPaths.map(normalizeRelPath).where((p) => p.isNotEmpty).toSet();
    final selected = files.where((f) => wanted.contains(normalizeRelPath(f.path))).toList()
      ..sort((a, b) => normalizeRelPath(a.path).compareTo(normalizeRelPath(b.path)));

    final excluded = selected.map((f) => normalizeRelPath(f.path)).toSet();
    final surfaceText = surface ?? map.render(excludePaths: excluded);
    final fullChars = selected.fold<int>(0, (s, f) => s + f.content.length + f.path.length + 120);
    final chars = fullChars + surfaceText.length;
    final total = tokensAtRatio(chars, charsPerToken: charsPerToken);
    final ratio = charsPerToken.isFinite && charsPerToken > 0 ? charsPerToken : kDefaultCharsPerToken;
    final others = map.entries.where((e) => !excluded.contains(normalizeRelPath(e.path))).length;
    final name = unitName.trim().isEmpty ? '(unnamed)' : unitName.trim();

    final sb = StringBuffer()
      ..writeln('Context preflight — mode: full per unit "$name" · budget ${_k(budgetTokens)} tokens')
      ..writeln('- full files: ${selected.length} (every file of unit $name, $fullChars chars)')
      ..writeln('- surface map: $others other file(s) (${surfaceText.length} chars)')
      ..writeln('- estimate at $ratio chars per token');
    if (total > budgetTokens) {
      sb.writeln(
        '- WARNING: unit $name exceeds the budget (~${_k(total)} > ${_k(budgetTokens)} tokens); nothing was dropped',
      );
    }
    sb.write('- total ≈ ${_k(total)} tokens');

    return ContextSelection(
      mode: ContextMode.full,
      fullFiles: List.unmodifiable(selected),
      surfaceSection: surfaceText,
      budgetTokens: budgetTokens,
      estimatedTokens: total,
      explanation: sb.toString(),
    );
  }

  /// Contract files of [touchedProjects]: all edge files where from or to is
  /// touched, plus all paths of seams containing a touched project's file.
  static List<String> contractFilesFor(Iterable<String> touchedProjects, WorkspaceConfig workspace) {
    final touched = touchedProjects.toSet();
    final out = <String>{};
    for (final e in workspace.edges) {
      if (touched.contains(e.from) || touched.contains(e.to)) out.addAll(e.files.map(normalizeRelPath));
    }
    for (final s in workspace.seams) {
      if (s.paths.any((p) => touched.contains(firstPathSegment(p)))) out.addAll(s.paths.map(normalizeRelPath));
    }
    out.removeWhere((p) => p.isEmpty);
    return out.toList()..sort();
  }

  // ---------------------------------------------------------------------
  // Internals
  // ---------------------------------------------------------------------

  static ContextSelection _full(List<SourceFile> files, int budgetTokens) {
    final sorted = List<SourceFile>.from(files)
      ..sort((a, b) => normalizeRelPath(a.path).compareTo(normalizeRelPath(b.path)));
    final tokens = sorted.fold<int>(0, (s, f) => s + estimateFileTokens(f));
    final sb = StringBuffer()
      ..writeln('Context preflight — mode: full — every snapshot file attached · budget ${_k(budgetTokens)} tokens')
      ..writeln('- full files: ${sorted.length} (~${_k(tokens)} tokens)')
      ..writeln('- surface map: none');
    if (tokens > budgetTokens) sb.writeln('- WARNING: total exceeds the budget');
    sb.write('- total ≈ ${_k(tokens)} tokens');
    return ContextSelection(
      mode: ContextMode.full,
      fullFiles: List.unmodifiable(sorted),
      surfaceSection: '',
      budgetTokens: budgetTokens,
      estimatedTokens: tokens,
      explanation: sb.toString(),
    );
  }

  static ContextSelection _selected({
    required List<SourceFile> files,
    required SurfaceMap map,
    required List<String> owned,
    required List<String> extra,
    required List<String> hub,
    required List<String> dossier,
    required List<String> contract,
    required int budgetTokens,
    required Map<String, String> packageToProject,
  }) {
    final byPath = <String, SourceFile>{for (final f in files) normalizeRelPath(f.path): f};
    final chosen = <String>[];
    final groupOf = <String, String>{};
    final newFiles = <String>[];

    void take(Iterable<String> raw, String group, {bool collectMissing = false}) {
      for (final r in raw) {
        final p = normalizeRelPath(r);
        if (p.isEmpty || groupOf.containsKey(p)) continue;
        if (!byPath.containsKey(p)) {
          if (collectMissing && !newFiles.contains(p)) newFiles.add(p);
          continue;
        }
        groupOf[p] = group;
        chosen.add(p);
      }
    }

    take(owned, 'owned', collectMissing: true);
    take(extra, 'extra');
    take(hub, 'hub');
    take(dossier, 'dossier');
    take(contract, 'contract');

    final seeds = [
      for (final p in chosen)
        if (groupOf[p] == 'owned' || groupOf[p] == 'extra' || groupOf[p] == 'hub') p,
    ];
    final resolver = ImportResolver(files, map: map, packageToProject: packageToProject);
    final closure = resolver.closure(seeds, depth: 1).toList()..sort();
    take(closure, 'closure');

    final tokensOf = <String, int>{for (final p in chosen) p: estimateFileTokens(byPath[p]!)};
    var used = tokensOf.values.fold<int>(0, (s, t) => s + t);
    final droppedSet = <String>{};
    final dropped = <ContextDrop>[];

    for (final group in dropOrder) {
      if (used <= budgetTokens) break;
      final candidates = [
        for (final p in chosen)
          if (groupOf[p] == group) p,
      ]..sort((a, b) {
          final c = tokensOf[b]!.compareTo(tokensOf[a]!);
          return c != 0 ? c : a.compareTo(b);
        });
      for (final p in candidates) {
        if (used <= budgetTokens) break;
        droppedSet.add(p);
        used -= tokensOf[p]!;
        dropped.add(ContextDrop(path: p, group: group, tokens: tokensOf[p]!));
      }
    }

    final oversized = used > budgetTokens;
    final full = [
      for (final p in chosen)
        if (!droppedSet.contains(p)) byPath[p]!,
    ];
    final counts = <String, int>{};
    for (final f in full) {
      final g = groupOf[normalizeRelPath(f.path)]!;
      counts[g] = (counts[g] ?? 0) + 1;
    }

    final fullSet = full.map((f) => normalizeRelPath(f.path)).toSet();
    final surface = map.render(excludePaths: fullSet);
    final surfaceTokens = SurfaceMap.estimateTokensOf(surface);
    final surfaceCount = map.entries.where((e) => !fullSet.contains(normalizeRelPath(e.path))).length;
    final total = used + surfaceTokens;

    final sb = StringBuffer()
      ..writeln('Context preflight — mode: selected · budget ${_k(budgetTokens)} tokens')
      ..writeln(
        '- full files: ${full.length} (~${_k(used)} tokens): '
        '${counts['owned'] ?? 0} owned, ${counts['extra'] ?? 0} extra, ${counts['hub'] ?? 0} hub, '
        '${counts['dossier'] ?? 0} dossier, ${counts['contract'] ?? 0} contract, '
        '${counts['closure'] ?? 0} import closure',
      )
      ..writeln('- surface map: $surfaceCount file(s) (~${_k(surfaceTokens)} tokens)');
    if (dropped.isNotEmpty) sb.writeln('- dropped (over budget, surface only): ${dropped.join(', ')}');
    if (newFiles.isNotEmpty) sb.writeln('- new files (not in snapshot yet): ${newFiles.join(', ')}');
    if (oversized) sb.writeln('- WARNING: the owned files alone exceed the budget — attached anyway');
    sb.write('- total ≈ ${_k(total)} tokens');

    return ContextSelection(
      mode: ContextMode.selected,
      fullFiles: List.unmodifiable(full),
      surfaceSection: surface,
      budgetTokens: budgetTokens,
      estimatedTokens: total,
      dropped: List.unmodifiable(dropped),
      newFiles: List.unmodifiable(newFiles),
      explanation: sb.toString(),
    );
  }
}
