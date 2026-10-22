import 'dart:io';

import 'context_assembler.dart';
import 'path_roots.dart';
import 'voice_config.dart';

/// The visible marker that ends a doc cut by the docs token budget.
const String kDocTruncationMarker = '[... truncated: docs token budget reached]';

/// The reason of a doc entry that does not resolve to a file inside the roots.
const String kDocNotFoundReason = 'not found or outside the read roots';

/// Max chars of the error message kept in an unreadable doc reason.
const int kDocErrorMessageChars = 200;

/// The provenance label of a doc, e.g. `[doc room/x.md]`.
String docLabel(String path) => '[doc $path]';

/// The label of a configured doc that is missing or unreadable, e.g. `[doc missing: room/x.md]`.
String docMissingLabel(String path) => '[doc missing: $path]';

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

/// A configured voice doc that is missing or unreadable, with the reason.
class RoomDocError {
  /// Creates the error.
  const RoomDocError({required this.path, required this.reason});

  /// The entry as configured in voices.yaml.
  final String path;

  /// Why the doc could not be loaded.
  final String reason;

  /// The error as a context item of kind doc rendered `[doc missing: path]` plus the reason.
  ContextItem toContextItem() => ContextItem(label: docMissingLabel(path), text: reason, kind: ContextKind.doc);

  /// JSON representation.
  Map<String, Object?> toJson() => {'path': path, 'reason': reason};
}

/// The outcome of loading the docs of a voice: the loaded docs plus one error per missing or unreadable entry.
class RoomDocsLoad {
  /// Creates the result.
  const RoomDocsLoad({this.docs = const [], this.errors = const []});

  /// The loaded docs in configured order.
  final List<RoomDoc> docs;

  /// The missing or unreadable entries in configured order.
  final List<RoomDocError> errors;

  /// The doc items in order, then one `[doc missing: path]` item per error.
  List<ContextItem> get contextItems => [
    for (final d in docs) d.toContextItem(),
    for (final e in errors) e.toContextItem(),
  ];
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

String _errorMessage(Object e) {
  String msg;
  if (e is FileSystemException) {
    final os = e.osError?.message ?? '';
    msg = os.isEmpty ? e.message : '${e.message}: $os';
  } else if (e is FormatException) {
    msg = e.message;
  } else {
    msg = '$e';
  }
  msg = msg.replaceAll(RegExp(r'\s+'), ' ').trim();
  return msg.length <= kDocErrorMessageChars ? msg : msg.substring(0, kDocErrorMessageChars);
}

/// Loads [entries] in order within a total budget of [budgetTokens] (chars / 4) and reports every missing or unreadable entry as an error; a doc dropped by the budget is no error, never throws.
RoomDocsLoad loadRoomDocsChecked(
  List<String> entries, {
  required String configRoot,
  required PathRoots roots,
  int budgetTokens = kDefaultDocsBudgetTokens,
}) {
  final out = <RoomDoc>[];
  final errors = <RoomDocError>[];
  var remaining = budgetTokens < 0 ? 0 : budgetTokens * 4;
  for (final entry in entries) {
    final path = entry.trim();
    final resolved = resolveDocPath(entry, configRoot: configRoot, roots: roots);
    if (resolved == null) {
      errors.add(RoomDocError(path: path, reason: kDocNotFoundReason));
      continue;
    }
    String text;
    try {
      text = File(resolved).readAsStringSync();
    } catch (e) {
      errors.add(RoomDocError(path: path, reason: 'unreadable: ${_errorMessage(e)}'));
      continue;
    }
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
  return RoomDocsLoad(docs: out, errors: errors);
}

/// Loads [entries] in order within a total budget of [budgetTokens] (chars / 4); unresolvable or unreadable docs are skipped, never throws.
List<RoomDoc> loadRoomDocs(
  List<String> entries, {
  required String configRoot,
  required PathRoots roots,
  int budgetTokens = kDefaultDocsBudgetTokens,
}) => loadRoomDocsChecked(entries, configRoot: configRoot, roots: roots, budgetTokens: budgetTokens).docs;

/// The missing or unreadable entries of [entries] (resolved and read without a budget); never throws.
List<RoomDocError> checkRoomDocs(List<String> entries, {required String configRoot, required PathRoots roots}) {
  final errors = <RoomDocError>[];
  for (final entry in entries) {
    final path = entry.trim();
    final resolved = resolveDocPath(entry, configRoot: configRoot, roots: roots);
    if (resolved == null) {
      errors.add(RoomDocError(path: path, reason: kDocNotFoundReason));
      continue;
    }
    try {
      File(resolved).readAsStringSync();
    } catch (e) {
      errors.add(RoomDocError(path: path, reason: 'unreadable: ${_errorMessage(e)}'));
    }
  }
  return errors;
}
