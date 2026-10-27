import 'package:gantry_platform_base/gantry_platform_base.dart';

import 'import_resolver.dart';

/// Chars assumed for an owned file that does not exist yet (the executor writes it from scratch).
const int kNewFileAllowanceChars = 6000;

/// Fixed output tokens of the answer JSON around the files (summary, manual tasks, notes).
const int kSummaryOverheadTokens = 1500;

/// Share of a hub file's chars expected in the output, in percent (hub files are extended additively).
const int kHubOutputSharePercent = 30;

/// Output tokens per 40 chars: chars / 4 times 1.3 (JSON escaping and reasoning slack).
const int kOutputTokensPer40Chars = 13;

/// Expected output tokens of [weightedChars] chars of written code (chars / 4 * 1.3, rounded up).
int outputTokensForChars(int weightedChars) => (weightedChars * kOutputTokensPer40Chars + 39) ~/ 40;

/// One file of an output estimate: its role, the chars it was sized from and its expected output tokens.
class OutputEstimateEntry {
  /// Creates an entry.
  const OutputEstimateEntry({required this.path, required this.role, required this.chars, required this.weightedChars});

  /// Project-prefixed path.
  final String path;

  /// owned (exists), new (owned, not in the snapshot yet) or hub.
  final String role;

  /// Chars of the file (the allowance for a new file).
  final int chars;

  /// Chars expected in the output (hub files only count their share).
  final int weightedChars;

  /// True for owned files (existing or new).
  bool get isOwned => role != 'hub';

  /// Expected output tokens of this file alone (no overhead).
  int get tokens => outputTokensForChars(weightedChars);

  /// JSON representation.
  Map<String, Object?> toJson() => {'path': path, 'role': role, 'chars': chars, 'tokens': tokens};
}

/// The local output estimate of one work package, computed from file sizes before any call.
class OutputEstimate {
  /// Creates an estimate.
  const OutputEstimate({required this.tokens, this.entries = const [], this.overheadTokens = kSummaryOverheadTokens});

  /// Expected output tokens of the whole answer (files plus overhead).
  final int tokens;

  /// The per-file breakdown.
  final List<OutputEstimateEntry> entries;

  /// The fixed overhead included in [tokens].
  final int overheadTokens;

  /// The owned entries (existing and new).
  List<OutputEstimateEntry> get owned => [
    for (final e in entries)
      if (e.isOwned) e,
  ];

  /// The hub entries.
  List<OutputEstimateEntry> get hub => [
    for (final e in entries)
      if (!e.isOwned) e,
  ];

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'tokens': tokens,
    'overheadTokens': overheadTokens,
    'files': [for (final e in entries) e.toJson()],
  };
}

/// Expected output tokens of [entries] plus the fixed overhead.
int estimateTokensOfEntries(Iterable<OutputEstimateEntry> entries) {
  var weighted = 0;
  for (final e in entries) {
    weighted += e.weightedChars;
  }
  return outputTokensForChars(weighted) + kSummaryOverheadTokens;
}

/// Estimates the output of [wp] from the sizes of [files] (the snapshot): owned files that exist count in
/// full, owned files that do not exist count [newFileAllowanceChars], hub files count 30 percent; the total
/// is chars / 4 * 1.3 rounded up plus [kSummaryOverheadTokens].
OutputEstimate estimateWpOutput(
  PlanWorkPackage wp,
  List<SourceFile> files, {
  int newFileAllowanceChars = kNewFileAllowanceChars,
}) {
  final byPath = <String, SourceFile>{for (final f in files) normalizeRelPath(f.path): f};
  final entries = <OutputEstimateEntry>[];
  final seen = <String>{};
  for (final raw in wp.files) {
    final p = normalizeRelPath(raw);
    if (p.isEmpty || !seen.add(p)) continue;
    final f = byPath[p];
    if (f == null) {
      entries.add(OutputEstimateEntry(path: p, role: 'new', chars: newFileAllowanceChars, weightedChars: newFileAllowanceChars));
    } else {
      entries.add(OutputEstimateEntry(path: p, role: 'owned', chars: f.content.length, weightedChars: f.content.length));
    }
  }
  for (final raw in wp.hubFiles) {
    final p = normalizeRelPath(raw);
    if (p.isEmpty || !seen.add(p)) continue;
    final chars = byPath[p]?.content.length ?? 0;
    entries.add(
      OutputEstimateEntry(path: p, role: 'hub', chars: chars, weightedChars: (chars * kHubOutputSharePercent + 99) ~/ 100),
    );
  }
  return OutputEstimate(tokens: estimateTokensOfEntries(entries), entries: List.unmodifiable(entries));
}

/// True when [e] fits an output [budget] (tokens).
bool fitsBudget(OutputEstimate e, int budget) => e.tokens <= budget;

/// One proposed part of a split work package: its owned files and expected output (hub files included).
class SplitChunk {
  /// Creates a chunk.
  const SplitChunk({required this.files, required this.tokens});

  /// Owned project-prefixed paths of this part.
  final List<String> files;

  /// Expected output tokens of this part (its files, every hub file share and the overhead).
  final int tokens;

  /// JSON representation.
  Map<String, Object?> toJson() => {'files': files, 'tokens': tokens};
}

/// A proposal to split one work package into parts that each fit an output budget.
class SplitProposal {
  /// Creates a proposal.
  const SplitProposal({required this.budget, required this.estimate, this.chunks = const [], this.unsplittable = const []});

