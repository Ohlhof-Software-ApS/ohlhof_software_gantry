import 'dart:io';
import 'dart:math' as math;

import '../../config/workspace_config.dart';
import '../../context/snapshot_reader.dart' show kSnapshotExcludedDirs, kSnapshotExcludedPodsDir, kSnapshotMaxFileBytes;
import '../../context/surface_extractor.dart';
import '../../context/surface_map.dart';

/// The read-only tools the investigate loop understands.
const List<String> kInvestigateTools = ['list', 'read', 'grep', 'surface', 'refs'];

/// Extensions the investigate tools treat as readable text.
const Set<String> kInvestigateTextExtensions = {
  '.dart', '.ts', '.tsx', '.js', '.jsx', '.mjs', '.cjs', '.json', '.yaml', '.yml', '.md', '.css', //
  '.scss', '.html', '.sql', '.txt', '.arb', '.xml', '.gradle', '.kts', '.kt', '.swift', '.sh', '.toml',
  '.csv', '.graphql', '.proto',
};

/// Extensionless file names the investigate tools treat as text.
const Set<String> kInvestigateTextFileNames = {'Dockerfile', 'Makefile'};

String _s(Object? v) => v == null || v is Map || v is List ? '' : '$v'.trim();

int _i(Object? v) {
  if (v is num) return v.toInt();
  return int.tryParse(_s(v)) ?? 0;
}

String _clip(String line, {int max = 200}) => line.length <= max ? line : '${line.substring(0, max)}…';

/// One tool request of the model (unused fields are '' or 0).
class InvestigateToolRequest {
  /// Creates a request.
  const InvestigateToolRequest({
    required this.tool,
    this.path = '',
    this.fromLine = 0,
    this.toLine = 0,
    this.pattern = '',
    this.scope = '',
    this.symbol = '',
    this.why = '',
  });

  /// list | read | grep | surface | refs.
  final String tool;

  /// Project-prefixed path (list, read, surface).
  final String path;

  /// First line of a read (1-based, 0 = start).
  final int fromLine;

  /// Last line of a read (0 = as far as the cap allows).
  final int toLine;

  /// Regular expression of a grep.
  final String pattern;

  /// Path prefix of a grep ('' = the whole scope).
  final String scope;

  /// Identifier of a refs request.
  final String symbol;

  /// Why the model wants this.
  final String why;

  /// Parses one request object.
  factory InvestigateToolRequest.fromJson(Map<String, dynamic> json) => InvestigateToolRequest(
    tool: _s(json['tool']).toLowerCase(),
    path: _s(json['path']),
    fromLine: _i(json['fromLine']),
    toLine: _i(json['toLine']),
    pattern: json['pattern'] is String ? json['pattern'] as String : _s(json['pattern']),
    scope: _s(json['scope']),
    symbol: _s(json['symbol']),
    why: _s(json['why']),
  );

  /// Parses the `requests` array; entries without a tool are dropped.
  static List<InvestigateToolRequest> parseList(Object? raw) => [
    if (raw is List)
      for (final item in raw)
        if (item is Map && _s(item['tool']).isNotEmpty) InvestigateToolRequest.fromJson(Map<String, dynamic>.from(item)),
  ];

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'tool': tool,
    'path': path,
    'fromLine': fromLine,
    'toLine': toLine,
    'pattern': pattern,
    'scope': scope,
    'symbol': symbol,
    'why': why,
  };
}

/// The size-capped result of one tool request.
class InvestigateToolResult {
  /// Creates a result.
  const InvestigateToolResult({
    required this.round,
    required this.tool,
    this.path = '',
    this.query = '',
    this.fromLine = 0,
    this.toLine = 0,
    required this.text,
    this.refused = false,
    this.why = '',
    this.filesSeen = const [],
  });

  /// The round (call number) that requested it.
  final int round;

  /// The tool.
  final String tool;

  /// The path (grep: the scope prefix).
  final String path;

  /// grep pattern or refs symbol.
  final String query;

  /// First line returned by a read.
  final int fromLine;

  /// Last line returned by a read.
  final int toLine;

  /// The result text shown to the model.
  final String text;

  /// True when the request was refused or invalid.
  final bool refused;

  /// The model's reason.
  final String why;

