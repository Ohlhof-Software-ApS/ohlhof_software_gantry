import 'dart:io';

import 'package:ohlhof_software_ai_core/workspace.dart' show ScopedPathGuard;

import '../config/stack_profile.dart';
import '../config/workspace_config.dart';
import '../engine/step_context.dart';
import '../events/run_event.dart';
import 'workspace_sandbox.dart';

String _str(Object? v) => v == null || v is Map || v is List ? '' : '$v';

/// One file of a model output: a project-prefixed path plus the whole content.
class GeneratedFile {
  /// Creates a generated file.
  const GeneratedFile({required this.fileName, required this.code});

  /// `<project>/<project-relative path>` as the model wrote it.
  final String fileName;

  /// The complete file content.
  final String code;

  /// Physical line count of [code].
  int get lineCount => code.isEmpty ? 0 : code.split('\n').length;

  /// Parses the `files` array of a model output; entries without a name are dropped.
  static List<GeneratedFile> parseList(Object? raw) {
    if (raw is! List) return const <GeneratedFile>[];
    final out = <GeneratedFile>[];
    for (final item in raw) {
      if (item is! Map) continue;
      final name = _str(item['fileName'] ?? item['path']).trim();
      if (name.isEmpty) continue;
      out.add(GeneratedFile(fileName: name, code: _str(item['code'] ?? item['content'])));
    }
    return out;
  }
}

/// A file the applier wrote.
class AppliedFile {
  /// Creates the record.
  const AppliedFile({required this.path, required this.created, required this.lines});

  /// Project-prefixed normalized path.
  final String path;

  /// True when the file did not exist before.
  final bool created;

  /// Line count of the written content.
  final int lines;

  /// JSON representation.
  Map<String, Object?> toJson() => {'path': path, 'created': created, 'lines': lines};
}

/// A file the applier refused (never fatal).
class SkippedFile {
  /// Creates the record.
  const SkippedFile({required this.path, required this.reason});

  /// The path as the model wrote it.
  final String path;

  /// Why it was not written.
  final String reason;

  /// JSON representation.
  Map<String, Object?> toJson() => {'path': path, 'reason': reason};
}

/// What one apply pass wrote and skipped.
class ApplyReport {
  /// Creates a report.
  const ApplyReport({this.applied = const [], this.skipped = const []});

  /// Written files.
  final List<AppliedFile> applied;

  /// Refused files.
  final List<SkippedFile> skipped;

  /// True when at least one file was written.
  bool get wroteAnything => applied.isNotEmpty;

  /// Projects that received at least one file.
  Set<String> get touchedProjects => {for (final a in applied) a.path.split('/').first};

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'applied': [for (final a in applied) a.toJson()],
    'skipped': [for (final s in skipped) s.toJson()],
  };
}

/// The only path from model output to disk: `<project>/<rel>` file names
/// are resolved to the project's worktree and written through a core
/// ScopedPathGuard (write scopes, manual files and the stack manifest
/// read-only, stack write extensions). Skips are reported, never fatal.
class Applier {
  /// Creates an applier; [projectRootOf] maps a project to its worktree.
  Applier({required this.workspace, required this.stacks, required this.projectRootOf});

  /// An applier over the worktrees of a prepared [sandbox].
  factory Applier.forSandbox(
    WorkspaceConfig workspace,
    WorkspaceSandbox sandbox,
    Map<String, StackProfile> stacks,
  ) => Applier(workspace: workspace, stacks: stacks, projectRootOf: sandbox.projectRoot);

  /// The workspace (projects, scopes, manual files).
  final WorkspaceConfig workspace;

  /// Stack id -> profile (write extensions, manifest).
  final Map<String, StackProfile> stacks;

  /// Project name -> absolute worktree root.
  final String Function(String project) projectRootOf;

  final Map<String, ScopedPathGuard> _guards = {};

  /// The guard of [project], or null when its stack is unknown.
  ScopedPathGuard? guardFor(ProjectSpec project) {
    final stack = stacks[project.stack];
    if (stack == null) return null;
    return _guards.putIfAbsent(
      project.name,
      () => ScopedPathGuard(
        root: projectRootOf(project.name),
        writeScopes: project.writeScopes,
        readOnlyFileNames: {...workspace.manualFiles, stack.manifest},
        allowedExtensions: stack.writeExtensions.toSet(),
      ),
    );
  }

  /// Writes every allowed file of [files]; with [ctx] a files_applied event
  /// (plus [eventData]) is emitted.
  Future<ApplyReport> apply(
    List<GeneratedFile> files, {
    StepContext? ctx,
    Map<String, Object?> eventData = const <String, Object?>{},
  }) async {
    final applied = <AppliedFile>[];
    final skipped = <SkippedFile>[];
    void skip(String path, String reason) => skipped.add(SkippedFile(path: path, reason: reason));
    final known = (workspace.projectNames.toList()..sort()).join(', ');

    for (final f in files) {
      var raw = f.fileName.replaceAll('\\', '/').trim();
      while (raw.startsWith('./')) {
        raw = raw.substring(2);
      }
      if (raw.isEmpty) {
        skip(f.fileName, 'empty file name');
        continue;
      }
      if (raw.startsWith('/')) {
        skip(f.fileName, 'absolute paths are never written - use "<project>/<path inside the project>"');
        continue;
      }
      final idx = raw.indexOf('/');
      final projectName = idx <= 0 ? raw : raw.substring(0, idx);
      final project = workspace.project(projectName);
      if (project == null || idx <= 0) {
        skip(f.fileName, 'unknown project "$projectName" - paths start with a project folder (projects: $known)');
        continue;
      }
      final guard = guardFor(project);
      if (guard == null) {
        skip(f.fileName, 'unknown stack "${project.stack}" of project ${project.name}');
        continue;
      }
      final decision = guard.inspect(raw.substring(idx + 1));
      if (!decision.isAllowed) {
        skip(f.fileName, decision.reason);
        continue;
      }
      final rel = decision.normalizedRelativePath;
      final created = !File('${guard.root}/$rel').existsSync();
      try {
        await guard.write(rel, f.code);
        applied.add(AppliedFile(path: '${project.name}/$rel', created: created, lines: f.lineCount));
      } catch (error) {
        skip(f.fileName, 'write failed: $error');
      }
    }

    final report = ApplyReport(applied: List.unmodifiable(applied), skipped: List.unmodifiable(skipped));
    ctx?.emit(RunEventType.filesApplied, {
      ...eventData,
      'message': '${applied.length} file(s) written, ${skipped.length} skipped',
      'applied': [for (final a in applied) a.toJson()],
      'skipped': [for (final s in skipped) s.toJson()],
    });
    return report;
  }
}