  /// The output budget every chunk must fit.
  final int budget;

  /// The estimate of the unsplit work package.
  final OutputEstimate estimate;

  /// The proposed parts (largest first).
  final List<SplitChunk> chunks;

  /// Owned files that exceed the budget on their own (with the hub files); they cannot be split further.
  final List<OutputEstimateEntry> unsplittable;

  /// True when every owned file landed in a chunk that fits.
  bool get fits => unsplittable.isEmpty;

  /// True when the unsplit work package already fits.
  bool get needsNoSplit => fitsBudget(estimate, budget);

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'budget': budget,
    'estimateTokens': estimate.tokens,
    'fits': fits,
    'chunks': [for (final c in chunks) c.toJson()],
    'unsplittable': [for (final u in unsplittable) u.toJson()],
  };
}

/// True for a test file (`*_test.dart`, `*.test.ts(x)`, `*.spec.ts(x)`).
bool isTestPath(String path) {
  final name = normalizeRelPath(path).split('/').last.toLowerCase();
  return name.endsWith('_test.dart') || name.contains('.test.') || name.contains('.spec.');
}

String _stem(String path) {
  var name = normalizeRelPath(path).split('/').last.toLowerCase();
  if (name.endsWith('_test.dart')) return name.substring(0, name.length - '_test.dart'.length);
  for (final marker in const ['.test.', '.spec.']) {
    final i = name.indexOf(marker);
    if (i > 0) return name.substring(0, i);
  }
  final dot = name.lastIndexOf('.');
  return dot > 0 ? name.substring(0, dot) : name;
}

/// Owned test file to the owned source file it belongs to: the source it imports (when the test exists in
/// [files]), else the source with the same base name.
Map<String, String> pairTestsWithSources(List<String> owned, List<SourceFile> files) {
  final sources = [
    for (final p in owned)
      if (!isTestPath(p)) normalizeRelPath(p),
  ];
  final sourceSet = sources.toSet();
  final resolver = ImportResolver(files);
  final out = <String, String>{};
  for (final raw in owned) {
    final t = normalizeRelPath(raw);
    if (!isTestPath(t)) continue;
    String? match;
    if (resolver.exists(t)) {
      for (final spec in resolver.importsOf(t)) {
        final r = resolver.resolve(t, spec);
        if (r != null && sourceSet.contains(r)) {
          match = r;
          break;
        }
      }
    }
    if (match == null) {
      final stem = _stem(t);
      for (final s in sources) {
        if (_stem(s) == stem) {
          match = s;
          break;
        }
      }
    }
    if (match != null) out[t] = match;
  }
  return out;
}

/// Proposes a split of [wp] into parts that each fit [budget]: owned files are grouped greedily by size
/// (first fit, largest first), a test file stays with the source it imports when both are owned, and every
/// part carries all hub files; a file that exceeds the budget alone is reported as unsplittable.
SplitProposal proposeWpSplit(
  PlanWorkPackage wp,
  List<SourceFile> files,
  int budget, {
  int newFileAllowanceChars = kNewFileAllowanceChars,
}) {
  final estimate = estimateWpOutput(wp, files, newFileAllowanceChars: newFileAllowanceChars);
  final hub = estimate.hub;
  final owned = estimate.owned;
  final byPath = {for (final e in owned) e.path: e};
  int tokensOf(List<OutputEstimateEntry> group) => estimateTokensOfEntries([...hub, ...group]);
  int weightOf(List<OutputEstimateEntry> group) => group.fold<int>(0, (s, e) => s + e.weightedChars);

  final pairs = pairTestsWithSources([for (final e in owned) e.path], files);
  final units = <List<OutputEstimateEntry>>[];
  final placed = <String>{};
  for (final e in owned) {
    if (isTestPath(e.path) && pairs.containsKey(e.path)) continue;
    final unit = <OutputEstimateEntry>[e];
    placed.add(e.path);
    for (final t in owned) {
      if (pairs[t.path] == e.path && placed.add(t.path)) unit.add(t);
    }
    units.add(unit);
  }
  for (final e in owned) {
    if (placed.add(e.path)) units.add([byPath[e.path]!]);
  }

  final placeable = <List<OutputEstimateEntry>>[];
  final unsplittable = <OutputEstimateEntry>[];
  for (final unit in units) {
    if (tokensOf(unit) <= budget) {
      placeable.add(unit);
      continue;
    }
    for (final e in unit) {
      if (tokensOf([e]) <= budget) {
        placeable.add([e]);
      } else {
        unsplittable.add(e);
      }
    }
  }
  placeable.sort((a, b) {
    final c = weightOf(b).compareTo(weightOf(a));
    return c != 0 ? c : a.first.path.compareTo(b.first.path);
  });

  final chunks = <List<OutputEstimateEntry>>[];
  for (final unit in placeable) {
    var done = false;
    for (final chunk in chunks) {
      if (tokensOf([...chunk, ...unit]) <= budget) {
        chunk.addAll(unit);
        done = true;
        break;
      }
    }
    if (!done) chunks.add([...unit]);
  }

  return SplitProposal(
    budget: budget,
    estimate: estimate,
    chunks: List.unmodifiable([
      for (final c in chunks) SplitChunk(files: List.unmodifiable([for (final e in c) e.path]), tokens: tokensOf(c)),
    ]),
    unsplittable: List.unmodifiable(unsplittable),
  );
}
