import 'dart:io';

import 'package:ohlhof_software_ai_core/workspace.dart' show CancelSignal, ShellResult, ShellRunner;

/// `-c` options that give every Gantry commit and merge its fixed identity.
const List<String> kGantryGitIdentity = [
  '-c',
  'user.name=Gantry',
  '-c',
  'user.email=gantry@ohlhof-software.de',
];

String _tail(String text, {int chars = 2000}) {
  final t = text.trim();
  return t.length <= chars ? t : '...${t.substring(t.length - chars)}';
}

List<String> _lines(String text) => [
  for (final l in text.split('\n'))
    if (l.trim().isNotEmpty) l.trim(),
];

String _cleanRel(String raw) {
  var s = raw.replaceAll('\\', '/').trim();
  while (s.startsWith('./')) {
    s = s.substring(2);
  }
  while (s.startsWith('/')) {
    s = s.substring(1);
  }
  return s;
}

/// A git command that exited non-zero.
class GitException implements Exception {
  /// Creates the exception.
  const GitException(this.args, this.exitCode, this.output, {this.cwd = ''});

  /// The git arguments.
  final List<String> args;

  /// The exit code (-1 for start failures and timeouts).
  final int exitCode;

  /// Combined output of the command.
  final String output;

  /// The working directory the command ran in.
  final String cwd;

  /// The command line for messages.
  String get command => 'git ${args.join(' ')}';

  @override
  String toString() =>
      'GitException: `$command` failed (exit $exitCode)${cwd.isEmpty ? '' : ' in $cwd'}: ${_tail(output)}';
}

/// One file that differs from a base ref (committed or not).
class ChangedFile {
  /// Creates a changed file.
  const ChangedFile({required this.path, required this.status});

  /// Repository-relative path.
  final String path;

  /// added | modified | deleted.
  final String status;

  /// JSON representation.
  Map<String, Object?> toJson() => {'path': path, 'status': status};

  @override
  String toString() => '$status $path';
}

/// The outcome of [GitClient.commitPaths]: what was committed and what stayed uncommitted.
class CommitResult {
  /// Creates a commit result.
  const CommitResult({required this.committed, this.staged = const [], this.otherChanges = const []});

  /// True when a commit was made.
  final bool committed;

  /// Repository-relative paths that went into the commit.
  final List<String> staged;

  /// Repository-relative paths with changes that were NOT staged (e.g. lock drift, generated files).
  final List<String> otherChanges;

  /// JSON representation.
  Map<String, Object?> toJson() => {'committed': committed, 'staged': staged, 'otherChanges': otherChanges};
}

/// The outcome of [GitClient.mergeDryRun]; no ref is ever moved.
class MergeCheck {
  /// Creates a merge check.
  const MergeCheck({required this.clean, required this.fastForwardPossible, this.conflictFiles = const []});

  /// True when the merge applies without conflicts.
  final bool clean;

  /// True when the target is an ancestor of the branch.
  final bool fastForwardPossible;

  /// Files with conflicts (empty when clean).
  final List<String> conflictFiles;

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'clean': clean,
    'fastForwardPossible': fastForwardPossible,
    'conflictFiles': conflictFiles,
  };
}

/// The outcome of [GitClient.mergeInto].
class MergeOutcome {
  /// Creates a merge outcome.
  const MergeOutcome({
    required this.merged,
    required this.conflict,
    this.fastForward = false,
    this.conflictFiles = const [],
    this.output = '',
  });

  /// True when the branch was merged into the target.
  final bool merged;

  /// True when the merge stopped on conflicts (and was aborted).
  final bool conflict;

  /// True when the merge was a fast-forward.
  final bool fastForward;

  /// Conflicting files.
  final List<String> conflictFiles;

  /// Tail of the git output.
  final String output;

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'merged': merged,
    'conflict': conflict,
    'fastForward': fastForward,
    'conflictFiles': conflictFiles,
  };
}

/// Thin git wrapper: every call is `git <args>` through the core
/// ShellRunner with an explicit environment (never the inherited one).
class GitClient {
  /// Creates a client running git with [env] (PATH must locate git).
  GitClient(this.shell, Map<String, String> env, {this.timeout = const Duration(minutes: 10)})
    : env = Map.unmodifiable({...env, 'GIT_TERMINAL_PROMPT': '0', 'LC_ALL': 'C'});

  /// The process runner.
  final ShellRunner shell;

  /// The environment of every git process.
  final Map<String, String> env;

  /// Timeout of one git command.
  final Duration timeout;

