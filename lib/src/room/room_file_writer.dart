import 'dart:convert';
import 'dart:io';

import 'path_roots.dart';

/// The default write root folder names below the config root.
const List<String> kDefaultRoomWriteRootNames = ['workspaces', 'room', 'stacks', 'tmp'];

/// The refusal text of every relative or missing action location: the voice must ask Frank instead of guessing.
const String kRoomAmbiguousLocation =
    'the location is ambiguous: an absolute path is required - ask Frank where it should go';

/// True when [raw], trimmed, is non-empty and starts with `/` (so `~/x`, `./x`, `x/y` and an empty string are false).
bool isAbsoluteRoomPath(String raw) {
  final t = raw.trim();
  return t.isNotEmpty && t.startsWith('/');
}

String _trimSlash(String raw) {
  var p = raw.trim();
  while (p.length > 1 && p.endsWith('/')) {
    p = p.substring(0, p.length - 1);
  }
  return p;
}

/// The default write roots of [configRoot]: `configRoot/` plus each of `kDefaultRoomWriteRootNames`.
List<String> defaultRoomWriteRoots(String configRoot) {
  final root = _trimSlash(configRoot);
  final base = root == '/' ? '' : root;
  return [for (final n in kDefaultRoomWriteRootNames) '$base/$n'];
}

/// What a proposed write_file action would do: target, new-file flag, unchanged flag, redacted diff and byte count.
class RoomWritePlan {
  /// Creates a plan.
  const RoomWritePlan({
    required this.path,
    required this.isNewFile,
    required this.unchanged,
    required this.diff,
    required this.byteCount,
  });

  /// The absolute normalized target path.
  final String path;

  /// True when the target does not exist yet.
  final bool isNewFile;

  /// True when the current content equals the new content.
  final bool unchanged;

  /// The unified diff, already redacted.
  final String diff;

  /// The utf8 byte count of the new content.
  final int byteCount;

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'path': path,
    'isNewFile': isNewFile,
    'unchanged': unchanged,
    'diff': diff,
    'byteCount': byteCount,
  };
}

/// What an approved write_file action wrote: path, byte count, redacted diff and new-file flag.
class RoomWriteResult {
  /// Creates a result.
  const RoomWriteResult({required this.path, required this.byteCount, required this.diff, required this.isNewFile});

  /// The absolute normalized target path.
  final String path;

  /// The utf8 byte count written.
  final int byteCount;

  /// The unified diff against the content before the write, redacted.
  final String diff;

  /// True when the file did not exist before the write.
  final bool isNewFile;

  /// JSON representation.
  Map<String, Object?> toJson() => {'path': path, 'byteCount': byteCount, 'diff': diff, 'isNewFile': isNewFile};
}

/// Write-root containment, diff preparation and atomic writes for write_file actions (absolute target paths only).
class RoomFileWriter {
  /// Creates the writer; [writeRoots] default to `defaultRoomWriteRoots(configRoot)`, [redact] to identity.
  RoomFileWriter({required String configRoot, List<String>? writeRoots, String Function(String text)? redact})
    : configRoot = _absolute(configRoot, Directory.current.path),
      writeRoots = List.unmodifiable(
        _prepareRoots(writeRoots ?? defaultRoomWriteRoots(_absolute(configRoot, Directory.current.path)),
            _absolute(configRoot, Directory.current.path)),
      ),
      _redact = redact ?? _identity;

  /// The absolute normalized config root (used for diff display paths and relative write roots).
  final String configRoot;

  /// The absolute normalized write roots (no trailing slash).
  final List<String> writeRoots;

  final String Function(String text) _redact;

  static String _identity(String text) => text;

  static String _absolute(String raw, String base) {
    final t = raw.trim();
    return PathRoots.normalize(t.startsWith('/') ? t : '$base/$t');
  }

  static List<String> _prepareRoots(List<String> raw, String configRoot) {
    final out = <String>[];
    for (final r in raw) {
      if (r.trim().isEmpty) continue;
      final p = _absolute(r, configRoot);
      if (!out.contains(p)) out.add(p);
    }
    return out;
  }

  static bool _inside(String path, String root) => path.startsWith(root == '/' ? '/' : '$root/');