  /// Files whose content (or surface) this result showed.
  final List<String> filesSeen;

  /// Short label (`read x lines 1-40`, `grep /p/ in s`, ...).
  String get label => switch (tool) {
    'read' => 'read $path${toLine > 0 ? ' lines $fromLine-$toLine' : ''}',
    'grep' => 'grep /$query/ in ${path.isEmpty ? '(whole scope)' : path}',
    'refs' => 'refs $query',
    'list' || 'surface' => '$tool ${path.isEmpty ? '(scope roots)' : path}',
    _ => '$tool $path',
  };

  /// The full prompt block.
  String render() =>
      '### TOOL RESULT (round $round) $label${why.isEmpty ? '' : ' — why: $why'} ###\n$text\n### END TOOL RESULT ###';

  /// The one-line form used once the history budget is exhausted.
  String collapsedLine() => tool == 'read' && toLine > 0
      ? '- $path lines $fromLine-$toLine (read in round $round; collapsed - read it again if you still need it)'
      : '- $label (round $round; collapsed - request it again if you still need it)';

  /// A copy with [newText].
  InvestigateToolResult withText(String newText) => InvestigateToolResult(
    round: round,
    tool: tool,
    path: path,
    query: query,
    fromLine: fromLine,
    toLine: toLine,
    text: newText,
    refused: refused,
    why: why,
    filesSeen: filesSeen,
  );

  /// JSON representation (round trail).
  Map<String, Object?> toJson() => {
    'round': round,
    'tool': tool,
    'path': path,
    'query': query,
    'fromLine': fromLine,
    'toLine': toLine,
    'refused': refused,
    'why': why,
    'filesSeen': filesSeen,
    'chars': text.length,
    'text': text,
  };
}

/// Read-only, size-capped tools over the scope of an investigation. No
/// shell, no writes; paths are `<project>/...` and must start with a scope
/// prefix (the whole workspace when the scope is empty). Dot-named files and
/// folders are never readable.
class InvestigateTools {
  /// Creates the tools; [projectRootOf] maps a project to its worktree.
  InvestigateTools({required this.workspace, required this.projectRootOf, List<String> scope = const []})
    : scope = List.unmodifiable(scope.map(normalizeRelPath).where((s) => s.isNotEmpty).toSet().toList()..sort());

  /// Max entries of a list.
  static const int maxListEntries = 300;

  /// Max lines of one read.
  static const int maxReadLines = 400;

  /// Max chars of one read.
  static const int maxReadChars = 40000;

  /// Max hits of a grep or refs.
  static const int maxGrepHits = 100;

  /// Hard cap of every result text.
  static const int maxResultChars = 44000;

  /// Files larger than this are never read.
  static const int maxReadBytes = 2 * 1024 * 1024;

  /// Max files one walk collects.
  static const int maxWalkFiles = 5000;

  /// The prefix of every refusal.
  static const String refusedOutsideScope = 'refused: outside scope';

  /// The workspace.
  final WorkspaceConfig workspace;

  /// Project -> worktree root.
  final String Function(String project) projectRootOf;

  /// Normalized scope prefixes (empty = whole workspace).
  final List<String> scope;

  /// The roots every walk starts from.
  List<String> get scopeRoots => scope.isEmpty ? (workspace.projectNames.toList()..sort()) : scope;

  /// The normalized path when [raw] is a safe in-scope path, else null.
  String? checkPath(String raw) {
    final p = normalizeRelPath(raw);
    if (p.isEmpty) return null;
    final segments = p.split('/');
    if (segments.any((s) => s.isEmpty || s == '.' || s == '..' || s.startsWith('.'))) return null;
    if (workspace.project(segments.first) == null) return null;
    if (scope.isEmpty) return p;
    for (final s in scope) {
      if (p == s || p.startsWith('$s/')) return p;
    }
    return null;
  }

  String _abs(String p) {
    final project = firstPathSegment(p);
    var root = projectRootOf(project).replaceAll('\\', '/');
    while (root.length > 1 && root.endsWith('/')) {
      root = root.substring(0, root.length - 1);
    }
    final rest = p.length > project.length ? p.substring(project.length + 1) : '';
    return rest.isEmpty ? root : '$root/$rest';
  }

