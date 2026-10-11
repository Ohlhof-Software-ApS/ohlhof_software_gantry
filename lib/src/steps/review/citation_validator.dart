import '../../context/surface_map.dart';
import '../../engine/step_context.dart';
import '../../events/run_event.dart';

/// Blackboard key of the findings rejected for invalid citations; they are
/// listed in the REPORT.md appendix and never acted on.
const String kRejectedCitationsKey = 'rejectedCitations';

/// One parsed `path:line` or `path:line-line` citation.
class Citation {
  /// Creates a citation.
  const Citation({required this.path, required this.fromLine, required this.toLine});

  /// Project-prefixed normalized path.
  final String path;

  /// First cited line (1-based).
  final int fromLine;

  /// Last cited line (equal to [fromLine] for a single line).
  final int toLine;

  @override
  String toString() => fromLine == toLine ? '$path:$fromLine' : '$path:$fromLine-$toLine';
}

/// A finding that failed citation validation.
class RejectedFinding<T> {
  /// Creates the record.
  const RejectedFinding({required this.item, required this.citation, required this.reason});

  /// The rejected finding.
  final T item;

  /// Its citation as the model wrote it.
  final String citation;

  /// Why it was rejected.
  final String reason;
}

/// Kept and rejected findings of one validation pass.
class CitationValidation<T> {
  /// Creates the result.
  const CitationValidation({required this.kept, required this.rejected});

  /// Findings whose citation points at physical lines of an attached file.
  final List<T> kept;

  /// Findings dropped with a reason (logged, never acted on).
  final List<RejectedFinding<T>> rejected;
}

/// The honest oracle of triage and review, ported from the Shaper
/// WpVerifyPart.parse/citationProblem rules: a citation is `path:line`
/// (optionally `path:line-line`), the path must be a file attached IN FULL
/// to that very call and every cited line must lie within its physical
/// line count.
abstract final class CitationValidator {
  static final RegExp _citationRe = RegExp(r'^(.+?):(\d+)(?:\s*([-–:])\s*(\d+))?$');

  /// Physical line count of an attached file (what the model saw).
  static int lineCountOf(String content) => content.isEmpty ? 0 : content.split('\n').length;

  /// Path -> physical line count of the files attached in full to a call.
  static Map<String, int> lineCounts(Iterable<SourceFile> attached) => {
    for (final f in attached) normalizeRelPath(f.path): lineCountOf(f.content),
  };

  /// The parsed citation, or null when [raw] is not `path:line[-line]`; a
  /// trailing `:column` is accepted and ignored.
  static Citation? parse(String raw) {
    final m = _citationRe.firstMatch(raw.trim());
    if (m == null) return null;
    final from = int.tryParse(m.group(2)!) ?? 0;
    final end = m.group(4);
    final to = end == null || m.group(3) == ':' ? from : (int.tryParse(end) ?? from);
    return Citation(path: normalizeRelPath(m.group(1)!.trim()), fromLine: from, toLine: to);
  }

  /// Null when [citation] names physical lines of a file in [attached]
  /// (path -> line count), otherwise the reason it is rejected.
  static String? problem(String citation, Map<String, int> attached) {
    final c = citation.trim();
    if (c.isEmpty) return 'no citation';
    final parsed = parse(c);
    if (parsed == null) return 'citation "$c" is not path:line';
    final count = attached[parsed.path];
    if (count == null) return 'cited file "${parsed.path}" is not attached in full';
    if (parsed.fromLine < 1 || parsed.fromLine > count) {
      return 'line ${parsed.fromLine} is outside "${parsed.path}" ($count lines)';
    }
    if (parsed.toLine < parsed.fromLine || parsed.toLine > count) {
      return 'line range ${parsed.fromLine}-${parsed.toLine} is outside "${parsed.path}" ($count lines)';
    }
    return null;
  }

  /// Splits [findings] into kept and rejected by the citation [citationOf]
  /// returns for each, checked against [attached].
  static CitationValidation<T> validate<T>(
    Iterable<T> findings,
    Map<String, int> attached,
    String Function(T item) citationOf,
  ) {
    final kept = <T>[];
    final rejected = <RejectedFinding<T>>[];
    for (final f in findings) {
      final citation = citationOf(f);
      final reason = problem(citation, attached);
      if (reason == null) {
        kept.add(f);
      } else {
        rejected.add(RejectedFinding<T>(item: f, citation: citation, reason: reason));
      }
    }
    return CitationValidation<T>(kept: List.unmodifiable(kept), rejected: List.unmodifiable(rejected));
  }

  /// The valid citations of [citations] (deduplicated) and the problems of
  /// the invalid ones.
  static ({List<String> kept, List<String> problems}) filter(
    Iterable<String> citations,
    Map<String, int> attached,
  ) {
    final kept = <String>[];
    final problems = <String>[];
    for (final c in citations) {
      final t = c.trim();
      if (t.isEmpty) continue;
      final p = problem(t, attached);
      if (p == null) {
        if (!kept.contains(t)) kept.add(t);
      } else {
        problems.add(p);
      }
    }
    return (kept: kept, problems: problems);
  }

  /// Appends [rejected] entries ({text, citation, reason, ...}) to the
  /// blackboard list [kRejectedCitationsKey] and logs one info event.
  static void record(StepContext ctx, {required String source, required List<Map<String, Object?>> rejected}) {
    if (rejected.isEmpty) return;
    final raw = ctx.blackboard[kRejectedCitationsKey];
    final list = <Object?>[if (raw is List) ...raw];
    for (final r in rejected) {
      final duplicate = list.any(
        (e) => e is Map && e['source'] == source && e['text'] == r['text'] && e['citation'] == r['citation'],
      );
      if (duplicate) continue;
      list.add(<String, Object?>{'source': source, ...r});
    }
    ctx.blackboard[kRejectedCitationsKey] = list;
    ctx.emit(RunEventType.info, {
      'message': '$source: ${rejected.length} finding(s) rejected for invalid citations - never acted on',
      'source': source,
      'rejectedCitations': rejected,
    });
  }
}