  static String _resolveExisting(String path) {
    final tail = <String>[];
    var current = path;
    while (true) {
      if (FileSystemEntity.typeSync(current) != FileSystemEntityType.notFound) {
        String real;
        try {
          real = PathRoots.normalize(File(current).resolveSymbolicLinksSync());
        } on FileSystemException catch (e) {
          throw RoomToolDenied('cannot resolve path: ${e.message}');
        }
        return tail.isEmpty ? real : PathRoots.normalize('$real/${tail.reversed.join('/')}');
      }
      if (FileSystemEntity.typeSync(current, followLinks: false) == FileSystemEntityType.link) {
        throw RoomToolDenied('dangling symbolic link in path: $current');
      }
      if (current == '/') return path;
      final idx = current.lastIndexOf('/');
      tail.add(current.substring(idx + 1));
      current = idx <= 0 ? '/' : current.substring(0, idx);
    }
  }

  /// The absolute lexical target of the absolute [rawPath] inside the write roots; a relative or empty path is refused as ambiguous; throws `RoomToolDenied` with a readable reason.
  String resolveTarget(String rawPath) {
    if (!isAbsoluteRoomPath(rawPath)) {
      throw RoomToolDenied('$kRoomAmbiguousLocation (path: "$rawPath")');
    }
    final raw = rawPath.trim();
    if (raw.contains('\u0000')) throw const RoomToolDenied('path contains a NUL character');
    final segments = raw.split(RegExp(r'[/\\]'));
    if (segments.contains('..')) {
      throw RoomToolDenied("path must not contain '..' segments: $raw");
    }
    if (segments.any((s) => s.isNotEmpty && s.startsWith('.'))) {
      throw RoomToolDenied('dot-named files and folders are never written: $raw');
    }
    final lexical = PathRoots.normalize(raw);
    if (writeRoots.contains(lexical)) {
      throw RoomToolDenied('$raw is a write root directory, not a file');
    }
    if (!writeRoots.any((r) => _inside(lexical, r))) {
      throw RoomToolDenied('outside the write roots: $raw (write roots: ${writeRoots.join(', ')})');
    }
    final resolved = _resolveExisting(lexical);
    final resolvedRoots = [for (final r in writeRoots) _resolveExisting(r)];
    if (!resolvedRoots.any((r) => _inside(resolved, r))) {
      throw RoomToolDenied('path resolves outside the write roots through a symbolic link: $raw');
    }
    if (FileSystemEntity.typeSync(lexical, followLinks: false) == FileSystemEntityType.link) {
      throw RoomToolDenied('target is a symbolic link: $raw');
    }
    if (FileSystemEntity.typeSync(lexical) == FileSystemEntityType.directory) {
      throw RoomToolDenied('target is a directory: $raw');
    }
    return lexical;
  }

  String _displayPath(String target) =>
      _inside(target, configRoot) ? target.substring(configRoot == '/' ? 1 : configRoot.length + 1) : target;

  static String? _current(String target) {
    final file = File(target);
    if (!file.existsSync()) return null;
    return utf8.decode(file.readAsBytesSync(), allowMalformed: true);
  }

  /// The plan of writing [content] to [rawPath] (diff against the current content); never writes anything.
  RoomWritePlan prepare(String rawPath, String content) {
    final target = resolveTarget(rawPath);
    final old = _current(target);
    return RoomWritePlan(
      path: target,
      isNewFile: old == null,
      unchanged: old == content,
      diff: _redact(unifiedDiff(old, content, _displayPath(target))),
      byteCount: utf8.encode(content).length,
    );
  }

  /// Writes [content] byte-exact to [rawPath] atomically (temp file plus rename) after re-checking the path; returns the redacted diff.
  Future<RoomWriteResult> write(String rawPath, String content) async {
    final target = resolveTarget(rawPath);
    final old = _current(target);
    final diff = _redact(unifiedDiff(old, content, _displayPath(target)));
    final idx = target.lastIndexOf('/');
    final parent = idx <= 0 ? '/' : target.substring(0, idx);
    final base = target.substring(idx + 1);
    await Directory(parent).create(recursive: true);
    final tmp = File('$parent/.$base.gantry-tmp-${DateTime.now().microsecondsSinceEpoch}');
    try {
      await tmp.writeAsString(content, flush: true);
      await tmp.rename(target);
    } catch (_) {
      try {
        if (tmp.existsSync()) tmp.deleteSync();
      } catch (_) {
        // Best effort cleanup.
      }
      rethrow;
    }
    return RoomWriteResult(path: target, byteCount: utf8.encode(content).length, diff: diff, isNewFile: old == null);
  }
}

List<String> _lines(String text) {
  if (text.isEmpty) return <String>[];
  final lines = text.split('\n');
  if (lines.isNotEmpty && lines.last.isEmpty) lines.removeLast();
  return lines;
}