  /// `-c` options that keep git from spawning background processes (fsmonitor
  /// daemon, auto gc/maintenance) in Gantry's disposable clones; a surviving
  /// grandchild would hold the output pipes open and stall every call.
  static const List<String> kQuietGitOptions = [
    '-c',
    'core.fsmonitor=false',
    '-c',
    'maintenance.auto=false',
    '-c',
    'gc.auto=0',
  ];

  /// Runs git and returns the raw result (failures are data).
  Future<ShellResult> raw(List<String> args, {required String cwd, CancelSignal? cancel}) {
    return shell.runProcess(
      'git',
      [...kQuietGitOptions, ...args],
      workingDirectory: cwd,
      environment: env,
      timeout: timeout,
      cancel: cancel,
    );
  }

  /// Runs git and returns the trimmed output; throws [GitException] on failure.
  Future<String> run(List<String> args, {required String cwd, CancelSignal? cancel}) async {
    final r = await raw(args, cwd: cwd, cancel: cancel);
    if (!r.isSuccess) throw GitException(args, r.exitCode, r.output, cwd: cwd);
    return r.output.trim();
  }

  /// `git --version` (raw result; doctor uses it as presence check).
  Future<ShellResult> version() => raw(['--version'], cwd: Directory.systemTemp.path);

  /// Clones [url] (git URL or local path) into [dir].
  Future<void> clone(String url, String dir) async {
    final parent = Directory(dir).parent;
    parent.createSync(recursive: true);
    await run(['clone', url, dir], cwd: parent.path);
  }

  /// Fetches origin with `--prune`.
  Future<void> fetch(String dir) => run(['fetch', '--prune', 'origin'], cwd: dir);

  /// The commit sha [ref] points to; throws when it does not resolve.
  Future<String> revParse(String dir, String ref) async {
    final out = await run(['rev-parse', '--verify', '--quiet', '$ref^{commit}'], cwd: dir);
    final lines = _lines(out);
    if (lines.isEmpty) throw GitException(['rev-parse', ref], 0, 'empty output', cwd: dir);
    return lines.last;
  }

  /// True when [ref] resolves to a commit.
  Future<bool> hasRef(String dir, String ref) async =>
      (await raw(['rev-parse', '--verify', '--quiet', '$ref^{commit}'], cwd: dir)).isSuccess;

  /// The remote default branch (origin/HEAD without the `origin/` prefix).
  /// Runs `git remote set-head origin --auto` once when origin/HEAD is
  /// missing; throws StateError when it still cannot be resolved.
  Future<String> defaultBranch(String repoDir) async {
    Future<String?> read() async {
      final r = await raw(['symbolic-ref', '--short', 'refs/remotes/origin/HEAD'], cwd: repoDir);
      if (!r.isSuccess) return null;
      final lines = _lines(r.output);
      if (lines.isEmpty) return null;
      final v = lines.last;
      return v.startsWith('origin/') ? v.substring('origin/'.length) : v;
    }

    final first = await read();
    if (first != null && first.isNotEmpty) return first;
    await raw(['remote', 'set-head', 'origin', '--auto'], cwd: repoDir);
    final second = await read();
    if (second != null && second.isNotEmpty) return second;
    throw StateError('cannot resolve the default branch of $repoDir — set branch: in workspace.yaml');
  }

  /// Adds a worktree at [worktreeDir] from [baseRef]; [newBranch] creates a
  /// branch, [detach] checks out detached.
  Future<void> worktreeAdd(
    String repoDir,
    String worktreeDir, {
    String? newBranch,
    required String baseRef,
    bool detach = false,
  }) async {
    Directory(worktreeDir).parent.createSync(recursive: true);
    final args = <String>['worktree', 'add'];
    if (detach) args.add('--detach');
    if (newBranch != null) args.addAll(['-b', newBranch]);
    args
      ..add(worktreeDir)
      ..add(baseRef);
    await run(args, cwd: repoDir);
  }

  /// Removes the worktree at [worktreeDir] (forced) and prunes stale entries.
  Future<void> worktreeRemove(String repoDir, String worktreeDir) async {
    await raw(['worktree', 'remove', '--force', worktreeDir], cwd: repoDir);
    final dir = Directory(worktreeDir);
    if (dir.existsSync()) {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {
        // Best effort — prune below still drops the registration.
      }
    }
    await worktreePrune(repoDir);
  }

  /// `git worktree prune` (drops registrations of deleted worktrees).
  Future<void> worktreePrune(String repoDir) async {
    await raw(['worktree', 'prune'], cwd: repoDir);
  }

  /// Moves HEAD of [worktree] (and its branch) hard to [commit] and removes untracked files and folders (ignored files stay).
  Future<void> resetHard(String worktree, String commit) async {
    await run(['reset', '--hard', '-q', commit], cwd: worktree);
    await run(['clean', '-fd'], cwd: worktree);
  }

