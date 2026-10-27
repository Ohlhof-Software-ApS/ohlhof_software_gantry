import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart' show ChangedFile;
import 'package:gantry_platform_kernel/gantry_platform_kernel.dart';

import 'gate_runner.dart';
import 'seam_check.dart';

/// The outcome of a red-first check of one project.
class RedFirstResult {
  /// Creates a result.
  const RedFirstResult({
    required this.project,
    required this.files,
    required this.status,
    required this.note,
    this.finding,
  });

  /// Project.
  final String project;

  /// The new test files (project-relative).
  final List<String> files;

  /// evidence | not_evidence | skipped | env.
  final String status;

  /// Explanation.
  final String note;

  /// The finding when the new tests pass without the change.
  final GateFinding? finding;

  /// JSON representation.
  Map<String, Object?> toJson() => {'project': project, 'files': files, 'status': status, 'note': note};
}

/// Red-first: tests ADDED in a run must fail on the base commit, otherwise
/// they are not evidence that the change works.
abstract final class RedFirst {
  /// True for Dart `test/**` or `integration_test/**` `*_test.dart` and TS
  /// `*.test.ts(x)` files.
  static bool isTestFile(String relPath) {
    final p = relPath.replaceAll('\\', '/');
    final dart = (p.startsWith('test/') || p.startsWith('integration_test/')) && p.endsWith('_test.dart');
    return dart || p.endsWith('.test.ts') || p.endsWith('.test.tsx');
  }

  /// The added test files of [changed], sorted.
  static List<String> addedTestFiles(List<ChangedFile> changed) =>
      [for (final c in changed) if (c.status == 'added' && isTestFile(c.path)) c.path]..sort();

  /// Copies [testFiles] into [baselineRoot], runs the [level] gate with the
  /// paths appended, removes the copies again and judges the result.
  static Future<RedFirstResult> check(
    StepContext ctx,
    GateRunner gates, {
    required String project,
    required List<String> testFiles,
    required String projectRoot,
    required String baselineRoot,
    String level = 'unit',
  }) async {
    final files = [...testFiles]..sort();
    final spec = ctx.bundle.workspace.project(project);
    final stack = spec == null ? null : ctx.bundle.stackFor(spec);
    if (files.isEmpty) {
      return RedFirstResult(project: project, files: files, status: 'skipped', note: 'no new test files');
    }
    if (stack == null || !stack.hasGate(level)) {
      return RedFirstResult(
        project: project,
        files: files,
        status: 'skipped',
        note: 'stack ${stack?.stack ?? '(unknown)'} has no $level gate',
      );
    }

    final copied = <File>[];
    final copiedRel = <String>[];
    try {
      for (final rel in files) {
        final src = File('$projectRoot/$rel');
        final dst = File('$baselineRoot/$rel');
        if (!src.existsSync() || dst.existsSync()) continue;
        dst.parent.createSync(recursive: true);
        src.copySync(dst.path);
        copied.add(dst);
        copiedRel.add(rel);
      }
      if (copied.isEmpty) {
        return RedFirstResult(
          project: project,
          files: files,
          status: 'skipped',
          note: 'new test files missing in the worktree or already present on the base commit',
        );
      }
      final run = await gates.execute(project, level, baselineRoot, extraArgs: copiedRel, jobTag: 'redfirst');
      if (run.envReason != null) {
        return RedFirstResult(
          project: project,
          files: copiedRel,
          status: 'env',
          note: 'red-first could not be evaluated: ${run.envReason}',
        );
      }
      if (run.result.passed) {
        final paths = [for (final f in copiedRel) '$project/$f'];
        return RedFirstResult(
          project: project,
          files: copiedRel,
          status: 'not_evidence',
          note: 'the new tests pass on the base commit',
          finding: GateFinding(
            source: 'red_first',
            severity: 'major',
            text: 'new test passes without the change — not evidence (L40): ${paths.join(', ')}',
            paths: paths,
          ),
        );
      }
      return RedFirstResult(
        project: project,
        files: copiedRel,
        status: 'evidence',
        note: 'the new tests fail on the base commit (exit ${run.result.exitCode}) - red first',
      );
    } finally {
      for (final f in copied) {
        try {
          if (f.existsSync()) f.deleteSync();
        } catch (_) {
          // The baseline worktree is disposable; a leftover copy is harmless.
        }
      }
    }
  }
}
