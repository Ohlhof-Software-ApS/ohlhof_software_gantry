import 'dart:io';
import 'dart:math';

import 'context_assembler.dart';
import 'path_roots.dart';
import 'room_store.dart';
import 'room_tools.dart';

/// Maximum number of lines `open` returns for a line reference.
const int kOpenMaxLines = 200;

/// Default output cap of the recall tools when no configured `toolResultChars` is passed.
const int kToolOutputCap = kRoomToolOutputCap;

/// The result of a recall or open call.
class RecallResult {
  /// Creates a result.
  const RecallResult({required this.ok, required this.label, this.text = '', this.error = ''});

  /// A failed result with [error].
  const RecallResult.failure(this.label, this.error) : ok = false, text = '';

  /// True when the content was found.
  final bool ok;

  /// The provenance label of the content.
  final String label;

  /// The (capped) content.
  final String text;

  /// Why the call failed (empty when ok).
  final String error;

  /// The label plus the text, or the label plus the error.
  String render() => ok ? '$label\n$text' : '$label\nerror: $error';
}

/// A parsed artefact reference: path plus optional line window.
typedef ArtefactRefParts = ({String path, int? from, int? to});

/// Parses `path`, `path:line` or `path:from-to` (an `[artefact ...]` wrapper is stripped); null when empty.
ArtefactRefParts? parseArtefactRef(String raw) {
  var ref = raw.trim();
  if (ref.startsWith('[artefact ') && ref.endsWith(']')) ref = ref.substring(10, ref.length - 1).trim();
  if (ref.isEmpty) return null;
  final m = RegExp(r'^(.*?):(\d+)(?:-(\d+))?$').firstMatch(ref);
  if (m == null) return (path: ref, from: null, to: null);
  final path = m.group(1)!.trim();
  if (path.isEmpty) return null;
  return (path: path, from: int.parse(m.group(2)!), to: m.group(3) == null ? null : int.parse(m.group(3)!));
}

/// The lead's memory sharpening tools: recall a verbatim turn, open bounded file content inside the roots.
class RecallTools {
  /// Creates the tools; [maxChars] is the configured `toolResultChars` when wired by the server.
  RecallTools(this.store, this.roots, {this.maxChars = kToolOutputCap});

  /// The room store.
  final RoomStore store;

  /// The roots every opened path must resolve inside.
  final PathRoots roots;

  /// Output cap in characters (head plus tail with a removed-characters marker).
  final int maxChars;

  /// The verbatim turn [turnId] with a role/voice/model/created header; never throws.
  Future<RecallResult> recall(int turnId) async {
    try {
      final t = await store.turn(turnId);
      if (t == null) return RecallResult.failure(verbatimLabel(turnId), 'unknown turn $turnId');
      final header = '${t.role}/${t.voice}/${t.model}/${t.created.toUtc().toIso8601String()}';
      return RecallResult(
        ok: true,
        label: verbatimLabel(t.id),
        text: capToolResult('$header\n${t.content}', maxChars: maxChars),
      );
    } catch (error) {
      return RecallResult.failure(verbatimLabel(turnId), 'recall failed: $error');
    }
  }

  /// Bounded content of [artefactRef] (`path`, `path:line`, `path:from-to`) inside the roots; never throws.
  Future<RecallResult> open(String artefactRef) async {
    final ref = parseArtefactRef(artefactRef);
    if (ref == null) return RecallResult.failure('[artefact $artefactRef]', 'invalid artefact reference');
    final fallbackLabel = artefactLabel(ref.path, ref.from ?? 1);
    if (roots.roots.isEmpty) return RecallResult.failure(fallbackLabel, 'denied: outside roots (no roots configured)');
    final absolute = ref.path.startsWith('/') ? ref.path : '${roots.roots.first}/${ref.path}';
    String resolved;
    try {
      resolved = roots.resolve(absolute);
    } on RoomToolDenied catch (e) {
      return RecallResult.failure(fallbackLabel, 'denied: outside roots (${e.reason})');
    }
    final file = File(resolved);
    if (!file.existsSync()) return RecallResult.failure(fallbackLabel, 'not found: ${ref.path}');
    List<String> lines;
    try {
      lines = file.readAsLinesSync();
    } on FileSystemException catch (e) {
      return RecallResult.failure(fallbackLabel, 'not readable: ${e.message}');
    } on FormatException {
      return RecallResult.failure(fallbackLabel, 'not a text file: ${ref.path}');
    }
    var first = 1;
    var selected = lines;
    final from = ref.from;
    if (from != null) {
      first = max(1, from);
      if (first > lines.length) {
        return RecallResult.failure(fallbackLabel, 'line $first is beyond the end (${lines.length} lines)');
      }
      var last = ref.to ?? (first + kOpenMaxLines - 1);
      last = min(last, first + kOpenMaxLines - 1);
      last = min(last, lines.length);
      if (last < first) last = first;
      selected = lines.sublist(first - 1, last);
    }
    return RecallResult(
      ok: true,
      label: artefactLabel(resolved, first),
      text: capToolResult(selected.join('\n'), maxChars: maxChars),
    );
  }
}