  static bool _isText(String name) {
    final base = name.split('/').last;
    if (kInvestigateTextFileNames.contains(base)) return true;
    final dot = base.lastIndexOf('.');
    if (dot <= 0) return false;
    return kInvestigateTextExtensions.contains(base.substring(dot).toLowerCase());
  }

  static bool _excludedDir(String rel, String name) =>
      kSnapshotExcludedDirs.contains(name) || rel.endsWith('/$kSnapshotExcludedPodsDir');

  static List<String> _lines(String content) {
    final lines = content.replaceAll('\r\n', '\n').split('\n');
    if (lines.isNotEmpty && lines.last.isEmpty) lines.removeLast();
    return lines;
  }

  String? _readText(String p, {int maxBytes = maxReadBytes}) {
    final f = File(_abs(p));
    try {
      if (!f.existsSync() || f.lengthSync() > maxBytes) return null;
      return f.readAsStringSync();
    } catch (_) {
      return null;
    }
  }

  /// Project-prefixed text files at or below [prefix] (sorted, capped).
  List<String> filesUnder(String prefix, {int limit = maxWalkFiles}) {
    final abs = _abs(prefix);
    final type = FileSystemEntity.typeSync(abs, followLinks: false);
    if (type == FileSystemEntityType.file) return _isText(prefix) ? [prefix] : const <String>[];
    if (type != FileSystemEntityType.directory) return const <String>[];
    final out = <String>[];
    final queue = <(String, String)>[(abs, prefix)];
    while (queue.isNotEmpty && out.length < limit) {
      final (dirAbs, dirRel) = queue.removeLast();
      List<FileSystemEntity> entries;
      try {
        entries = Directory(dirAbs).listSync(followLinks: false);
      } on FileSystemException {
        continue;
      }
      for (final e in entries) {
        final name = e.path.replaceAll('\\', '/').split('/').last;
        if (name.startsWith('.')) continue;
        final rel = '$dirRel/$name';
        if (e is Directory) {
          if (!_excludedDir(rel, name)) queue.add((e.path, rel));
          continue;
        }
        if (e is File && _isText(name) && out.length < limit) out.add(rel);
      }
    }
    out.sort();
    return out;
  }

  /// Every text file of the scope (<= the snapshot size cap) as source files.
  List<SourceFile> scopeFiles() {
    final paths = <String>{
      for (final root in scopeRoots)
        if (checkPath(root) != null) ...filesUnder(root),
    }.toList()..sort();
    final out = <SourceFile>[];
    for (final p in paths) {
      final content = _readText(p, maxBytes: kSnapshotMaxFileBytes);
      if (content != null) out.add(SourceFile(path: p, content: content, readOnly: true));
    }
    return out;
  }

  /// Executes [r] for [round]; never throws, every result is size-capped.
  InvestigateToolResult run(InvestigateToolRequest r, int round) {
    final tool = r.tool.trim().toLowerCase();
    final result = switch (tool) {
      'list' => _list(r, round),
      'read' => _read(r, round),
      'grep' => _grep(r, round),
      'surface' => _surface(r, round),
      'refs' => _refs(r, round),
      _ => _result(
        r,
        round,
        tool,
        path: r.path,
        refused: true,
        text: 'error: unknown tool "${r.tool}" (tools: ${kInvestigateTools.join(', ')})',
      ),
    };
    if (result.text.length <= maxResultChars) return result;
    return result.withText(
      '${result.text.substring(0, maxResultChars - 80)}\n[... result truncated at $maxResultChars chars ...]',
    );
  }

  InvestigateToolResult _result(
    InvestigateToolRequest r,
    int round,
    String tool, {
    String path = '',
    String query = '',
    int fromLine = 0,
    int toLine = 0,
    required String text,
    bool refused = false,
    List<String> filesSeen = const [],
  }) => InvestigateToolResult(
    round: round,
    tool: tool,
    path: path,
    query: query,
    fromLine: fromLine,
    toLine: toLine,
    text: text,
    refused: refused,
    why: r.why,
    filesSeen: filesSeen,
  );

  InvestigateToolResult _refused(InvestigateToolRequest r, int round, String tool, String path, {String query = ''}) =>
      _result(
        r,
        round,
        tool,
        path: path,
        query: query,
        refused: true,
        text: '$refusedOutsideScope: "$path" (scope: ${scopeRoots.join(', ')}; dot-named files are never readable)',
      );

