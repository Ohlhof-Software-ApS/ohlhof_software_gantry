import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';

/// Which projects must be gated because a project they depend on changed.
///
/// Edges: (a) path dependencies auto-detected from each project's
/// pubspec.yaml (`path: ../X` means the project depends on X); (b) declared
/// workspace edges (`from` depends on `to`).
abstract final class BlastRadius {
  static final RegExp _pathDep = RegExp(r'''^\s*path:\s*['"]?\.\./([^/'"\s#]+)''', multiLine: true);

  /// Folder names referenced as `path: ../X` in [pubspecContent].
  static Set<String> pathDependenciesOf(String pubspecContent) =>
      {for (final m in _pathDep.allMatches(pubspecContent)) m.group(1)!};

  static String _repoBase(String repo) {
    var r = repo.replaceAll('\\', '/').trim();
    while (r.endsWith('/')) {
      r = r.substring(0, r.length - 1);
    }
    var base = r.split(RegExp(r'[/:]')).last;
    if (base.endsWith('.git')) base = base.substring(0, base.length - 4);
    return base;
  }

  static String? _projectForFolder(String folder, WorkspaceConfig workspace) {
    if (workspace.project(folder) != null) return folder;
    for (final p in workspace.projects) {
      if (_repoBase(p.repo) == folder) return p.name;
    }
    return null;
  }

  /// Project -> the projects it depends on; [roots] maps a project to the
  /// directory whose pubspec.yaml is read.
  static Map<String, Set<String>> dependencyGraph(WorkspaceConfig workspace, Map<String, String> roots) {
    final graph = <String, Set<String>>{for (final p in workspace.projects) p.name: <String>{}};
    for (final p in workspace.projects) {
      final root = roots[p.name];
      if (root == null) continue;
      final file = File('$root/pubspec.yaml');
      if (!file.existsSync()) continue;
      String content;
      try {
        content = file.readAsStringSync();
      } catch (_) {
        continue;
      }
      for (final folder in pathDependenciesOf(content)) {
        final target = _projectForFolder(folder, workspace);
        if (target != null && target != p.name) graph[p.name]!.add(target);
      }
    }
    for (final e in workspace.edges) {
      if (e.from == e.to) continue;
      graph.putIfAbsent(e.from, () => <String>{}).add(e.to);
    }
    return graph;
  }

  /// Every project that (transitively) depends on one of [changedProjects],
  /// without the changed projects themselves.
  static Set<String> dependents(
    Set<String> changedProjects,
    WorkspaceConfig workspace,
    Map<String, String> roots,
  ) {
    final graph = dependencyGraph(workspace, roots);
    final reverse = <String, Set<String>>{};
    for (final e in graph.entries) {
      for (final dep in e.value) {
        reverse.putIfAbsent(dep, () => <String>{}).add(e.key);
      }
    }
    final out = <String>{};
    final queue = [...changedProjects];
    while (queue.isNotEmpty) {
      final next = queue.removeLast();
      for (final dependent in reverse[next] ?? const <String>{}) {
        if (changedProjects.contains(dependent) || !out.add(dependent)) continue;
        queue.add(dependent);
      }
    }
    return out;
  }
}