/// A unified diff of [oldText] (null = new file) to [newText] for [path] with [context] lines; empty when equal.
String unifiedDiff(String? oldText, String newText, String path, {int context = 3}) {
  final b = _lines(newText);
  if (oldText == null) {
    final sb = StringBuffer()
      ..writeln('--- /dev/null')
      ..writeln('+++ b/$path')
      ..writeln('@@ -0,0 +${b.isEmpty ? 0 : 1},${b.length} @@');
    for (final l in b) {
      sb.writeln('+$l');
    }
    return sb.toString();
  }
  if (oldText == newText) return '';
  final a = _lines(oldText);

  var prefix = 0;
  while (prefix < a.length && prefix < b.length && a[prefix] == b[prefix]) {
    prefix++;
  }
  var suffix = 0;
  while (suffix < a.length - prefix && suffix < b.length - prefix && a[a.length - 1 - suffix] == b[b.length - 1 - suffix]) {
    suffix++;
  }
  final ops = <(String, String)>[for (var i = 0; i < prefix; i++) (' ', a[i])];
  final ma = a.sublist(prefix, a.length - suffix);
  final mb = b.sublist(prefix, b.length - suffix);
  if (ma.length * mb.length > 4000000) {
    for (final l in ma) {
      ops.add(('-', l));
    }
    for (final l in mb) {
      ops.add(('+', l));
    }
  } else {
    final n = ma.length;
    final m = mb.length;
    final dp = List.generate(n + 1, (_) => List<int>.filled(m + 1, 0));
    for (var i = n - 1; i >= 0; i--) {
      for (var j = m - 1; j >= 0; j--) {
        dp[i][j] = ma[i] == mb[j] ? dp[i + 1][j + 1] + 1 : (dp[i + 1][j] >= dp[i][j + 1] ? dp[i + 1][j] : dp[i][j + 1]);
      }
    }
    var i = 0;
    var j = 0;
    while (i < n && j < m) {
      if (ma[i] == mb[j]) {
        ops.add((' ', ma[i]));
        i++;
        j++;
      } else if (dp[i + 1][j] >= dp[i][j + 1]) {
        ops.add(('-', ma[i]));
        i++;
      } else {
        ops.add(('+', mb[j]));
        j++;
      }
    }
    while (i < n) {
      ops.add(('-', ma[i++]));
    }
    while (j < m) {
      ops.add(('+', mb[j++]));
    }
  }
  for (var i = a.length - suffix; i < a.length; i++) {
    ops.add((' ', a[i]));
  }

  final changes = [for (var i = 0; i < ops.length; i++) if (ops[i].$1 != ' ') i];
  final header = '--- a/$path\n+++ b/$path\n';
  if (changes.isEmpty) return '$header\\ only the newline at the end of the file changed\n';

  final oldPos = List<int>.filled(ops.length + 1, 0);
  final newPos = List<int>.filled(ops.length + 1, 0);
  for (var i = 0; i < ops.length; i++) {
    oldPos[i + 1] = oldPos[i] + (ops[i].$1 == '+' ? 0 : 1);
    newPos[i + 1] = newPos[i] + (ops[i].$1 == '-' ? 0 : 1);
  }
  int lo(int x) => x < 0 ? 0 : x;
  int hi(int x) => x > ops.length ? ops.length : x;
  final hunks = <(int, int)>[];
  var start = lo(changes.first - context);
  var end = hi(changes.first + 1 + context);
  for (final idx in changes.skip(1)) {
    if (idx - context <= end) {
      end = hi(idx + 1 + context);
    } else {
      hunks.add((start, end));
      start = lo(idx - context);
      end = hi(idx + 1 + context);
    }
  }
  hunks.add((start, end));

  final sb = StringBuffer(header);
  for (final h in hunks) {
    final oldLen = oldPos[h.$2] - oldPos[h.$1];
    final newLen = newPos[h.$2] - newPos[h.$1];
    final oldStart = oldLen == 0 ? oldPos[h.$1] : oldPos[h.$1] + 1;
    final newStart = newLen == 0 ? newPos[h.$1] : newPos[h.$1] + 1;
    sb.writeln('@@ -$oldStart,$oldLen +$newStart,$newLen @@');
    for (var i = h.$1; i < h.$2; i++) {
      sb.writeln('${ops[i].$1}${ops[i].$2}');
    }
  }
  return sb.toString();
}
