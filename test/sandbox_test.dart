@TestOn('mac-os || linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:ohlhof_software_ai_core/workspace.dart' show ShellRunner;
import 'package:ohlhof_software_gantry/gantry.dart';
import 'package:test/test.dart';

const _systemPath = '/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin';

/// An isolated HOME (the temp root): tests never read the developer's global git config.
Map<String, String> _homeEnv(String root) => {'HOME': root, 'GIT_CONFIG_NOSYSTEM': '1'};

Future<void> _git(List<String> args, String cwd) async {
  final r = await Process.run('git', [
    '-c',
    'user.name=Seed',
    '-c',
    'user.email=seed@example.com',
    ...args,
  ], workingDirectory: cwd);
  if (r.exitCode != 0) {
    throw StateError('git ${args.join(' ')} failed in $cwd:\n${r.stdout}\n${r.stderr}');
  }
}

void _writeFiles(String dir, Map<String, String> files) {
  for (final e in files.entries) {
    final f = File('$dir/${e.key}');
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(e.value);
  }
}

/// A bare remote with default branch [branch] plus its seed clone.
Future<(String, String)> _remote(
  String root,
  String name,
  String branch, {
  Map<String, String> files = const {'README.md': 'hello\n'},
  Map<String, Map<String, String>> extraBranches = const {},
}) async {
  final bare = '$root/remotes/$name.git';
  Directory(bare).createSync(recursive: true);
  await _git(['init', '--bare', '--initial-branch=$branch', bare], root);
  final seed = '$root/seeds/$name';
  Directory(seed).createSync(recursive: true);
  await _git(['init', '--initial-branch=$branch', seed], root);
  await _git(['remote', 'add', 'origin', bare], seed);
  _writeFiles(seed, files);
  await _git(['add', '-A'], seed);
  await _git(['commit', '-q', '-m', 'seed'], seed);
  await _git(['push', '-q', 'origin', branch], seed);
  for (final e in extraBranches.entries) {
    await _git(['checkout', '-q', '-b', e.key], seed);
    _writeFiles(seed, e.value);
    await _git(['add', '-A'], seed);
    await _git(['commit', '-q', '-m', 'branch ${e.key}'], seed);
    await _git(['push', '-q', 'origin', e.key], seed);
    await _git(['checkout', '-q', branch], seed);
  }
  return (bare, seed);
}

const _pubspec = 'name: pkg\nenvironment:\n  sdk: ^3.0.0\n';

/// A fake unit gate: plain dart-test-shaped output with two failing tests.
const _unitScript = '''
echo "00:01 +3 -1: test/a_test.dart: greets 2 people [E]"
echo "  Expected: 2"
echo "00:01 +3 -2: test/a_test.dart: greets 3 people [E]"
echo "  Expected: 3"
echo "00:02 +3 -2: Some tests failed."
exit 1
''';

List<String> _nonEmptyLines(String text) => [
  for (final l in text.split('\n'))
    if (l.trim().isNotEmpty) l.trim(),
];

void main() {
  late Directory tmp;
  late String root;
  late GitClient git;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_sandbox_');
    root = tmp.resolveSymbolicLinksSync();
    git = GitClient(const ShellRunner(), {'PATH': _systemPath, ..._homeEnv(root)});
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  test('worktrees are siblings on gantry/<runId> from the remote HEAD branch (main and master)', () async {
    final (alpha, _) = await _remote(
      root,
      'alpha',
      'main',
      files: {'pubspec.yaml': _pubspec, 'lib/a.dart': '// a\n'},
    );
    final (beta, _) = await _remote(
      root,
      'beta',
      'master',
      files: {'pubspec.yaml': _pubspec, 'lib/b.dart': '// b\n'},
    );
    final home = '$root/home';
    final cfg = '$root/config';
    _writeFiles(cfg, {
      'machine/machine.yaml':
          '''
gantry: 0
name: test
home: "$home"
pathDirs: [/opt/homebrew/bin]
providers:
  claude:
    kind: anthropic
    keyEnv: GANTRY_TEST_KEY
''',
      'workspaces/sbx/workspace.yaml':
          '''
gantry: 0
workspace: sbx
projects:
  - name: alpha
    repo: "$alpha"
    stack: dart
    scopes:
      write: [lib]
  - name: beta
    repo: "$beta"
    stack: dart
    scopes:
      write: [lib]
''',
      'workspaces/sbx/runs/sbx.run.yaml': '''
gantry: 0
run: sandbox test
intent: Exercise the sandbox.
workspace: sbx
routing:
  default: "claude:claude-opus-5-5"
steps:
  - report
''',
    });
    final env = _homeEnv(root);
    final bundle = await ConfigBundle.load(
      configRoot: cfg,
      runFile: '$cfg/workspaces/sbx/runs/sbx.run.yaml',
      environment: env,
    );
    final built = buildEngine(bundle: bundle, home: home, environment: env, providers: const {});
    final folder = await built.engine.prepare(home);
    expect(await built.engine.execute(folder), RunStatus.succeeded);

    final wsAlpha = '${folder.path}/ws/alpha';
    final wsBeta = '${folder.path}/ws/beta';
    expect(File('$wsAlpha/.git').existsSync(), isTrue);
    expect(File('$wsBeta/.git').existsSync(), isTrue);
    expect(Directory(wsAlpha).parent.path, Directory(wsBeta).parent.path);

    final branch = 'gantry/${folder.runId}';
    expect(await git.run(['rev-parse', '--abbrev-ref', 'HEAD'], cwd: wsAlpha), branch);
    expect(await git.run(['rev-parse', '--abbrev-ref', 'HEAD'], cwd: wsBeta), branch);
    expect(await git.revParse(wsAlpha, 'HEAD'), await git.revParse('$home/repos/alpha', 'origin/main'));
    expect(await git.revParse(wsBeta, 'HEAD'), await git.revParse('$home/repos/beta', 'origin/master'));

    final artifacts = folder.readArtifacts();
    expect(artifacts['targetBranches'], {'alpha': 'main', 'beta': 'master'});
    expect((artifacts['baseCommits'] as Map).keys, containsAll(['alpha', 'beta']));

    final envJson = jsonDecode(File('${folder.path}/env.json').readAsStringSync()) as Map<String, dynamic>;
    final projects = envJson['projects'] as Map<String, dynamic>;
    expect((projects['alpha'] as Map)['targetBranch'], 'main');
    expect((projects['beta'] as Map)['targetBranch'], 'master');

    final sandbox = built.sandbox;
    expect(sandbox.projects, ['alpha', 'beta']);
    expect(await sandbox.changedFiles('alpha'), isEmpty);
    File('$wsAlpha/lib/new.dart').writeAsStringSync('// new\n');
    final changed = await sandbox.changedFiles('alpha');
    expect(changed.single.path, 'lib/new.dart');
    expect(changed.single.status, 'added');

    final baseline = await sandbox.baselineRoot('alpha');
    expect(File('$baseline/.git').existsSync(), isTrue);
    expect(File('${folder.path}/baseline/beta/.git').existsSync(), isTrue);
    expect(File('$baseline/lib/new.dart').existsSync(), isFalse);

    // Resume: a fresh engine reuses the existing worktrees.
    final again = buildEngine(bundle: bundle, home: home, environment: env, providers: const {});
    final reopened = await RunFolder.open(home, folder.runId, redactor: again.engine.redactor);
    expect(await again.engine.execute(reopened), RunStatus.succeeded);
    final reusedEvents = reopened
        .readEvents()
        .where((e) => e.data['reused'] == true)
        .map((e) => e.data['project']);
    expect(reusedEvents, containsAll(['alpha', 'beta']));
    expect(File('$wsAlpha/lib/new.dart').existsSync(), isTrue);
  });

  test('an explicit branch override wins over the remote HEAD', () async {
    final (bare, _) = await _remote(
      root,
      'over',
      'main',
      extraBranches: {
        'develop': {'dev.txt': 'dev\n'},
      },
    );
    final cache = RepoCache(home: '$root/home', git: git);
    final handle = await cache.ensure(
      ProjectSpec(name: 'over', repo: bare, branch: 'develop', stack: 'dart'),
    );
    expect(handle.targetBranch, 'develop');
    expect(handle.baseRef, 'origin/develop');
    expect(handle.branchFromOverride, isTrue);

    final plain = await cache.ensure(ProjectSpec(name: 'over', repo: bare, stack: 'dart'));
    expect(plain.targetBranch, 'main');
    expect(plain.branchFromOverride, isFalse);

    await expectLater(
      cache.ensure(ProjectSpec(name: 'over', repo: bare, branch: 'nope', stack: 'dart')),
      throwsA(isA<StateError>()),
    );
  });

  test('defaultBranch recovers via set-head when origin/HEAD is missing', () async {
    final (bare, _) = await _remote(root, 'legacy', 'master');
    final dir = '$root/cache/legacy';
    await git.clone(bare, dir);
    expect(await git.defaultBranch(dir), 'master');
    await git.run(['remote', 'set-head', 'origin', '-d'], cwd: dir);
    expect((await git.raw(['symbolic-ref', 'refs/remotes/origin/HEAD'], cwd: dir)).isSuccess, isFalse);
    expect(await git.defaultBranch(dir), 'master');
  });

  test('mergeDryRun reports clean vs conflict without moving refs; commitAll and changedFiles', () async {
    final (bare, seed) = await _remote(root, 'merge', 'main', files: {'a.txt': 'one\n'});
    final cache = '$root/cache/merge';
    await git.clone(bare, cache);
    final base = await git.revParse(cache, 'origin/main');
    final wt = '$root/wt/merge';
    await git.worktreeAdd(cache, wt, newBranch: 'gantry/t1', baseRef: base);

    expect(await git.commitAll(wt, 'nothing'), isFalse);
    File('$wt/a.txt').writeAsStringSync('feature\n');
    expect(await git.commitAll(wt, 'feature'), isTrue);
    File('$wt/b.txt').writeAsStringSync('new\n');
    final changed = await git.changedFiles(wt, base);
    expect([for (final c in changed) '${c.status} ${c.path}'], ['modified a.txt', 'added b.txt']);
    File('$wt/b.txt').deleteSync();

    final refsBefore = await git.run(['for-each-ref'], cwd: cache);
    final clean = await git.mergeDryRun(cache, 'gantry/t1', 'main');
    expect(clean.clean, isTrue);
    expect(clean.fastForwardPossible, isTrue);
    expect(await git.run(['for-each-ref'], cwd: cache), refsBefore);

    File('$seed/a.txt').writeAsStringSync('upstream\n');
    await _git(['commit', '-q', '-am', 'upstream'], seed);
    await _git(['push', '-q', 'origin', 'main'], seed);
    await git.fetch(cache);

    final refs2 = await git.run(['for-each-ref'], cwd: cache);
    final conflict = await git.mergeDryRun(cache, 'gantry/t1', 'main');
    expect(conflict.clean, isFalse);
    expect(conflict.fastForwardPossible, isFalse);
    expect(conflict.conflictFiles, ['a.txt']);
    expect(await git.run(['for-each-ref'], cwd: cache), refs2);
    expect(await git.run(['worktree', 'list'], cwd: cache), isNot(contains('gantry_merge_')));
  });

  test('commitPaths commits only applier paths; lock drift and generated files stay uncommitted and are reported', () async {
    final (bare, _) = await _remote(
      root,
      'scoped',
      'main',
      files: {'pubspec.yaml': _pubspec, 'pubspec.lock': 'packages: {}\n', 'lib/a.dart': '// a\n'},
    );
    final cache = '$root/cache/scoped';
    await git.clone(bare, cache);
    final base = await git.revParse(cache, 'origin/main');
    final wt = '$root/wt/scoped';
    await git.worktreeAdd(cache, wt, newBranch: 'gantry/t2', baseRef: base);

    File('$wt/lib/a.dart').writeAsStringSync('// a changed\n');
    File('$wt/lib/new.dart').writeAsStringSync('// new\n');
    File('$wt/pubspec.lock').writeAsStringSync('packages: {drift: 1}\n');
    _writeFiles(wt, {'.dart_tool/package_config.json': '{"big": true}\n'});

    final result = await git.commitPaths(wt, 'gantry: WP 1', ['lib/a.dart', './lib/new.dart']);
    expect(result.committed, isTrue);
    expect(result.staged, ['lib/a.dart', 'lib/new.dart']);
    final names = await git.run(['show', '--name-only', '--format=', 'HEAD'], cwd: wt);
    expect(_nonEmptyLines(names), ['lib/a.dart', 'lib/new.dart']);
    expect(result.otherChanges, ['.dart_tool/package_config.json', 'pubspec.lock']);
    expect(await git.showFile(cache, 'gantry/t2', 'pubspec.lock'), isNot(contains('drift')));
    expect(await git.showFile(cache, 'gantry/t2', '.dart_tool/package_config.json'), isNull);
    expect(File('$wt/pubspec.lock').readAsStringSync(), contains('drift'));

    final again = await git.commitPaths(wt, 'gantry: WP 2', ['lib/a.dart']);
    expect(again.committed, isFalse);
    expect(again.otherChanges, contains('pubspec.lock'));
  });

  test('deleteFiles: in scope deletes and commits; manual or out-of-scope deletions are refused; missing is reported', () async {
    final (bare, _) = await _remote(
      root,
      'del',
      'main',
      files: {
        'pubspec.yaml': _pubspec,
        'lib/old.dart': '// old\n',
        'lib/config.dart': '// manual\n',
        'tool/x.dart': '// tool\n',
      },
    );
    final cache = '$root/cache/del';
    await git.clone(bare, cache);
    final base = await git.revParse(cache, 'origin/main');
    final wt = '$root/wt/del';
    await git.worktreeAdd(cache, wt, newBranch: 'gantry/t3', baseRef: base);

    final workspace = WorkspaceConfig(
      file: 'workspace.yaml',
      name: 'w',
      projects: [ProjectSpec(name: 'del', repo: bare, stack: 'dart', writeScopes: const ['lib'])],
      manualFiles: const ['config.dart'],
    );
    const stack = StackProfile(
      stack: 'dart',
      toolchain: 'dart',
      manifest: 'pubspec.yaml',
      writeExtensions: ['.dart'],
      sourceFile: 'test:dart',
    );
    final applier = Applier(workspace: workspace, stacks: const {'dart': stack}, projectRootOf: (_) => wt);
    final report = await applier.apply(
      const [GeneratedFile(fileName: 'del/lib/fresh.dart', code: '// fresh\n')],
      deleteFiles: const [
        'del/lib/old.dart',
        'del/lib/config.dart',
        'del/tool/x.dart',
        'del/pubspec.yaml',
        'del/lib/gone.dart',
      ],
    );

    expect(report.deleted, ['del/lib/old.dart']);
    expect(report.missingDeletes, ['del/lib/gone.dart']);
    expect(report.skipped.map((s) => s.path), ['del/lib/config.dart', 'del/tool/x.dart', 'del/pubspec.yaml']);
    expect(report.skipped.every((s) => s.reason.startsWith('delete refused')), isTrue);
    expect(File('$wt/lib/old.dart').existsSync(), isFalse);
    expect(File('$wt/lib/config.dart').existsSync(), isTrue);
    expect(File('$wt/tool/x.dart').existsSync(), isTrue);
    expect(File('$wt/pubspec.yaml').existsSync(), isTrue);
    expect(report.touchedProjects, {'del'});
    expect(report.pathsByProject['del'], ['lib/fresh.dart', 'lib/old.dart']);

    final result = await git.commitPaths(wt, 'gantry: WP 3', report.pathsByProject['del']!);
    expect(result.committed, isTrue);
    expect(result.otherChanges, isEmpty);
    expect(await git.showFile(cache, 'gantry/t3', 'lib/old.dart'), isNull);
    expect(await git.showFile(cache, 'gantry/t3', 'lib/fresh.dart'), contains('fresh'));
    expect(await git.showFile(cache, 'gantry/t3', 'lib/config.dart'), contains('manual'));
  });

  test('the shared preamble carries the doc-comment rule', () {
    const rule = 'In Dart doc comments never write angle-bracket text; use backticks.';
    expect(kDocCommentRule, rule);
    expect(kGantryPreamble, contains(rule));
    expect(const ImplementPart().systemInstructions, contains(rule));
    expect(const DerivePart().systemInstructions, contains(rule));
  });

  group('ToolchainResolver', () {
    final machine = MachineConfig(
      file: 'machine.yaml',
      name: 't',
      home: '/tmp/h',
      toolchains: const {'dart': ToolchainSpec(name: 'dart', cmd: 'fvm dart')},
      pathDirs: const ['/opt/tools/bin'],
    );

    test('placeholders resolve; unknown placeholders are errors', () {
      final resolver = ToolchainResolver(machine, parentEnvironment: const {});
      final r = resolver.resolveCommand('{dart} analyze --fatal-infos');
      expect(r.command, 'fvm dart analyze --fatal-infos');
      expect(r.usesFvm, isTrue);
      expect(r.toolchains, ['dart']);
      expect(() => resolver.resolveCommand('{npx} tsc'), throwsA(isA<UnknownToolchainException>()));
    });

    test('the environment never inherits PATH', () {
      final resolver = ToolchainResolver(
        machine,
        parentEnvironment: const {
          'PATH': '/evil/bin',
          'HOME': '/home/f',
          'PUB_CACHE': '/pc',
          'SECRET_KEY': 'x',
        },
      );
      final env = resolver.buildEnvironment();
      expect(env['PATH'], '/opt/tools/bin:/usr/local/bin:/usr/bin:/bin');
      expect(env['HOME'], '/home/f');
      expect(env['PUB_CACHE'], '/pc');
      expect(env['CI'], 'true');
      expect(env['LANG'], 'C.UTF-8');
      expect(env.containsKey('FVM_CACHE_PATH'), isFalse);
      expect(env.containsKey('SECRET_KEY'), isFalse);
    });

    test('versions parse and SDK constraints compare', () {
      expect(ToolchainResolver.parseVersion('Dart SDK version: 3.12.2 (stable) on "macos_arm64"'), '3.12.2');
      expect(
        ToolchainResolver.parseVersion('Flutter 3.40.0 • channel stable\nTools • Dart 3.12.1'),
        '3.12.1',
      );
      expect(ToolchainResolver.checkSdk('^3.12.2', '3.12.5').satisfied, isTrue);
      expect(ToolchainResolver.checkSdk('^3.12.2', '3.11.0').satisfied, isFalse);
      expect(ToolchainResolver.checkSdk('^3.12.2', '4.0.0').satisfied, isFalse);
      expect(ToolchainResolver.checkSdk('>=3.0.0 <4.0.0', '3.5.1').satisfied, isTrue);
      expect(ToolchainResolver.checkSdk('>=3.0.0 <4.0.0', '4.1.0').satisfied, isFalse);
      expect(ToolchainResolver.checkSdk(null, '3.5.1').satisfied, isNull);
    });
  });

  test('allowlist warns for capture commands and allows them only after consent', () {
    final allowlist = CommandAllowlist(
      stackCommands: {'fvm dart analyze --fatal-infos'},
      consentCommands: const [
        ConsentCommand(
          command: './tool/shot.sh',
          file: 'hello.run.yaml',
          keyPath: 'steps[0].capture.command',
        ),
      ],
    );
    final warnings = allowlist.warnings();
    expect(warnings.single.severity, IssueSeverity.warning);
    expect(warnings.single.keyPath, 'steps[0].capture.command');
    expect(allowlist.needsConsent, isTrue);
    expect(allowlist.isAllowed('fvm dart analyze --fatal-infos'), isTrue);
    expect(allowlist.isAllowed('./tool/shot.sh'), isFalse);
    allowlist.accept();
    expect(allowlist.isAllowed('./tool/shot.sh'), isTrue);
    expect(allowlist.isAllowed('rm -rf /'), isFalse);
  });

  group('LocalRunner', () {
    final allowlist = CommandAllowlist(stackCommands: {'sleep 5', 'echo hi'});

    RunnerJob job(List<String> commands, {Duration timeout = const Duration(seconds: 20)}) => RunnerJob(
      runId: 'r',
      jobId: 'j',
      project: 'p',
      workingDirectory: root,
      commands: commands,
      env: const {'PATH': '/usr/bin:/bin'},
      timeout: timeout,
    );

    test('timeout, not allowlisted and passed', () async {
      final local = LocalRunner(allowlist: allowlist);
      expect(local.id, 'local');

      final timedOut = await local.run(job(['sleep 5'], timeout: const Duration(seconds: 1)), CancelToken());
      expect(timedOut.status, RunnerStatus.timeout);

      final refused = await local.run(job(['touch evil.txt']), CancelToken());
      expect(refused.status, RunnerStatus.envFailure);
      expect(File('$root/evil.txt').existsSync(), isFalse);

      final passed = await local.run(job(['echo hi']), CancelToken());
      expect(passed.status, RunnerStatus.passed);
      expect(passed.log, contains('hi'));
    });
  });

  group('doctor', () {
    test('checkPubspec flags a dependencies list and YAML syntax errors with line info', () {
      final problems = checkPubspec('name: x\ndependencies:\n  - http\n');
      expect(problems.single.keyPath, 'dependencies');
      final syntax = checkPubspec('name: x\nenvironment: [unclosed\n');
      expect(syntax.single.message, contains('line'));
      expect(checkPubspec(_pubspec), isEmpty);
      expect(
        checkPackageJson('{"name": "x", "dependencies": {"react": 18}}').single.keyPath,
        'dependencies.react',
      );
    });

    test('an invalid pubspec is a FAIL and its toolchain check is skipped', () async {
      final (bare, _) = await _remote(
        root,
        'bad',
        'main',
        files: {
          'pubspec.yaml': 'name: bad\nenvironment:\n  sdk: ^3.0.0\ndependencies:\n  - http\n',
          'lib/a.dart': '// a\n',
        },
      );
      final cfg = '$root/config';
      _writeFiles(cfg, {
        'workspaces/w/workspace.yaml':
            '''
gantry: 0
workspace: w
projects:
  - name: bad
    repo: "$bare"
    stack: dart
    scopes:
      write: [lib]
''',
      });
      final machine = MachineConfig(
        file: 'machine.yaml',
        name: 't',
        home: '$root/home',
        pathDirs: const ['/opt/homebrew/bin'],
      );
      final doctor = Doctor(
        configRoot: cfg,
        machine: machine,
        home: '$root/home',
        environment: _homeEnv(root),
      );
      final report = await doctor.run();
      expect(
        report.rows.any(
          (r) => r.level == DoctorLevel.fail && r.detail.contains('manifest bad/pubspec.yaml: dependencies:'),
        ),
        isTrue,
        reason: report.format(),
      );
      expect(
        report.rows.any((r) => r.level == DoctorLevel.info && r.detail == 'skipped: manifest invalid'),
        isTrue,
      );
      expect(report.rows.where((r) => r.check == 'w/bad' && r.detail.contains('toolchain')), isEmpty);
      expect(report.hasFail, isTrue);
    });

    test('--gates runs every level except integration: red unit is WARN with test names, missing unit is INFO',
        () async {
      final (redRepo, _) = await _remote(
        root,
        'redunit',
        'main',
        files: {'pubspec.yaml': _pubspec, 'lib/a.dart': '// a\n', 'tool/unit.sh': _unitScript},
      );
      final (plainRepo, _) = await _remote(
        root,
        'plain',
        'main',
        files: {'pubspec.yaml': _pubspec, 'lib/b.dart': '// b\n'},
      );
      final cfg = '$root/config';
      _writeFiles(cfg, {
        'workspaces/w/workspace.yaml':
            '''
gantry: 0
workspace: w
projects:
  - name: redunit
    repo: "$redRepo"
    stack: fake
    scopes:
      write: [lib]
  - name: plain
    repo: "$plainRepo"
    stack: nounit
    scopes:
      write: [lib]
''',
      });
      const fake = StackProfile(
        stack: 'fake',
        toolchain: 'sh',
        manifest: 'pubspec.yaml',
        gates: {'static': 'true', 'unit': 'sh tool/unit.sh', 'integration': 'echo integration-ran; exit 1'},
        sourceFile: 'test:fake',
      );
      const nounit = StackProfile(
        stack: 'nounit',
        toolchain: 'sh',
        manifest: 'pubspec.yaml',
        gates: {'static': 'true'},
        sourceFile: 'test:nounit',
      );
      final machine = MachineConfig(
        file: 'machine.yaml',
        name: 't',
        home: '$root/home',
        pathDirs: const ['/opt/homebrew/bin'],
        toolchains: const {'sh': ToolchainSpec(name: 'sh', cmd: 'sh')},
      );
      final doctor = Doctor(
        configRoot: cfg,
        machine: machine,
        home: '$root/home',
        environment: _homeEnv(root),
        stacks: const {'fake': fake, 'nounit': nounit},
      );
      final report = await doctor.run(gates: true);
      final reason = report.format();

      expect(
        report.rows.any(
          (r) => r.check == 'w/redunit' && r.level == DoctorLevel.ok && r.detail.startsWith('static gate passed'),
        ),
        isTrue,
        reason: reason,
      );
      final unit = report.rows.where((r) => r.check == 'w/redunit' && r.detail.contains('unit gate')).toList();
      expect(unit, hasLength(1), reason: reason);
      expect(unit.single.level, DoctorLevel.warn, reason: reason);
      expect(unit.single.detail, contains('2 failing test(s)'));
      expect(unit.single.detail, contains('redunit/test/a_test.dart: greets 2 people'));
      expect(unit.single.detail, contains('redunit/test/a_test.dart: greets 3 people'));

      expect(report.rows.where((r) => r.detail.contains('integration')), isEmpty, reason: reason);

      expect(
        report.rows.any(
          (r) => r.check == 'w/plain' && r.level == DoctorLevel.info && r.detail == 'stack nounit has no unit gate',
        ),
        isTrue,
        reason: reason,
      );
      expect(
        report.rows.any(
          (r) => r.check == 'w/plain' && r.level == DoctorLevel.ok && r.detail.startsWith('static gate passed'),
        ),
        isTrue,
        reason: reason,
      );
      expect(
        report.rows.where((r) => (r.check == 'w/redunit' || r.check == 'w/plain') && r.level == DoctorLevel.fail),
        isEmpty,
        reason: reason,
      );
    });
  });
}
