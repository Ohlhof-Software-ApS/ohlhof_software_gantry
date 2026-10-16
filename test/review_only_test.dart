import 'dart:convert';
import 'dart:io';

import 'package:ohlhof_software_ai_core/workspace.dart' show ShellRunner;
import 'package:ohlhof_software_gantry/gantry.dart';
import 'package:test/test.dart';

import 'support/fake_provider.dart';

const _env = {'GANTRY_TEST_KEY': 'test-key-not-real-review-only'};

String _machine(String home) => '''
gantry: 0
name: test
home: "$home"
providers:
  claude:
    kind: anthropic
    keyEnv: GANTRY_TEST_KEY
  rival:
    kind: anthropic
    keyEnv: GANTRY_TEST_KEY
toolchains:
  dart: fvm dart
prices:
  claude-opus-5-5: {in: 4, out: 20}
  rival-model: {in: 1, out: 2}
''';

const _workspace = '''
gantry: 0
workspace: hello
projects:
  - name: hello_pkg
    repo: /tmp/gantry-review-only-test.git
    stack: dart
    scopes:
      write: [lib, test]
manualFiles: [pubspec.yaml]
''';

const _run = '''
gantry: 0
run: review only test
intent: Greet people.
workspace: hello
routing:
  default: "claude:claude-opus-5-5"
decisions:
  - {id: d1, text: Greet people by name.}
steps:
  - implement: {}
  - gate:
      levels: [static]
  - review: {}
  - report
''';

const _base = "/// Greets.\nString greeting(String name) => 'Hello, \$name!';\n";
const _wp1 = "/// Greets.\nString greeting(String name) => 'Hi from WP1, \$name!';\n";
const _wp201 = "/// Greets.\nString greeting(String name) => 'Fixed by WP201, \$name!';\n";

const Map<String, Object?> _mapper = {
  'findings': <Object?>[],
  'assumptionsAboutOtherModules': <Object?>[],
  'summary': 'reviewed',
};

const Map<String, Object?> _reducer = {
  'verdict': 'one major gap',
  'passed': 0,
  'seamConflicts': <Object?>[],
  'followUpWorkPackages': [
    {
      'index': 1,
      'title': '[major] handle blank names',
      'goal': 'g',
      'deliverable': 'd',
      'files': ['hello_pkg/lib/src/greeting.dart'],
      'hubFiles': <Object?>[],
      'details': 'details',
      'manualTasks': <Object?>[],
    },
  ],
  'manualTasksToVerify': <Object?>[],
  'lessonCandidates': <Object?>[],
};

String _git(String dir, List<String> args) {
  final r = Process.runSync('git', [
    '-c',
    'user.name=Test',
    '-c',
    'user.email=test@example.com',
    '-c',
    'commit.gpgsign=false',
    '-c',
    'init.defaultBranch=main',
    ...args,
  ], workingDirectory: dir);
  if (r.exitCode != 0) fail('git ${args.join(' ')} failed in $dir: ${r.stderr}');
  return '${r.stdout}'.trim();
}

void _write(String path, String content) {
  final f = File(path);
  f.parent.createSync(recursive: true);
  f.writeAsStringSync(content);
}

typedef _Finished = ({RunFolder run, String repo, String base, String wp1, String? wp201});

