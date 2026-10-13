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

/// What one apply pass wrote, deleted and skipped.
class ApplyReport {
  /// Creates a report.
  const ApplyReport({
    this.applied = const [],
    this.skipped = const [],
    this.deleted = const [],
    this.missingDeletes = const [],
  });

  /// Written files.
  final List<AppliedFile> applied;

  /// Refused files (writes and deletions).
  final List<SkippedFile> skipped;

  /// Project-prefixed paths of the files that were deleted.
  final List<String> deleted;

  /// Project-prefixed paths requested for deletion that did not exist (a warning).
  final List<String> missingDeletes;

  /// True when at least one file was written.
  bool get wroteAnything => applied.isNotEmpty;

  /// True when at least one file was written or deleted.
  bool get changedAnything => applied.isNotEmpty || deleted.isNotEmpty;

  /// Projects that received at least one written or deleted file.
  Set<String> get touchedProjects => {
    for (final a in applied) a.path.split('/').first,
    for (final d in deleted) d.split('/').first,
  };

  /// Project to project-relative paths written or deleted (the paths a commit stages).
  Map<String, List<String>> get pathsByProject {
    final out = <String, List<String>>{};
    for (final p in [for (final a in applied) a.path, ...deleted]) {
      final i = p.indexOf('/');
      if (i <= 0) continue;
      final list = out.putIfAbsent(p.substring(0, i), () => <String>[]);
      final rel = p.substring(i + 1);
      if (!list.contains(rel)) list.add(rel);
    }
    return out;
  }

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'applied': [for (final a in applied) a.toJson()],
    'skipped': [for (final s in skipped) s.toJson()],
    'deleted': deleted,
    'missingDeletes': missingDeletes,
  };
}

class _Target {
  const _Target(this.project, this.guard, this.rel);

  final ProjectSpec project;
  final ScopedPathGuard guard;
  final String rel;

  String get path => '${project.name}/$rel';
}

/// The only path from model output to disk: `<project>/<rel>` file names
/// are resolved to the project's worktree and written (or deleted) through a
/// core ScopedPathGuard (write scopes, manual files and the stack manifest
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

  (_Target?, String) _resolve(String fileName) {
    final known = (workspace.projectNames.toList()..sort()).join(', ');
    var raw = fileName.replaceAll('\\', '/').trim();
    while (raw.startsWith('./')) {
      raw = raw.substring(2);
    }
    if (raw.isEmpty) return (null, 'empty file name');
    if (raw.startsWith('/')) {
      return (null, 'absolute paths are never written - use "<project>/<path inside the project>"');
    }
    final idx = raw.indexOf('/');
    final projectName = idx <= 0 ? raw : raw.substring(0, idx);
    final project = workspace.project(projectName);
    if (project == null || idx <= 0) {
      return (null, 'unknown project "$projectName" - paths start with a project folder (projects: $known)');
    }
    final guard = guardFor(project);
    if (guard == null) return (null, 'unknown stack "${project.stack}" of project ${project.name}');
    final decision = guard.inspect(raw.substring(idx + 1));
    if (!decision.isAllowed) return (null, decision.reason);
    return (_Target(project, guard, decision.normalizedRelativePath), '');
  }

  /// Writes every allowed file of [files], then deletes every allowed path of
  /// [deleteFiles] (same guard checks; a missing file is a warning); with
  /// [ctx] a files_applied event (plus [eventData]) is emitted.
  Future<ApplyReport> apply(
    List<GeneratedFile> files, {
    List<String> deleteFiles = const <String>[],
    StepContext? ctx,
    Map<String, Object?> eventData = const <String, Object?>{},
  }) async {
    final applied = <AppliedFile>[];
    final skipped = <SkippedFile>[];
    final deleted = <String>[];
    final missing = <String>[];
    void skip(String path, String reason) => skipped.add(SkippedFile(path: path, reason: reason));

    for (final f in files) {
      final (target, reason) = _resolve(f.fileName);
      if (target == null) {
        skip(f.fileName, reason);
        continue;
      }
      final created = !File('${target.guard.root}/${target.rel}').existsSync();
      try {
        await target.guard.write(target.rel, f.code);
        applied.add(AppliedFile(path: target.path, created: created, lines: f.lineCount));
      } catch (error) {
        skip(f.fileName, 'write failed: $error');
      }
    }

    final written = {for (final a in applied) a.path};
    final seen = <String>{};
    for (final raw in deleteFiles) {
      final (target, reason) = _resolve(raw);
      if (target == null) {
        skip(raw, 'delete refused: $reason');
        continue;
      }
      final path = target.path;
      if (!seen.add(path)) continue;
      if (written.contains(path)) {
        skip(raw, 'delete refused: the same output also writes this file');
        continue;
      }
      final abs = '${target.guard.root}/${target.rel}';
      final type = FileSystemEntity.typeSync(abs, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        missing.add(path);
        continue;
      }
      if (type != FileSystemEntityType.file) {
        skip(raw, 'delete refused: not a regular file');
        continue;
      }
      try {
        File(abs).deleteSync();
        deleted.add(path);
      } catch (error) {
        skip(raw, 'delete failed: $error');
      }
    }

    final report = ApplyReport(
      applied: List.unmodifiable(applied),
      skipped: List.unmodifiable(skipped),
      deleted: List.unmodifiable(deleted),
      missingDeletes: List.unmodifiable(missing),
    );
    if (ctx != null) {
      for (final m in missing) {
        ctx.emit(RunEventType.warning, {
          ...eventData,
          'message': 'deletion of $m requested, but the file does not exist',
          'path': m,
        });
      }
      ctx.emit(RunEventType.filesApplied, {
        ...eventData,
        'message':
            '${applied.length} file(s) written, ${deleted.length} deleted, ${skipped.length} skipped'
            '${missing.isEmpty ? '' : ', ${missing.length} deletion(s) of missing files'}',
        'applied': [for (final a in applied) a.toJson()],
        'skipped': [for (final s in skipped) s.toJson()],
        'deleted': deleted,
        'missingDeletes': missing,
      });
    }
    return report;
  }
}
