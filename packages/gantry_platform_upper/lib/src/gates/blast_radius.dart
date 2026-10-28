import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';

/// The blast radius after the apiSurface filter: the dependents to gate and the skipped ones with their reason.
class BlastRadiusResult {
  /// Creates a result.
  const BlastRadiusResult({this.dependents = const {}, this.skipped = const {}});

  /// Projects to gate.
  final Set<String> dependents;

  /// Skipped dependent -> human-readable reason.
  final Map<String, String> skipped;
}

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

  static Map<String, Set<String>> _pathGraph(WorkspaceConfig workspace, Map<String, String> roots) {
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
    return graph;
  }

  /// Project -> the projects it depends on; [roots] maps a project to the
  /// directory whose pubspec.yaml is read.
  static Map<String, Set<String>> dependencyGraph(WorkspaceConfig workspace, Map<String, String> roots) {
    final graph = _pathGraph(workspace, roots);
    for (final e in workspace.edges) {
      if (e.from == e.to) continue;
      graph.putIfAbsent(e.from, () => <String>{}).add(e.to);
    }
    return graph;
  }

  static Set<String> _walk(Set<String> changedProjects, Map<String, Set<String>> graph) {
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

  /// Every project that (transitively) depends on one of [changedProjects],
  /// without the changed projects themselves.
  static Set<String> dependents(
    Set<String> changedProjects,
    WorkspaceConfig workspace,
    Map<String, String> roots,
  ) =>
      _walk(changedProjects, dependencyGraph(workspace, roots));

  /// Like [dependents], but a link that exists only through http_contract edges is dropped when its provider
  /// declares `apiSurface` and none of its [changedFiles] (project -> repo-relative paths) matches; the dropped
  /// dependents are returned in `skipped` with a reason. Pubspec path dependencies are never filtered.
  static BlastRadiusResult dependentsFiltered(
    Set<String> changedProjects,
    WorkspaceConfig workspace,
    Map<String, String> roots, {
    Map<String, List<String>> changedFiles = const {},
  }) {
    final full = dependents(changedProjects, workspace, roots);
    if (changedFiles.isEmpty || !workspace.projects.any((p) => p.hasApiSurface)) {
      return BlastRadiusResult(dependents: full);
    }
    final graph = _pathGraph(workspace, roots);
    final httpLinks = <(String, String)>{};
    for (final e in workspace.edges) {
      if (e.from == e.to || e.kind == 'http_contract') continue;
      graph.putIfAbsent(e.from, () => <String>{}).add(e.to);
    }
    for (final e in workspace.edges) {
      if (e.from == e.to || e.kind != 'http_contract') continue;
      if (graph[e.from]?.contains(e.to) ?? false) continue;
      httpLinks.add((e.from, e.to));
    }
    final prunedByDependent = <String, String>{};
    final prunedProviders = <String>[];
    for (final (from, to) in httpLinks) {
      final provider = workspace.project(to);
      final prune = changedProjects.contains(to) &&
          provider != null &&
          provider.hasApiSurface &&
          !provider.touchesApiSurface(changedFiles[to] ?? const []);
      if (prune) {
        prunedByDependent.putIfAbsent(from, () => to);
        if (!prunedProviders.contains(to)) prunedProviders.add(to);
      } else {
        graph.putIfAbsent(from, () => <String>{}).add(to);
      }
    }
    if (prunedProviders.isEmpty) return BlastRadiusResult(dependents: full);
    prunedProviders.sort();
    final filtered = _walk(changedProjects, graph);
    final skipped = <String, String>{};
    for (final d in full.difference(filtered).toList()..sort()) {
      final provider = prunedByDependent[d] ?? prunedProviders.first;
      skipped[d] = '$provider changed no file matching its apiSurface (http_contract edge)';
    }
    return BlastRadiusResult(dependents: filtered, skipped: skipped);
  }
}
