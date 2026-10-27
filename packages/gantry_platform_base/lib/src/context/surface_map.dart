/// The surface map: signatures, doc comments and imports of scoped files that
/// are NOT attached in full, plus the [SourceFile] every context step reads.
///
/// Ported from Micro Shaper v2 (models/surface_map.dart) without Shaper types.
/// Paths are `<project>/<project-relative path>` (Shaper workspace mode).
library;

/// [raw] as a clean relative path: backslashes become `/`, no leading `./`,
/// no leading or trailing slash.
String normalizeRelPath(String raw) {
  var s = raw.replaceAll('\\', '/').trim();
  while (s.startsWith('./')) {
    s = s.substring(2);
  }
  while (s.startsWith('/')) {
    s = s.substring(1);
  }
  while (s.endsWith('/') && s.length > 1) {
    s = s.substring(0, s.length - 1);
  }
  return s;
}

/// The first segment of [path] (the project in `<project>/...` paths).
String firstPathSegment(String path) {
  final p = normalizeRelPath(path);
  final idx = p.indexOf('/');
  return idx == -1 ? p : p.substring(0, idx);
}

String _collapse(String s) => s.replaceAll(RegExp(r'\s+'), ' ').trim();

/// One file of a run snapshot: `<project>/<project-relative path>`, its text
/// and whether the model may change it.
class SourceFile {
  /// Creates a source file.
  const SourceFile({required this.path, required this.content, this.readOnly = false});

  /// `<project>/<project-relative path>`.
  final String path;

  /// The full file content.
  final String content;

  /// True when the model must never output changes to this file.
  final bool readOnly;

  /// The project (first path segment).
  String get project => firstPathSegment(path);

  /// The path inside the project (without the project prefix).
  String get relPath {
    final p = normalizeRelPath(path);
    final idx = p.indexOf('/');
    return idx == -1 ? '' : p.substring(idx + 1);
  }

  @override
  String toString() => 'SourceFile($path, ${content.length} chars${readOnly ? ', RO' : ''})';
}

/// The kind of one surface member.
enum SurfaceMemberKind {
  /// A class, mixin or extension.
  klass('class'),

  /// An enum.
  enumeration('enum'),

  /// A top-level function.
  function('function'),

  /// A class member function or constructor.
  method('method'),

  /// A getter.
  getter('getter'),

  /// A constant.
  constant('const'),

  /// A TS interface.
  interface('interface'),

  /// A typedef / TS type alias.
  typeAlias('type'),

  /// A React component.
  component('component'),

  /// A TS export list.
  export('export'),

  /// Anything else (fields, variables).
  other('other');

  const SurfaceMemberKind(this.label);

  /// Prompt label (`class`, `enum`, `type`, `const`, ...).
  final String label;
}

/// One public member of a file: its signature (declaration up to the body)
/// and the doc comment right above it.
class SurfaceMember {
  /// Creates a member.
  const SurfaceMember({required this.kind, required this.signature, this.doc = '', this.isExported = true});

  /// The member kind.
  final SurfaceMemberKind kind;

  /// Declaration text up to the body, whitespace collapsed.
  final String signature;

  /// The doc comment above the declaration, collapsed.
  final String doc;

  /// TS/JS: false for module-private top-level members. Dart: always true.
  final bool isExported;

  /// One prompt line: `- doc — signature` (doc capped), with a
  /// `(not exported)` marker for module-private TS members.
  String toLine({int maxDocChars = 240}) {
    var d = _collapse(doc);
    if (d.length > maxDocChars) d = '${d.substring(0, maxDocChars)}…';
    final marker = isExported ? '' : ' (not exported)';
    if (d.isEmpty) return '- $signature$marker';
    return '- $d — $signature$marker';
  }
}

/// The surface of one file.
class SurfaceEntry {
  /// Creates an entry.
  const SurfaceEntry({
    required this.path,
    required this.language,
    this.imports = const <String>[],
    this.members = const <SurfaceMember>[],
    required this.lineCount,
    required this.contentHash,
    this.isReadOnly = false,
    this.doc = '',
  });