  InvestigateToolResult _list(InvestigateToolRequest r, int round) {
    final raw = normalizeRelPath(r.path);
    if (raw.isEmpty) {
      return _result(
        r,
        round,
        'list',
        text: 'Scope roots (start every path with one of them):\n${scopeRoots.map((s) => '- $s/').join('\n')}',
      );
    }
    final p = checkPath(raw);
    if (p == null) return _refused(r, round, 'list', raw);
    final abs = _abs(p);
    final type = FileSystemEntity.typeSync(abs, followLinks: false);
    if (type == FileSystemEntityType.file) {
      return _result(r, round, 'list', path: p, text: '$p is a file (${_size(File(abs))} bytes) - use read or surface');
    }
    if (type != FileSystemEntityType.directory) return _result(r, round, 'list', path: p, text: 'not found: $p');
    List<FileSystemEntity> entities;
    try {
      entities = Directory(abs).listSync(followLinks: false);
    } on FileSystemException catch (e) {
      return _result(r, round, 'list', path: p, text: 'error: cannot list $p (${e.message})');
    }
    final lines = <String>[];
    for (final e in entities) {
      final name = e.path.replaceAll('\\', '/').split('/').last;
      if (name.startsWith('.')) continue;
      if (e is Directory) {
        if (_excludedDir('$p/$name', name)) continue;
        lines.add('- $name/');
      } else if (e is File) {
        lines.add('- $name (${_size(e)} bytes)');
      }
    }
    lines.sort();
    final shown = lines.take(maxListEntries).join('\n');
    final more = lines.length > maxListEntries
        ? '\n[... ${lines.length - maxListEntries} more entries omitted (max $maxListEntries) ...]'
        : '';
    return _result(r, round, 'list', path: p, text: '$p: ${lines.length} entries\n$shown$more');
  }

  static int _size(File f) {
    try {
      return f.lengthSync();
    } catch (_) {
      return 0;
    }
  }

  InvestigateToolResult _read(InvestigateToolRequest r, int round) {
    final raw = normalizeRelPath(r.path);
    final p = checkPath(raw);
    if (p == null) return _refused(r, round, 'read', raw);
    final abs = _abs(p);
    final type = FileSystemEntity.typeSync(abs, followLinks: false);
    if (type == FileSystemEntityType.directory) {
      return _result(r, round, 'read', path: p, text: '$p is a folder - use list or surface');
    }
    if (type != FileSystemEntityType.file) return _result(r, round, 'read', path: p, text: 'not found: $p');
    final content = _readText(p);
    if (content == null) {
      return _result(
        r,
        round,
        'read',
        path: p,
        text: 'error: $p is not readable as text or larger than ${maxReadBytes ~/ 1024} KB',
      );
    }
    final lines = _lines(content);
    final total = lines.length;
    if (total == 0) return _result(r, round, 'read', path: p, text: '$p is empty', filesSeen: [p]);
    final from = r.fromLine < 1 ? 1 : r.fromLine;
    if (from > total) {
      return _result(r, round, 'read', path: p, text: '$p has only $total lines (requested from line $from)');
    }
    var to = r.toLine < 1 || r.toLine > total ? total : r.toLine;
    if (to < from) to = from;
    final capTo = math.min(to, from + maxReadLines - 1);
    final sb = StringBuffer();
    var last = from - 1;
    for (var n = from; n <= capTo; n++) {
      final line = '$n: ${lines[n - 1]}\n';
      if (sb.length + line.length > maxReadChars) {
        if (n == from) {
          sb.write('${line.substring(0, maxReadChars - 40)} [line truncated]\n');
          last = n;
        }
        break;
      }
      sb.write(line);
      last = n;
    }
    final note = last < to
        ? '\n[truncated at line $last (max $maxReadLines lines / $maxReadChars chars per read) - read from line ${last + 1} for more]'
        : '';
    return _result(
      r,
      round,
      'read',
      path: p,
      fromLine: from,
      toLine: last,
      filesSeen: [p],
      text: '$p lines $from-$last of $total\n${sb.toString().trimRight()}$note',
    );
  }