void main() {
  late Directory tmp;
  late String root;
  late String home;
  late ConfigBundle bundle;
  late GitClient git;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('gantry_review_only_');
    root = tmp.resolveSymbolicLinksSync();
    home = '$root/home';
    _write('$root/config/machine/machine.yaml', _machine(home));
    _write('$root/config/workspaces/hello/workspace.yaml', _workspace);
    _write('$root/config/workspaces/hello/runs/ro.run.yaml', _run);
    bundle = await ConfigBundle.load(
      configRoot: '$root/config',
      runFile: '$root/config/workspaces/hello/runs/ro.run.yaml',
      environment: _env,
    );
    final userHome = Platform.environment['HOME'];
    git = GitClient(const ShellRunner(), {
      'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
      'HOME': ?userHome,
    });
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  Future<_Finished> finishedRun({bool withFix = true, bool storePreFix = false}) async {
    final run = await RunFolder.create(home: home, workspace: 'hello', run: 'review only test');
    final repo = '$home/repos/hello_pkg';
    _write('$repo/pubspec.yaml', 'name: hello_pkg\n');
    _write('$repo/lib/src/greeting.dart', _base);
    _git(repo, ['init', '-q']);
    _git(repo, ['add', '-A']);
    _git(repo, ['commit', '-q', '-m', 'base']);
    final base = _git(repo, ['rev-parse', 'HEAD']);
    _git(repo, ['checkout', '-q', '-b', 'gantry/${run.runId}']);
    _write('$repo/lib/src/greeting.dart', _wp1);
    _git(repo, ['commit', '-q', '-am', 'gantry(${run.runId}): WP 1 x']);
    final wp1 = _git(repo, ['rev-parse', 'HEAD']);
    String? wp201;
    if (withFix) {
      _write('$repo/lib/src/greeting.dart', _wp201);
      _git(repo, ['commit', '-q', '-am', 'gantry(${run.runId}): WP 201 y']);
      wp201 = _git(repo, ['rev-parse', 'HEAD']);
    }
    _git(repo, ['checkout', '-q', 'main']);
    run.writeState(RunState.fresh(runId: run.runId)..status = RunStatus.needsChanges);
    run.writeArtifacts({
      'baseCommits': {'hello_pkg': base},
      'touchedProjects': ['hello_pkg'],
      'finalGates': <Object?>[],
      'finalGatesRed': false,
      'review': {'passed': false, 'file': 'review.md'},
      if (storePreFix) ReviewStep.preFixCommitsKey: {'hello_pkg': wp1},
    });
    run.writeText('review.md', '# Review — original\n');
    return (run: run, repo: repo, base: base, wp1: wp1, wp201: wp201);
  }

  const route = RouteSpec(role: 'review', providerId: 'rival', model: 'rival-model');

  test('review-only on HEAD writes review-label.md/.json, runs no fix WP and leaves the run unchanged', () async {
    final f = await finishedRun();
    final run = f.run;
    final stateBefore = File(run.statePath).readAsBytesSync();
    final artifactsBefore = File(run.artifactsPath).readAsBytesSync();
    final reviewBefore = File('${run.path}/review.md').readAsBytesSync();
    final branchBefore = _git(f.repo, ['rev-parse', 'gantry/${run.runId}']);
    final fake = FakeProvider('rival', [_mapper, _reducer]);

    final result = await runReviewOnly(
      bundle: bundle,
      run: run,
      git: git,
      home: home,
      route: route,
      providers: {'rival': fake, 'claude': FakeProvider('claude', const [])},
      environment: _env,
    );

    final label = reviewOnlyLabel(route.label);
    expect(label, 'rival_rival-model');
    expect(result.jsonPath, '${run.path}/review-$label.json');
    expect(result.mdPath, '${run.path}/review-$label.md');
    expect(File(result.jsonPath).existsSync(), isTrue);
    expect(File(result.mdPath).existsSync(), isTrue);
    expect(result.passed, isFalse);
    expect(result.calls, 2);
    expect(result.commits, {'hello_pkg': f.wp201});

    final json = jsonDecode(File(result.jsonPath).readAsStringSync()) as Map;
    expect(json['beforeFix'], isFalse);
    expect(json['passed'], isFalse);
    expect(json['commits'], {'hello_pkg': f.wp201});
    final review = json['review'] as Map;
    expect(review['coverage'], isA<List>());
    expect(review['fixes'] as List, isEmpty);
    final cost = json['cost'] as Map;
    expect(cost['calls'], 2);
    expect(cost['usd'], isA<num>());
    final md = File(result.mdPath).readAsStringSync();
    expect(md, contains('## Decision coverage'));
    expect(md, contains('d1'));
    expect(md, contains('run unchanged'));

    expect(fake.requests, hasLength(2));
    expect(fake.requests.first.part, isA<ReviewMapPart>());
    expect(fake.requests.last.part, isA<ReviewReducePart>());
    expect(fake.requests.every((r) => r.model == 'rival-model'), isTrue);
    final greeting = fake.requests.first.files.firstWhere((x) => x.path == 'hello_pkg/lib/src/greeting.dart');
    expect(greeting.content, contains('Fixed by WP201'));

    expect(File(run.statePath).readAsBytesSync(), stateBefore);
    expect(File(run.artifactsPath).readAsBytesSync(), artifactsBefore);
    expect(File('${run.path}/review.md').readAsBytesSync(), reviewBefore);
    expect(_git(f.repo, ['rev-parse', 'gantry/${run.runId}']), branchBefore);
    final worktrees = _git(f.repo, ['worktree', 'list', '--porcelain'])
        .split('\n')
        .where((l) => l.startsWith('worktree '))
        .toList();
    expect(worktrees, hasLength(1));
  });

  test('review-only --before-fix reviews the stored pre-fix commits and names the files -before-fix', () async {
    final f = await finishedRun(storePreFix: true);
    final fake = FakeProvider('rival', [_mapper, _reducer]);

    final result = await runReviewOnly(
      bundle: bundle,
      run: f.run,
      git: git,
      home: home,
      route: route,
      beforeFix: true,
      providers: {'rival': fake},
      environment: _env,
    );

    final label = reviewOnlyLabel(route.label);
    expect(result.jsonPath, '${f.run.path}/review-$label-before-fix.json');
    expect(result.mdPath, '${f.run.path}/review-$label-before-fix.md');
    expect(File(result.jsonPath).existsSync(), isTrue);
    final json = jsonDecode(File(result.jsonPath).readAsStringSync()) as Map;
    expect(json['beforeFix'], isTrue);
    expect(json['commits'], {'hello_pkg': f.wp1});
    final greeting = fake.requests.first.files.firstWhere((x) => x.path == 'hello_pkg/lib/src/greeting.dart');
    expect(greeting.content, contains('Hi from WP1'));
    expect(greeting.content, isNot(contains('Fixed by WP201')));
  });

  test('review-only --before-fix without a pre-fix record or WP 2xx commit is refused', () async {
    final f = await finishedRun(withFix: false);
    final fake = FakeProvider('rival', [_mapper, _reducer]);

    await expectLater(
      runReviewOnly(
        bundle: bundle,
        run: f.run,
        git: git,
        home: home,
        route: route,
        beforeFix: true,
        providers: {'rival': fake},
        environment: _env,
      ),
      throwsA(predicate((e) => '$e'.contains('no pre-fix record'))),
    );
    expect(fake.requests, isEmpty);
    final outputs = Directory(f.run.path)
        .listSync()
        .where((e) => e.path.split('/').last.startsWith('review-'))
        .toList();
    expect(outputs, isEmpty);
  });
}