  /// `<project>/<project-relative path>`.
  final String path;

  /// `dart`, `ts` (ts/tsx/js/jsx/mjs/cjs), otherwise the extension.
  final String language;

  /// Raw import specifiers (`package:…`, `../x.dart`, `@/lib/api`, `react`).
  final List<String> imports;

  /// Public members in file order.
  final List<SurfaceMember> members;

  /// Physical line count.
  final int lineCount;

  /// `'<length>-<hashCode>'` of the content: a cache key, not a digest.
  final String contentHash;

  /// True for read-only files.
  final bool isReadOnly;

  /// File-level preview for non-code files (first non-empty lines).
  final String doc;

  /// A copy with the given fields replaced.
  SurfaceEntry copyWith({
    String? path,
    String? language,
    List<String>? imports,
    List<SurfaceMember>? members,
    int? lineCount,
    String? contentHash,
    bool? isReadOnly,
    String? doc,
  }) {
    return SurfaceEntry(
      path: path ?? this.path,
      language: language ?? this.language,
      imports: imports ?? this.imports,
      members: members ?? this.members,
      lineCount: lineCount ?? this.lineCount,
      contentHash: contentHash ?? this.contentHash,
      isReadOnly: isReadOnly ?? this.isReadOnly,
      doc: doc ?? this.doc,
    );
  }
}

/// All surface entries of a snapshot plus the prompt renderer.
class SurfaceMap {
  /// Creates a map of [entries].
  const SurfaceMap(this.entries);

  /// An empty map.
  const SurfaceMap.empty() : entries = const <SurfaceEntry>[];

  /// The section header (wording kept from the Shaper).
  static const String header =
      '### SURFACE MAP — signatures, doc comments and imports of scoped files that are NOT attached in full (use exact paths; ask nothing about them, they exist as shown) ###';

  /// The section footer.
  static const String footer = '### END SURFACE MAP ###';

  /// The entries, sorted by path.
  final List<SurfaceEntry> entries;

  /// All entry paths (normalized).
  Set<String> get paths => entries.map((e) => normalizeRelPath(e.path)).toSet();

  /// The entry of [path], or null.
  SurfaceEntry? entryFor(String path) {
    final p = normalizeRelPath(path);
    for (final e in entries) {
      if (normalizeRelPath(e.path) == p) return e;
    }
    return null;
  }

  /// The prompt section. Files in [excludePaths] (attached in full) are left
  /// out; empty string when nothing remains. A negative [maxMembersPerFile]
  /// shows every member.
  String render({Set<String> excludePaths = const <String>{}, int maxMembersPerFile = 40}) {
    final excluded = excludePaths.map(normalizeRelPath).toSet();
    final visible = entries.where((e) => !excluded.contains(normalizeRelPath(e.path))).toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    if (visible.isEmpty) return '';

    final sb = StringBuffer()
      ..writeln(header)
      ..writeln();

    for (final e in visible) {
      sb.writeln('## ${e.path} (${e.lineCount} lines${e.isReadOnly ? ', RO' : ''})');
      if (e.imports.isNotEmpty) sb.writeln('imports: ${e.imports.join(', ')}');
      if (e.doc.trim().isNotEmpty) sb.writeln('preview: ${_collapse(e.doc)}');
      final shown = maxMembersPerFile < 0 ? e.members : e.members.take(maxMembersPerFile);
      for (final m in shown) {
        sb.writeln(m.toLine());
      }
      final more = maxMembersPerFile < 0 ? 0 : e.members.length - maxMembersPerFile;
      if (more > 0) sb.writeln('- … $more more member(s)');
      sb.writeln();
    }

    sb.writeln(footer);
    return sb.toString();
  }

  /// chars ~/ 4 of the rendered section.
  int estimateTokens({Set<String> excludePaths = const <String>{}, int maxMembersPerFile = 40}) =>
      estimateTokensOf(render(excludePaths: excludePaths, maxMembersPerFile: maxMembersPerFile));

  /// chars ~/ 4 of [text].
  static int estimateTokensOf(String text) => text.length ~/ 4;
}