  List<String>? _filesFor(String scopeArg) {
    if (scopeArg.isEmpty) {
      return <String>{
        for (final root in scopeRoots)
          if (checkPath(root) != null) ...filesUnder(root),
      }.toList()..sort();
    }
    final p = checkPath(scopeArg);
    if (p == null) return null;
    return filesUnder(p);
  }

  String _hits(RegExp regex, List<String> files, String what) {
    final hits = <String>[];
    var more = false;
    outer:
    for (final f in files) {
      final content = _readText(f, maxBytes: kSnapshotMaxFileBytes);
      if (content == null) continue;
      final lines = _lines(content);
      for (var i = 0; i < lines.length; i++) {
        if (!regex.hasMatch(lines[i])) continue;
        if (hits.length >= maxGrepHits) {
          more = true;
          break outer;
        }
        hits.add('$f:${i + 1}: ${_clip(lines[i].trim())}');
      }
    }
    if (hits.isEmpty) return 'no hits for $what in ${files.length} file(s)';
    final tail = more ? '\n[... more hits omitted (max $maxGrepHits) - narrow the pattern or the scope ...]' : '';
    return '${hits.length} hit(s) for $what in ${files.length} file(s):\n${hits.join('\n')}$tail';
  }

  InvestigateToolResult _grep(InvestigateToolRequest r, int round) {
    final scopeArg = normalizeRelPath(r.scope.isEmpty ? r.path : r.scope);
    final pattern = r.pattern;
    if (pattern.trim().isEmpty) {
      return _result(r, round, 'grep', path: scopeArg, refused: true, text: 'error: grep needs a pattern');
    }
    RegExp regex;
    try {
      regex = RegExp(pattern);
    } on FormatException catch (e) {
      return _result(
        r,
        round,
        'grep',
        path: scopeArg,
        query: pattern,
        refused: true,
        text: 'error: invalid regex "$pattern": ${e.message}',
      );
    }
    final files = _filesFor(scopeArg);
    if (files == null) return _refused(r, round, 'grep', scopeArg, query: pattern);
    return _result(r, round, 'grep', path: scopeArg, query: pattern, text: _hits(regex, files, '/$pattern/'));
  }

  InvestigateToolResult _refs(InvestigateToolRequest r, int round) {
    final symbol = r.symbol.trim().isEmpty ? r.pattern.trim() : r.symbol.trim();
    if (!RegExp(r'^[A-Za-z_$][A-Za-z0-9_$]*$').hasMatch(symbol)) {
      return _result(r, round, 'refs', query: symbol, refused: true, text: 'error: refs needs an identifier, got "$symbol"');
    }
    final regex = RegExp('(?<![A-Za-z0-9_\$])${RegExp.escape(symbol)}(?![A-Za-z0-9_\$])');
    final files = _filesFor('') ?? const <String>[];
    return _result(r, round, 'refs', query: symbol, text: _hits(regex, files, 'symbol $symbol'));
  }

  InvestigateToolResult _surface(InvestigateToolRequest r, int round) {
    final raw = normalizeRelPath(r.path);
    final p = checkPath(raw);
    if (p == null) return _refused(r, round, 'surface', raw);
    final abs = _abs(p);
    final type = FileSystemEntity.typeSync(abs, followLinks: false);
    if (type == FileSystemEntityType.file) {
      final content = _readText(p);
      if (content == null) return _result(r, round, 'surface', path: p, text: 'error: $p is not readable as text');
      final entry = SurfaceExtractor.extract(SourceFile(path: p, content: content, readOnly: true));
      final text = SurfaceMap([entry]).render(maxMembersPerFile: -1);
      return _result(r, round, 'surface', path: p, filesSeen: [p], text: text.isEmpty ? 'no surface for $p' : text);
    }
    if (type != FileSystemEntityType.directory) return _result(r, round, 'surface', path: p, text: 'not found: $p');
    final files = <SourceFile>[];
    for (final f in filesUnder(p, limit: 200)) {
      final content = _readText(f, maxBytes: kSnapshotMaxFileBytes);
      if (content != null) files.add(SourceFile(path: f, content: content, readOnly: true));
    }
    final text = SurfaceExtractor.buildMap(files).render();
    return _result(r, round, 'surface', path: p, text: text.isEmpty ? 'no code surface below $p' : text);
  }
}