  /// Stages everything and commits when there are changes; returns whether
  /// a commit was made.
  Future<bool> commitAll(String worktree, String message) async {
    await run(['add', '-A'], cwd: worktree);
    final status = await run(['status', '--porcelain'], cwd: worktree);
    if (status.trim().isEmpty) return false;
    await run([...kGantryGitIdentity, 'commit', '--no-verify', '-q', '-m', message], cwd: worktree);
    return true;
  }

  /// Stages exactly [paths] (repository-relative; an existing file is added,
  /// a missing one is staged as deleted), commits when something is staged
  /// and reports every other change that stays uncommitted.
  Future<CommitResult> commitPaths(String worktree, String message, Iterable<String> paths) async {
    final unique = <String>{
      for (final p in paths)
        if (_cleanRel(p).isNotEmpty) _cleanRel(p),
    };
    final present = <String>[];
    final gone = <String>[];
    for (final p in (unique.toList()..sort())) {
      final type = FileSystemEntity.typeSync('$worktree/$p', followLinks: false);
      (type == FileSystemEntityType.notFound ? gone : present).add(p);
    }
    if (present.isNotEmpty) await run(['add', '--', ...present], cwd: worktree);
    if (gone.isNotEmpty) {
      await run(['rm', '--cached', '--ignore-unmatch', '-q', '--', ...gone], cwd: worktree);
    }
    final staged = _lines(
      await run(['-c', 'core.quotepath=off', 'diff', '--cached', '--name-only'], cwd: worktree),
    );
    var committed = false;
    if (staged.isNotEmpty) {
      await run([...kGantryGitIdentity, 'commit', '--no-verify', '-q', '-m', message], cwd: worktree);
      committed = true;
    }
    final others = await uncommittedPaths(worktree);
    return CommitResult(
      committed: committed,
      staged: List.unmodifiable(staged),
      otherChanges: List.unmodifiable(others),
    );
  }

  /// Repository-relative paths with uncommitted changes (modified, staged,
  /// deleted or untracked, not ignored), sorted.
  Future<List<String>> uncommittedPaths(String worktree) async {
    final args = ['-c', 'core.quotepath=off', 'status', '--porcelain', '--untracked-files=all'];
    final r = await raw(args, cwd: worktree);
    if (!r.isSuccess) throw GitException(args, r.exitCode, r.output, cwd: worktree);
    final out = <String>{};
    for (final line in r.output.split('\n')) {
      if (line.trim().isEmpty || line.length < 4) continue;
      var p = line.substring(3).trim();
      final arrow = p.indexOf(' -> ');
      if (arrow >= 0) p = p.substring(arrow + 4).trim();
      if (p.length >= 2 && p.startsWith('"') && p.endsWith('"')) p = p.substring(1, p.length - 1);
      if (p.isNotEmpty) out.add(p);
    }
    return out.toList()..sort();
  }

  /// Files added/modified/deleted relative to [baseRef], including
  /// uncommitted and untracked changes.
  Future<List<ChangedFile>> changedFiles(String worktree, String baseRef) async {
    final out = <String, ChangedFile>{};
    final diff = await run([
      '-c',
      'core.quotepath=off',
      'diff',
      '--name-status',
      '--no-renames',
      baseRef,
    ], cwd: worktree);
    for (final line in _lines(diff)) {
      final parts = line.split('\t');
      if (parts.length < 2) continue;
      final code = parts.first.trim();
      final path = parts.last.trim();
      final status = code.startsWith('A')
          ? 'added'
          : code.startsWith('D')
          ? 'deleted'
          : 'modified';
      out[path] = ChangedFile(path: path, status: status);
    }
    for (final path in await untrackedFiles(worktree)) {
      out[path] = ChangedFile(path: path, status: 'added');
    }
    final list = out.values.toList()..sort((a, b) => a.path.compareTo(b.path));
    return list;
  }

  /// Untracked, not ignored files of [worktree].
  Future<List<String>> untrackedFiles(String worktree) async {
    final out = await run([
      '-c',
      'core.quotepath=off',
      'ls-files',
      '--others',
      '--exclude-standard',
    ], cwd: worktree);
    return _lines(out);
  }

  /// `git diff --stat` against [baseRef] plus untracked files.
  Future<String> diffStat(String worktree, String baseRef) async {
    final stat = await run(['-c', 'core.quotepath=off', 'diff', '--stat', baseRef], cwd: worktree);
    final untracked = await untrackedFiles(worktree);
    if (untracked.isEmpty) return stat;
    return '$stat\nuntracked: ${untracked.join(', ')}'.trim();
  }

