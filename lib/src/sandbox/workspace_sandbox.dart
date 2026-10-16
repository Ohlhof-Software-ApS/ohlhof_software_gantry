import 'dart:io';

import '../config/workspace_config.dart';
import '../engine/step_context.dart';
import '../events/run_event.dart';
import 'git_client.dart';
import 'repo_cache.dart';
import 'toolchain_resolver.dart';

/// One project of a prepared run: its cache handle, worktree and base commit.
class SandboxProject {
  /// Creates a sandbox project.
  const SandboxProject({required this.spec, required this.handle, required this.root, required this.baseCommit});

  /// The workspace project.
  final ProjectSpec spec;

  /// The cached clone.
  final RepoHandle handle;

  /// The worktree (`runs/<id>/ws/<project>`).
  final String root;

  /// The commit the run branch started from.
  final String baseCommit;
}

Map<String, String> _stringMap(Object? raw) =>
    raw is Map ? {for (final e in raw.entries) '${e.key}': '${e.value}'} : <String, String>{};

bool _isWorktree(String dir) => FileSystemEntity.typeSync('$dir/.git') != FileSystemEntityType.notFound;

/// Gives every run isolated sibling worktrees (`runs/<id>/ws/<project>`) of
/// Gantry's own clones, on branch `gantry/<runId>` from the target branch
/// (remote HEAD unless `branch:` overrides). A RunHook and a service.
class WorkspaceSandbox extends RunHook {
  /// Creates the sandbox.
  WorkspaceSandbox({required this.git, required this.repoCache, required this.toolchains});

  /// The git client.
  final GitClient git;

  /// The clone cache.
  final RepoCache repoCache;

  /// Toolchain resolution for env.json.
  final ToolchainResolver toolchains;

  final Map<String, SandboxProject> _projects = {};
  String? _runFolderPath;
  String? _runBranch;

  /// The run branch of [runId].
  static String branchFor(String runId) => 'gantry/$runId';

  /// The sha the run branch of [runId] points to in the cached clone [repoDir], or null when the branch does not exist.
  static Future<String?> runBranchHead(GitClient git, String repoDir, String runId) async {
    final ref = 'refs/heads/${branchFor(runId)}';
    if (!await git.hasRef(repoDir, ref)) return null;
    return git.revParse(repoDir, ref);
  }

  /// The parent of the earliest review fix commit (subject `gantry(runId): WP 2xx`) on the run branch of [runId]
  /// after [baseCommit] in [repoDir], or null when no such commit exists.
  static Future<String?> preFixCommitFromHistory(GitClient git, String repoDir, String runId, String baseCommit) async {
    final branch = 'refs/heads/${branchFor(runId)}';
    if (!await git.hasRef(repoDir, branch)) return null;
    final out = await git.run([
      '-c',
      'core.quotepath=off',
      'log',
      '--reverse',
      '--format=%H%x09%P%x09%s',
      '$baseCommit..$branch',
    ], cwd: repoDir);
    final pattern = RegExp('^gantry\\(${RegExp.escape(runId)}\\): WP 2\\d\\d(?!\\d)');
    for (final line in out.split('\n')) {
      final parts = line.split('\t');
      if (parts.length < 3) continue;
      final subject = parts.sublist(2).join('\t').trim();
      if (!pattern.hasMatch(subject)) continue;
      final parents = parts[1].trim().split(' ').where((s) => s.isNotEmpty).toList();
      return parents.isEmpty ? null : parents.first;
    }
    return null;
  }

  /// The unified diff of the committed changes [base] to [commit] in [repoDir], capped at [maxChars].
  static Future<String> commitDiff(GitClient git, String repoDir, String base, String commit, {int maxChars = 60000}) async {
    var text = await git.run(['-c', 'core.quotepath=off', 'diff', base, commit], cwd: repoDir);
    if (text.length > maxChars) {
      text = '${text.substring(0, maxChars)}\n[... diff truncated, ${text.length - maxChars} more chars ...]';
    }
    return text;
  }

  /// Adds a detached worktree of the cached clone [repoDir] at [dir], checked out at [commit].
  static Future<void> addDetachedWorktree(GitClient git, String repoDir, String dir, String commit) async {
    await git.worktreePrune(repoDir);
    await git.worktreeAdd(repoDir, dir, baseRef: commit, detach: true);
  }

  /// Removes the detached worktree [dir] of [repoDir] (forced, pruned, folder deleted); never throws.
  static Future<void> removeDetachedWorktree(GitClient git, String repoDir, String dir) async {
    try {
      await git.worktreeRemove(repoDir, dir);
    } catch (_) {
      // Best effort - the folder delete and prune below still clean up.
    }
    try {
      final d = Directory(dir);
      if (d.existsSync()) d.deleteSync(recursive: true);
    } catch (_) {
      // Temp leftovers are harmless.
    }
    try {
      await git.worktreePrune(repoDir);
    } catch (_) {
      // Best effort.
    }
  }

  /// True after [beforeSteps] succeeded.
  bool get isPrepared => _runFolderPath != null;

  /// The run branch (`gantry/<runId>`).
  String get runBranch => _runBranch ?? (throw StateError('workspace sandbox is not prepared'));

  /// Project names in workspace order.
  List<String> get projects => _projects.keys.toList();

  /// The child-process environment (explicit PATH, never inherited).
  Map<String, String> get environment => toolchains.buildEnvironment();

  SandboxProject _require(String name) {
    final p = _projects[name];
    if (p == null) {
      throw StateError('unknown or unprepared project "$name" (prepared: ${_projects.keys.join(', ')})');
    }
    return p;
  }

