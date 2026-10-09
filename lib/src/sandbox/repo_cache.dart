import 'dart:io';

import '../config/workspace_config.dart';
import 'git_client.dart';

/// A cached clone of one workspace project and its resolved target branch.
class RepoHandle {
  /// Creates a handle.
  const RepoHandle({
    required this.project,
    required this.dir,
    required this.targetBranch,
    required this.branchFromOverride,
  });

  /// Project name.
  final String project;

  /// Absolute path of the cached clone (`<home>/repos/<project>`).
  final String dir;

  /// The target branch: `branch:` override or the remote HEAD.
  final String targetBranch;

  /// True when the target came from the workspace `branch:` override.
  final bool branchFromOverride;

  /// `origin/<targetBranch>`.
  String get baseRef => 'origin/$targetBranch';

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'project': project,
    'dir': dir,
    'targetBranch': targetBranch,
    'baseRef': baseRef,
    'branchSource': branchFromOverride ? 'workspace branch: override' : 'remote HEAD',
  };
}

/// Gantry's own clones under `<home>/repos` — runs never touch Frank's
/// working copies; they work in worktrees of these clones.
class RepoCache {
  /// Creates a cache below [home].
  RepoCache({required String home, required this.git}) : home = _trimSlashes(home);

  /// Gantry home (no trailing slash).
  final String home;

  /// The git client.
  final GitClient git;

  static String _trimSlashes(String raw) {
    var h = raw.replaceAll('\\', '/').trim();
    while (h.length > 1 && h.endsWith('/')) {
      h = h.substring(0, h.length - 1);
    }
    return h;
  }

  /// `<home>/repos`.
  String get reposDir => '$home/repos';

  /// The cache directory of [project].
  String dirFor(String project) => '$reposDir/$project';

  /// True when [project] has a cached clone.
  bool isCloned(String project) => Directory('${dirFor(project)}/.git').existsSync();

  /// Clones the project when missing, fetches otherwise, and resolves the
  /// target branch (`spec.branch ?? remote HEAD`). Never assumes a branch.
  Future<RepoHandle> ensure(ProjectSpec spec) async {
    final dir = dirFor(spec.name);
    if (isCloned(spec.name)) {
      await git.fetch(dir);
    } else {
      final existing = Directory(dir);
      if (existing.existsSync()) {
        if (existing.listSync().isNotEmpty) {
          throw StateError('$dir exists but is not a git clone — remove it so Gantry can clone ${spec.repo}');
        }
        existing.deleteSync();
      }
      await git.clone(spec.repo, dir);
    }
    final override = spec.branch;
    final target = override ?? await git.defaultBranch(dir);
    if (!await git.hasRef(dir, 'origin/$target')) {
      throw StateError(
        'branch "$target" does not exist on origin of ${spec.name} (${spec.repo})'
        '${override != null ? ' — check branch: in workspace.yaml' : ''}',
      );
    }
    return RepoHandle(project: spec.name, dir: dir, targetBranch: target, branchFromOverride: override != null);
  }
}
