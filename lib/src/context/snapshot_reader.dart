import 'dart:io';

import '../config/config_bundle.dart';
import '../config/stack_profile.dart';
import '../config/workspace_config.dart';
import '../sandbox/workspace_sandbox.dart';
import 'import_resolver.dart';
import 'surface_map.dart';

/// Directory names never walked.
const List<String> kSnapshotExcludedDirs = ['.git', '.dart_tool', 'build', 'node_modules', 'dist', '.fvm'];

/// Project-relative directory never walked (CocoaPods).
const String kSnapshotExcludedPodsDir = 'ios/Pods';

/// Files larger than this are skipped with a note.
const int kSnapshotMaxFileBytes = 300 * 1024;

/// Extensions accepted for listed files (edges, seams, knowledge) besides
/// the stack's write extensions.
const List<String> kListedFileExtensions = ['.yaml', '.json', '.md'];

/// The files read plus notes about everything skipped.
class SnapshotReadResult {
  /// Creates a result.
  const SnapshotReadResult({required this.files, this.notes = const <String>[]});

  /// Files sorted by path.
  final List<SourceFile> files;

  /// Skipped/missing files and why.
  final List<String> notes;
}

/// Reads [SourceFile]s from the run worktrees: every project's write scopes
/// (stack write extensions), the project-root manifest (read-only) and the
/// files listed in workspace edges/seams/knowledge (plus [extraListed]).
/// Deterministic order; large or unreadable files are skipped with a note.
class SnapshotReader {
  /// Creates a reader; [projectRoot] maps a project name to its worktree.
  SnapshotReader({
    required this.workspace,
    required this.stacks,
    required this.projectRoot,
    this.extraListed = const <String>[],
  });

  /// A reader over the prepared worktrees of a run (run knowledge included).
  factory SnapshotReader.forRun(ConfigBundle bundle, WorkspaceSandbox sandbox) => SnapshotReader(
    workspace: bundle.workspace,
    stacks: bundle.stacks,
    projectRoot: sandbox.projectRoot,
    extraListed: [for (final k in bundle.run.knowledge) k.file],
  );

  /// The workspace.
  final WorkspaceConfig workspace;

  /// Stack id -> profile.
  final Map<String, StackProfile> stacks;

  /// Project name -> absolute worktree root.
  final String Function(String project) projectRoot;

  /// Additional project-prefixed files to read (e.g. run knowledge).
  final List<String> extraListed;

  /// Project-prefixed files listed by edges, seams, knowledge and [extraListed].
  List<String> listedFiles() {
    final out = <String>{
      for (final e in workspace.edges) ...e.files,
      for (final s in workspace.seams) ...s.paths,
      ...workspace.knowledge,
      ...extraListed,
    }.map(normalizeRelPath).where((p) => p.contains('/')).toSet().toList()..sort();
    return out;
  }

  /// Reads the whole snapshot.
  SnapshotReadResult read() {
    final byPath = <String, SourceFile>{};
    final notes = <String>[];

    for (final project in workspace.projects) {
      final stack = stacks[project.stack];
      if (stack == null) {
        notes.add('${project.name}: unknown stack "${project.stack}" - project not read');
        continue;
      }
      final root = _trim(projectRoot(project.name));
      if (!Directory(root).existsSync()) {
        notes.add('${project.name}: worktree $root does not exist');
        continue;
      }
      final exts = stack.writeExtensions.toSet();
      for (final scope in project.writeScopes) {
        _walk(project, root, scope, exts, byPath, notes);
      }
      _addFile(project, root, stack.manifest, byPath, notes, forceReadOnly: true, noteMissing: true);
    }

    for (final path in listedFiles()) {
      if (byPath.containsKey(path)) continue;
      final project = workspace.project(firstPathSegment(path));
      if (project == null) {
        notes.add('$path: unknown project');
        continue;
      }
      final stack = stacks[project.stack];
      final allowed = {...?stack?.writeExtensions, ...kListedFileExtensions};
      if (!allowed.contains(_ext(path))) {
        notes.add('$path: extension not readable (allowed: ${(allowed.toList()..sort()).join(', ')})');
        continue;
      }
      final rel = path.substring(project.name.length + 1);
      _addFile(project, _trim(projectRoot(project.name)), rel, byPath, notes, noteMissing: true);
    }

    return SnapshotReadResult(files: _sorted(byPath), notes: List.unmodifiable(notes));
  }

