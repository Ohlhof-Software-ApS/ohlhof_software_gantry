import '../config/run_config.dart' show KnowledgeRef;
import '../config/validation.dart';
import 'surface_map.dart';

class _Heading {
  const _Heading(this.line, this.level, this.text);

  final int line;
  final int level;
  final String text;
}

/// Knowledge files projected into prompt blocks: only the requested markdown
/// sections (or the whole file for plain-string refs), plus warnings for
/// everything that could not be found. Never fatal.
class KnowledgeProjection {
  /// Creates a projection.
  const KnowledgeProjection({required this.markdown, this.issues = const <ValidationIssue>[]});

  /// The knowledge blocks, separated by blank lines ('' when none).
  final String markdown;

  /// Warnings (missing files, missing or ambiguous sections).
  final List<ValidationIssue> issues;

  /// True when no block was produced.
  bool get isEmpty => markdown.trim().isEmpty;

  static final RegExp _headingRe = RegExp(r'^(#{1,6})\s+(.*?)\s*#*\s*$');
  static final RegExp _numberingRe = RegExp(r'^\d+(?:\.\d+)*\.?\s+');

  /// Projects [refs], reading files through [read] (null or a throw = missing).
  ///
  /// A ref with sections includes, per section, the heading (any level) whose
  /// text equals the section name (trimmed, case-insensitive) up to the next
  /// heading of the same or higher level; an unambiguous prefix match (also
  /// ignoring leading numbering like `6.`) counts too. A ref without sections
  /// includes the whole file only when it was given as a plain string (its key
  /// path does not end in `.file`); a map ref without sections is a warning.
  /// [sourceFile] anchors the issues (the run file).
  static KnowledgeProjection project(
    List<KnowledgeRef> refs,
    String? Function(String path) read, {
    String sourceFile = 'run.yaml',
  }) {
    final issues = <ValidationIssue>[];
    final blocks = <String>[];

    void warn(KnowledgeRef ref, String message) =>
        issues.add(ValidationIssue.warning(sourceFile, ref.keyPath, message));

    for (final ref in refs) {
      final file = normalizeRelPath(ref.file);
      String? content;
      try {
        content = read(file);
      } catch (error) {
        warn(ref, 'knowledge file $file could not be read: $error');
        continue;
      }
      if (content == null) {
        warn(ref, 'knowledge file $file not found');
        continue;
      }

      if (ref.sections.isEmpty) {
        if (_isPlain(ref)) {
          blocks.add(_block(file, null, content.trim()));
        } else {
          warn(ref, 'knowledge file $file has no sections listed - skipped (list sections or give the file as a plain string)');
        }
        continue;
      }

      final lines = content.split('\n');
      final headings = _headings(lines);
      for (final section in ref.sections) {
        final found = _find(headings, section);
        final heading = found.heading;
        if (heading == null) {
          warn(ref, 'section "$section" of $file: ${found.problem}');
          continue;
        }
        var end = lines.length;
        for (final h in headings) {
          if (h.line > heading.line && h.level <= heading.level) {
            end = h.line;
            break;
          }
        }
        blocks.add(_block(file, section, lines.sublist(heading.line, end).join('\n').trim()));
      }
    }

    return KnowledgeProjection(markdown: blocks.join('\n\n'), issues: List.unmodifiable(issues));
  }

  static bool _isPlain(KnowledgeRef ref) => !ref.keyPath.endsWith('.file');

  static String _block(String file, String? section, String body) {
    final title = section == null ? file : '$file § $section';
    return '### KNOWLEDGE: $title ###\n$body\n### END KNOWLEDGE ###';
  }

  static List<_Heading> _headings(List<String> lines) {
    final out = <_Heading>[];
    var fenced = false;
    for (var i = 0; i < lines.length; i++) {
      final t = lines[i].trimRight();
      final trimmed = t.trimLeft();
      if (trimmed.startsWith('```') || trimmed.startsWith('~~~')) {
        fenced = !fenced;
        continue;
      }
      if (fenced) continue;
      final m = _headingRe.firstMatch(t);
      if (m == null) continue;
      final text = (m.group(2) ?? '').trim();
      if (text.isEmpty) continue;
      out.add(_Heading(i, m.group(1)!.length, text));
    }
    return out;
  }

  static String _norm(String s) => s.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');

  static String _bare(String s) => _norm(s.replaceFirst(_numberingRe, ''));

  static ({_Heading? heading, String problem}) _find(List<_Heading> headings, String section) {
    final want = _norm(section);
    if (want.isEmpty) return (heading: null, problem: 'empty section name');
    final exact = headings.where((h) => _norm(h.text) == want).toList();
    if (exact.isNotEmpty) return (heading: exact.first, problem: '');

    final wantBare = _bare(section);
    final prefix = headings.where((h) {
      final t = _norm(h.text);
      final bare = _bare(h.text);
      return t.startsWith(want) || (wantBare.isNotEmpty && bare.startsWith(wantBare));
    }).toList();
    if (prefix.length == 1) return (heading: prefix.single, problem: '');
    if (prefix.length > 1) {
      return (
        heading: null,
        problem: 'ambiguous - matches ${prefix.map((h) => '"${h.text}"').join(', ')}; use the full heading text',
      );
    }
    final known = headings.take(12).map((h) => '"${h.text}"').join(', ');
    return (heading: null, problem: 'not found (headings: ${known.isEmpty ? '(none)' : known})');
  }
}