  /// The worktree of [name].
  String projectRoot(String name) => _require(name).root;

  /// The base commit of [name].
  String baseCommit(String name) => _require(name).baseCommit;

  /// The target branch of [name].
  String targetBranch(String name) => _require(name).handle.targetBranch;

  /// The cached clone of [name].
  String repoDir(String name) => _require(name).handle.dir;

  /// The sandbox project record of [name].
  SandboxProject project(String name) => _require(name);

  @override
  Future<void> beforeSteps(StepContext ctx) async {
    if (!ctx.services.has<WorkspaceSandbox>()) ctx.services.register<WorkspaceSandbox>(this);
    final folder = ctx.folder;
    final branch = branchFor(folder.runId);
    final stored = _stringMap(ctx.blackboard['baseCommits']);
    _projects.clear();
    _runBranch = branch;

    for (final spec in ctx.bundle.workspace.projects) {
      ctx.cancel.throwIfCancelled();
      final handle = await repoCache.ensure(spec);
      final root = '${folder.path}/ws/${spec.name}';
      final reused = _isWorktree(root);
      final String base;
      if (reused) {
        base = stored[spec.name] ?? await git.revParse(handle.dir, handle.baseRef);
      } else {
        final dir = Directory(root);
        if (dir.existsSync()) dir.deleteSync(recursive: true);
        await git.worktreePrune(handle.dir);
        base = stored[spec.name] ?? await git.revParse(handle.dir, handle.baseRef);
        if (await git.hasRef(handle.dir, 'refs/heads/$branch')) {
          await git.worktreeAdd(handle.dir, root, baseRef: branch);
        } else {
          await git.worktreeAdd(handle.dir, root, newBranch: branch, baseRef: base);
        }
      }
      _projects[spec.name] = SandboxProject(spec: spec, handle: handle, root: root, baseCommit: base);
      ctx.emit(RunEventType.info, {
        'message': '${reused ? 'reusing' : 'created'} worktree ws/${spec.name} on $branch from ${handle.baseRef}',
        'project': spec.name,
        'targetBranch': handle.targetBranch,
        'branchSource': handle.branchFromOverride ? 'override' : 'remote_head',
        'baseCommit': base,
        'reused': reused,
      });
    }
    _runFolderPath = folder.path;

    ctx.blackboard['baseCommits'] = {for (final p in _projects.values) p.spec.name: p.baseCommit};
    ctx.blackboard['targetBranches'] = {for (final p in _projects.values) p.spec.name: p.handle.targetBranch};
    ctx.blackboard['runBranch'] = branch;
    ctx.blackboard['worktrees'] = {for (final p in _projects.values) p.spec.name: 'ws/${p.spec.name}'};
    folder.writeArtifacts(ctx.blackboard);

    final env = toolchains.buildEnvironment();
    final projectEnv = <String, Object?>{};
    for (final p in _projects.values) {
      final described = await toolchains.describeProject(
        project: p.spec,
        stack: ctx.bundle.stackFor(p.spec),
        projectRoot: p.root,
      );
      projectEnv[p.spec.name] = {
        ...described,
        'targetBranch': p.handle.targetBranch,
        'branchSource': p.handle.branchFromOverride ? 'override' : 'remote_head',
        'baseCommit': p.baseCommit,
        'worktree': 'ws/${p.spec.name}',
      };
      final issues = described['issues'];
      if (issues is List) {
        for (final issue in issues) {
          ctx.emit(RunEventType.warning, {'message': 'env issue in ${p.spec.name}: $issue', 'project': p.spec.name});
        }
      }
    }
    folder.writeJson('env.json', {
      'runId': folder.runId,
      'generatedAt': DateTime.now().toUtc().toIso8601String(),
      'runBranch': branch,
      'environment': {
        'PATH': env['PATH'],
        'CI': env['CI'],
        'LANG': env['LANG'],
        'passthrough': [for (final k in env.keys) if (k != 'PATH' && k != 'CI' && k != 'LANG') k],
      },
      'projects': projectEnv,
    });
  }

  /// Lazily creates detached worktrees of ALL projects at their base
  /// commits under `runs/<id>/baseline/<project>`; returns the one of [name].
  Future<String> baselineRoot(String name) async {
    _require(name);
    final runPath = _runFolderPath!;
    for (final p in _projects.values) {
      final dir = '$runPath/baseline/${p.spec.name}';
      if (_isWorktree(dir)) continue;
      final existing = Directory(dir);
      if (existing.existsSync()) existing.deleteSync(recursive: true);
      await git.worktreePrune(p.handle.dir);
      await git.worktreeAdd(p.handle.dir, dir, baseRef: p.baseCommit, detach: true);
    }
    return '$runPath/baseline/$name';
  }

  /// Files of [name] that differ from its base commit (incl. uncommitted).
  Future<List<ChangedFile>> changedFiles(String name) {
    final p = _require(name);
    return git.changedFiles(p.root, p.baseCommit);
  }

  /// The diff of [name] against its base commit.
  Future<String> diff(String name, {int maxChars = 60000}) {
    final p = _require(name);
    return git.diff(p.root, p.baseCommit, maxChars: maxChars);
  }

  /// Commits exactly [paths] (project-relative) in the worktree of [name];
  /// every other change stays uncommitted and is reported.
  Future<CommitResult> commitPaths(String name, String message, Iterable<String> paths) =>
      git.commitPaths(_require(name).root, message, paths);
}