  /// Reads exactly [paths] (project-prefixed); missing files become notes.
  SnapshotReadResult readFiles(List<String> paths) {
    final byPath = <String, SourceFile>{};
    final notes = <String>[];
    for (final raw in paths) {
      final path = normalizeRelPath(raw);
      final project = workspace.project(firstPathSegment(path));
      if (project == null || !path.contains('/')) {
        notes.add('$path: unknown project');
        continue;
      }
      final rel = path.substring(project.name.length + 1);
      final manifest = stacks[project.stack]?.manifest;
      _addFile(
        project,
        _trim(projectRoot(project.name)),
        rel,
        byPath,
        notes,
        forceReadOnly: rel == manifest,
        noteMissing: true,
      );
    }
    return SnapshotReadResult(files: _sorted(byPath), notes: List.unmodifiable(notes));
  }

  /// Dart package name (pubspec `name:`) -> project, for the import resolver.
  Map<String, String> packageMap() {
    final out = <String, String>{};
    for (final project in workspace.projects) {
      final file = File('${_trim(projectRoot(project.name))}/pubspec.yaml');
      if (!file.existsSync()) continue;
      try {
        final name = ImportResolver.pubspecName(file.readAsStringSync());
        if (name != null) out[name] = project.name;
      } catch (_) {
        // Unreadable manifest — the resolver falls back to folder names.
      }
    }
    return out;
  }

  // ---------------------------------------------------------------------
  // Internals
  // ---------------------------------------------------------------------

  void _walk(
    ProjectSpec project,
    String root,
    String scope,
    Set<String> exts,
    Map<String, SourceFile> byPath,
    List<String> notes,
  ) {
    final start = Directory('$root/$scope');
    if (!start.existsSync()) return;
    final queue = <Directory>[start];
    while (queue.isNotEmpty) {
      final dir = queue.removeLast();
      List<FileSystemEntity> entries;
      try {
        entries = dir.listSync(followLinks: false);
      } on FileSystemException catch (error) {
        notes.add('${project.name}/${_rel(root, dir.path)}: cannot list (${error.message})');
        continue;
      }
      for (final entity in entries) {
        final rel = _rel(root, entity.path);
        final name = rel.split('/').last;
        if (entity is Directory) {
          if (_excludedDir(rel, name)) continue;
          queue.add(entity);
          continue;
        }
        if (entity is! File) continue;
        if (!exts.contains(_ext(name))) continue;
        _addFile(project, root, rel, byPath, notes);
      }
    }
  }

  void _addFile(
    ProjectSpec project,
    String root,
    String rel,
    Map<String, SourceFile> byPath,
    List<String> notes, {
    bool forceReadOnly = false,
    bool noteMissing = false,
  }) {
    final path = '${project.name}/${normalizeRelPath(rel)}';
    if (byPath.containsKey(path)) return;
    final file = File('$root/${normalizeRelPath(rel)}');
    if (!file.existsSync()) {
      if (noteMissing) notes.add('$path: not found');
      return;
    }
    final size = file.lengthSync();
    if (size > kSnapshotMaxFileBytes) {
      notes.add('$path: skipped ($size bytes > ${kSnapshotMaxFileBytes ~/ 1024} KB)');
      return;
    }
    String content;
    try {
      content = file.readAsStringSync();
    } catch (error) {
      notes.add('$path: skipped (not readable as text: $error)');
      return;
    }
    final relPath = normalizeRelPath(rel);
    final readOnly = forceReadOnly || !project.isWritable(relPath) || workspace.isManualFile(path);
    byPath[path] = SourceFile(path: path, content: content, readOnly: readOnly);
  }

  static bool _excludedDir(String rel, String name) =>
      kSnapshotExcludedDirs.contains(name) ||
      rel == kSnapshotExcludedPodsDir ||
      rel.endsWith('/$kSnapshotExcludedPodsDir');

  static List<SourceFile> _sorted(Map<String, SourceFile> byPath) {
    final keys = byPath.keys.toList()..sort();
    return List.unmodifiable([for (final k in keys) byPath[k]!]);
  }

  static String _rel(String root, String path) {
    final p = path.replaceAll('\\', '/');
    return p.startsWith('$root/') ? p.substring(root.length + 1) : normalizeRelPath(p);
  }

  static String _trim(String root) {
    var r = root.replaceAll('\\', '/').trim();
    while (r.length > 1 && r.endsWith('/')) {
      r = r.substring(0, r.length - 1);
    }
    return r;
  }

  static String _ext(String path) {
    final name = path.split('/').last.toLowerCase();
    final dot = name.lastIndexOf('.');
    return dot <= 0 ? '' : name.substring(dot);
  }
}