  /// The diffstat of the commits [fromRef]..[toRef] in [worktree] (working tree changes ignored).
  Future<String> diffStatRange(String worktree, String fromRef, {String toRef = 'HEAD'}) async {
    final stat = await run(['-c', 'core.quotepath=off', 'diff', '--stat', '$fromRef..$toRef'], cwd: worktree);
    return stat.trim();
  }

  /// The unified diff against [baseRef] (capped at [maxChars]) plus a list
  /// of untracked files.
  Future<String> diff(String worktree, String baseRef, {int maxChars = 60000}) async {
    var text = await run(['-c', 'core.quotepath=off', 'diff', baseRef], cwd: worktree);
    final untracked = await untrackedFiles(worktree);
    if (untracked.isNotEmpty) {
      text =
          '$text\n\nUntracked files (new, not in the diff above):\n${untracked.map((p) => '- $p').join('\n')}';
    }
    if (text.length > maxChars) {
      text = '${text.substring(0, maxChars)}\n[... diff truncated, ${text.length - maxChars} more chars ...]';
    }
    return text;
  }

  /// Tries merging [branch] into `origin/<target>` in a temporary detached
  /// worktree and always aborts; never moves any ref.
  Future<MergeCheck> mergeDryRun(String repoDir, String branch, String target) async {
    final tmp = await Directory.systemTemp.createTemp('gantry_merge_');
    final wt = '${tmp.path}/wt';
    var clean = false;
    var conflictFiles = <String>[];
    var fastForward = false;
    try {
      fastForward = (await raw([
        'merge-base',
        '--is-ancestor',
        'origin/$target',
        branch,
      ], cwd: repoDir)).isSuccess;
      await run(['worktree', 'add', '--detach', wt, 'origin/$target'], cwd: repoDir);
      final merge = await raw([...kGantryGitIdentity, 'merge', '--no-commit', '--no-ff', branch], cwd: wt);
      if (merge.isSuccess) {
        clean = true;
      } else {
        final u = await raw(['-c', 'core.quotepath=off', 'diff', '--name-only', '--diff-filter=U'], cwd: wt);
        conflictFiles = _lines(u.output);
      }
    } finally {
      if (Directory(wt).existsSync()) {
        await raw(['merge', '--abort'], cwd: wt);
      }
      await raw(['worktree', 'remove', '--force', wt], cwd: repoDir);
      await worktreePrune(repoDir);
      try {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      } catch (_) {
        // Temp leftovers are harmless.
      }
    }
    return MergeCheck(clean: clean, fastForwardPossible: fastForward, conflictFiles: conflictFiles);
  }

  /// Merges [branch] into the local [target] (reset to `origin/<target>`):
  /// fast-forward first, else a no-ff merge commit; a conflict is aborted.
  Future<MergeOutcome> mergeInto(String repoDir, String branch, String target) async {
    await run(['checkout', '-q', '-B', target, 'origin/$target'], cwd: repoDir);
    final ff = await raw(['merge', '--ff-only', branch], cwd: repoDir);
    if (ff.isSuccess) {
      return MergeOutcome(merged: true, conflict: false, fastForward: true, output: _tail(ff.output));
    }
    final noff = await raw([
      ...kGantryGitIdentity,
      'merge',
      '--no-ff',
      '-m',
      'Merge $branch into $target (Gantry)',
      branch,
    ], cwd: repoDir);
    if (noff.isSuccess) {
      return MergeOutcome(merged: true, conflict: false, output: _tail(noff.output));
    }
    final u = await raw(['-c', 'core.quotepath=off', 'diff', '--name-only', '--diff-filter=U'], cwd: repoDir);
    final files = _lines(u.output);
    await raw(['merge', '--abort'], cwd: repoDir);
    return MergeOutcome(merged: false, conflict: true, conflictFiles: files, output: _tail(noff.output));
  }

  /// `git push origin <refspec>`.
  Future<void> push(String repoDir, String refspec) => run(['push', 'origin', refspec], cwd: repoDir);

  /// Deletes [branch] on origin; an already missing branch counts as success.
  Future<void> deleteRemoteBranch(String repoDir, String branch) async {
    final args = ['push', 'origin', '--delete', branch];
    final r = await raw(args, cwd: repoDir);
    if (r.isSuccess) return;
    if (r.output.contains('remote ref does not exist')) return;
    throw GitException(args, r.exitCode, r.output, cwd: repoDir);
  }

  /// `git ls-remote <url>` output; throws when the remote is unreachable.
  Future<String> lsRemote(String url) => run(['ls-remote', url], cwd: Directory.systemTemp.path);

  /// The content of [path] at [ref], or null when it does not exist there.
  Future<String?> showFile(String repoDir, String ref, String path) async {
    final r = await raw(['show', '$ref:$path'], cwd: repoDir);
    return r.isSuccess ? r.output : null;
  }
}
