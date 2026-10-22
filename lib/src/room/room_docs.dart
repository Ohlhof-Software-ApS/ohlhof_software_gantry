import 'dart:io';

import 'context_assembler.dart';
import 'path_roots.dart';
import 'voice_config.dart';

/// The visible marker that ends a doc cut by the docs token budget.
const String kDocTruncationMarker = '[... truncated: docs token budget reached]';

/// The provenance label of a doc, e.g. `[doc room/x.md]`.
String docLabel(String path) => '[doc $path]';

/// One loaded voice doc with its configured path, resolved path, text and truncation flag.
class RoomDoc {
  /// Creates a doc.
  const RoomDoc({required this.path, required this.resolvedPath, required this.text, this.truncated = false});

  /// The entry as configured in voices.yaml.
  final String path;

  /// The absolute file the entry resolved to.
  final String resolvedPath;

  /// The (possibly truncated) text.
  final String text;

  /// True when the docs budget cut this doc.
  final bool truncated;

  /// The provenance label of the doc.
  String get label => docLabel(path);

  /// The doc as a context item of kind doc.
  ContextItem toContextItem() => ContextItem(label: label, text: text, kind: ContextKind.doc);
}

/// The file a doc [entry] resolves to: config-root-relative first, else inside [roots]; null when missing or refused, never throws.
String? resolveDocPath(String entry, {required String configRoot, required PathRoots roots}) {
  final e = entry.trim();
  if (e.isEmpty || e.contains('\u0000')) return null;
  if (e.replaceAll('\\', '/').split('/').any((s) => s.trim() == '..')) return null;
  try {
    if (!e.startsWith('/') && !e.startsWith('~')) {
      final local = '$configRoot/$e';
      if (FileSystemEntity.isFileSync(local)) return local;
    }
    final resolved = roots.resolve(e);
    return FileSystemEntity.isFileSync(resolved) ? resolved : null;
  } on RoomToolDenied {
    return null;
  } catch (_) {
    return null;
  }
}

/// Loads [entries] in order within a total budget of [budgetTokens] (chars / 4); unresolvable or unreadable docs are skipped, never throws.
List<RoomDoc> loadRoomDocs(
  List<String> entries, {
  required String configRoot,
  required PathRoots roots,
  int budgetTokens = kDefaultDocsBudgetTokens,
}) {
  final out = <RoomDoc>[];
  var remaining = budgetTokens < 0 ? 0 : budgetTokens * 4;
  for (final entry in entries) {
    final resolved = resolveDocPath(entry, configRoot: configRoot, roots: roots);
    if (resolved == null) continue;
    String text;
    try {
      text = File(resolved).readAsStringSync();
    } catch (_) {
      continue;
    }
    final path = entry.trim();
    if (remaining <= 0) {
      out.add(RoomDoc(path: path, resolvedPath: resolved, text: kDocTruncationMarker, truncated: true));
      continue;
    }
    if (text.length <= remaining) {
      remaining -= text.length;
      out.add(RoomDoc(path: path, resolvedPath: resolved, text: text));
      continue;
    }
    final cut = text.substring(0, remaining);
    remaining = 0;
    out.add(RoomDoc(path: path, resolvedPath: resolved, text: '$cut\n$kDocTruncationMarker', truncated: true));
  }
  return out;
}
