import 'dart:io';

/// Thrown when a room tool request is refused (path outside the roots, command not allowlisted, ...).
class RoomToolDenied implements Exception {
  /// Creates the denial with its [reason].
  const RoomToolDenied(this.reason);

  /// Human/AI-readable reason of the denial.
  final String reason;

  @override
  String toString() => 'denied: $reason';
}

/// Read-side root containment: resolves paths lexically and through symlinks and accepts only paths inside the configured roots.
class PathRoots {
  /// Creates the containment over [roots]; each root is made absolute, normalized and symlink-resolved when it exists.
  PathRoots(List<String> roots) : roots = List.unmodifiable(_prepare(roots));

  /// The absolute, normalized, symlink-resolved roots (no trailing slash).
  final List<String> roots;

  static List<String> _prepare(List<String> raw) {
    final out = <String>[];
    for (final r in raw) {
      final t = r.trim();
      if (t.isEmpty) continue;
      var p = normalize(Directory(t).absolute.path);
      if (FileSystemEntity.typeSync(p) != FileSystemEntityType.notFound) {
        try {
          p = normalize(File(p).resolveSymbolicLinksSync());
        } on FileSystemException {
          // Keep the lexical form.
        }
      }
      if (!out.contains(p)) out.add(p);
    }
    return out;
  }

  /// The lexical normalization of [absolutePath]: `.` and empty segments dropped, `..` pops a segment.
  static String normalize(String absolutePath) {
    final out = <String>[];
    for (final s in absolutePath.split('/')) {
      if (s.isEmpty || s == '.') continue;
      if (s == '..') {
        if (out.isNotEmpty) out.removeLast();
        continue;
      }
      out.add(s);
    }
    return '/${out.join('/')}';
  }

  /// The absolute, symlink-resolved form of [rawPath]; throws [RoomToolDenied] when it is unsafe or outside the roots.
  String resolve(String rawPath) {
    final raw = rawPath.trim();
    if (raw.isEmpty) throw const RoomToolDenied('empty path');
    if (raw.contains('\u0000')) throw const RoomToolDenied('path contains a NUL character');
    if (raw.startsWith('~')) {
      throw const RoomToolDenied('paths starting with ~ are not allowed; use an absolute path inside the roots');
    }
    if (roots.isEmpty) throw const RoomToolDenied('no roots configured');
    final absolute = raw.startsWith('/') ? raw : '${roots.first}/$raw';
    final resolved = _resolveLinks(normalize(absolute));
    final ordered = List<String>.of(roots)..sort((a, b) => b.length.compareTo(a.length));
    String? root;
    for (final r in ordered) {
      if (resolved == r || resolved.startsWith(r == '/' ? '/' : '$r/')) {
        root = r;
        break;
      }
    }
    if (root == null) throw RoomToolDenied('path outside the configured roots: $raw');
    final rest = resolved.length > root.length ? resolved.substring(root.length) : '';
    if (rest.split('/').any((s) => s.startsWith('.'))) {
      throw RoomToolDenied('dot-named files and folders are not readable: $raw');
    }
    return resolved;
  }

  /// True when [rawPath] resolves inside the roots.
  bool contains(String rawPath) {
    try {
      resolve(rawPath);
      return true;
    } on RoomToolDenied {
      return false;
    }
  }

  static String _resolveLinks(String path) {
    final tail = <String>[];
    var current = path;
    while (true) {
      if (FileSystemEntity.typeSync(current) != FileSystemEntityType.notFound) {
        String real;
        try {
          real = normalize(File(current).resolveSymbolicLinksSync());
        } on FileSystemException catch (e) {
          throw RoomToolDenied('cannot resolve path: ${e.message}');
        }
        return tail.isEmpty ? real : normalize('$real/${tail.reversed.join('/')}');
      }
      if (FileSystemEntity.typeSync(current, followLinks: false) == FileSystemEntityType.link) {
        throw const RoomToolDenied('dangling symbolic link');
      }
      if (current == '/') return path;
      final idx = current.lastIndexOf('/');
      tail.add(current.substring(idx + 1));
      current = idx <= 0 ? '/' : current.substring(0, idx);
    }
  }
}
