import '../config/workspace_config.dart';
import '../context/surface_map.dart' show normalizeRelPath;
import '../engine/step_context.dart';
import '../events/run_event.dart';

/// A finding produced by the gate step (seam check, red-first).
class GateFinding {
  /// Creates a finding.
  const GateFinding({required this.source, required this.severity, required this.text, this.paths = const []});

  /// seam_check | red_first.
  final String source;

  /// blocker | major | minor.
  final String severity;

  /// What is wrong.
  final String text;

  /// Project-prefixed paths involved.
  final List<String> paths;

  /// JSON representation.
  Map<String, Object?> toJson() => {'source': source, 'severity': severity, 'text': text, 'paths': paths};
}

/// Appends [finding] to the blackboard `findings` list (deduplicated by
/// source and text, so a resumed step does not repeat it) and emits a
/// finding event.
void recordFinding(StepContext ctx, GateFinding finding) {
  final raw = ctx.blackboard['findings'];
  final list = <Object?>[if (raw is List) ...raw];
  final duplicate = list.any((f) => f is Map && f['source'] == finding.source && f['text'] == finding.text);
  if (duplicate) return;
  final json = <String, Object?>{'id': 'f${list.length + 1}', ...finding.toJson()};
  list.add(json);
  ctx.blackboard['findings'] = list;
  ctx.emit(RunEventType.finding, {'message': finding.text, ...json});
}

/// Seams are groups of files across projects that must change together.
abstract final class SeamCheck {
  /// One major finding per seam where at least one path changed and a
  /// partner did not; [changedPaths] are project-prefixed.
  static List<GateFinding> check(WorkspaceConfig workspace, Set<String> changedPaths) {
    final changed = changedPaths.map(normalizeRelPath).toSet();
    final out = <GateFinding>[];
    for (final seam in workspace.seams) {
      final paths = seam.paths.map(normalizeRelPath).where((p) => p.isNotEmpty).toList();
      final touched = [
        for (final p in paths)
          if (changed.contains(p)) p,
      ];
      final untouched = [
        for (final p in paths)
          if (!changed.contains(p)) p,
      ];
      if (touched.isEmpty || untouched.isEmpty) continue;
      out.add(GateFinding(
        source: 'seam_check',
        severity: 'major',
        text:
            'Seam changed on one side only (${seam.keyPath}): ${touched.join(', ')} changed, '
            '${untouched.join(', ')} did not - check that the partner still matches.',
        paths: paths,
      ));
    }
    return out;
  }
}
