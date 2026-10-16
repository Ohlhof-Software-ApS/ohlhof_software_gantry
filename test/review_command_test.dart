import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ohlhof_software_ai_core/providers.dart' show StructuredProvider;
import 'package:ohlhof_software_gantry/gantry.dart';
import 'package:test/test.dart';

import 'support/fake_provider.dart';

class _Capture {
  _Capture() {
    _done = _controller.stream.forEach(_bytes.addAll);
    sink = IOSink(_controller.sink);
  }

  final StreamController<List<int>> _controller = StreamController<List<int>>();
  final List<int> _bytes = <int>[];
  late final IOSink sink;
  late final Future<void> _done;

  Future<String> text() async {
    await sink.close();
    await _done;
    return utf8.decode(_bytes, allowMalformed: true);
  }
}

Future<String> _git(String dir, List<String> args) async {
  final r = await Process.run('git', [
    '-c',
    'user.name=Test',
    '-c',
    'user.email=test@example.com',
    '-c',
    'commit.gpgsign=false',
    ...args,
  ], workingDirectory: dir);
  if (r.exitCode != 0) throw StateError('git ${args.join(' ')} failed: ${r.stderr}${r.stdout}');
  return '${r.stdout}'.trim();
}

const Map<String, Object?> _mapJson = {
  'findings': <Object?>[],
  'assumptions': <Object?>[],
  'summary': 'The change looks fine.',
  'decisionContributions': <Object?>[],
};

const Map<String, Object?> _reduceJson = {
  'passed': 1,
  'verdict': 'Fine.',
  'seamConflicts': <Object?>[],
  'followUpWorkPackages': <Object?>[],
  'manualTasksToVerify': <Object?>[],
  'lessonCandidates': <Object?>[],
  'coverage': <Object?>[],
  'followUpStatus': <Object?>[],
  'notes': <Object?>[],
};

void main() {
  late Directory root;
  late String home;
  late String cfg;
  late String machinePath;
  late String repo;
  late String runDir;
  late String base;
  late String preFix;
  late String head;
  const runId = '2026-01-01_1200_ws_rv';
  const route = 'fake:model-b';
  const label = 'fake_model-b';

  List<String> global() => ['--home', home, '--machine', machinePath, '--config-root', cfg];

  List<String> listing() => [
    for (final e in Directory(runDir).listSync()) e.uri.pathSegments.where((s) => s.isNotEmpty).last,
  ]..sort();

  Future<String> branchHead() => _git(repo, ['rev-parse', 'refs/heads/gantry/$runId']);

  setUp(() async {
    root = Directory.systemTemp.createTempSync('gantry_review_cmd_');
    home = '${root.path}/home';
    cfg = '${root.path}/cfg';
    machinePath = '$cfg/machine/machine.yaml';
    repo = '$home/repos/app';
    runDir = '$home/runs/$runId';

    Directory(repo).createSync(recursive: true);
    await _git(repo, ['init', '-q']);
    File('$repo/pubspec.yaml').writeAsStringSync('name: app\nenvironment:\n  sdk: ^3.5.0\n');
    Directory('$repo/lib').createSync();
    File('$repo/lib/greeting.dart').writeAsStringSync("/// Greets.\nString greet() => 'hi';\n");
    await _git(repo, ['add', '-A']);
    await _git(repo, ['commit', '-q', '-m', 'base']);
    base = await _git(repo, ['rev-parse', 'HEAD']);
    await _git(repo, ['checkout', '-q', '-b', 'gantry/$runId']);
    File('$repo/lib/greeting.dart').writeAsStringSync("/// Greets.\nString greet() => 'hello';\n");
    await _git(repo, ['commit', '-q', '-am', 'gantry($runId): WP 1 Change the greeting']);
    preFix = await _git(repo, ['rev-parse', 'HEAD']);
    File('$repo/lib/greeting.dart').writeAsStringSync("/// Greets people.\nString greet() => 'hello';\n");
    await _git(repo, ['commit', '-q', '-am', 'gantry($runId): WP 201 [major] Fix the doc comment']);
    head = await _git(repo, ['rev-parse', 'HEAD']);
    await _git(repo, ['checkout', '-q', '--detach', base]);

    Directory('$cfg/machine').createSync(recursive: true);
    File(machinePath).writeAsStringSync(
      'gantry: 0\n'
      'name: test\n'
      'home: $home\n'
      'providers:\n'
      '  fake:\n'
      '    kind: anthropic\n'
      '    keyEnv: GANTRY_REVIEW_CMD_TEST_KEY\n'
      'toolchains:\n'
      '  dart: dart\n',
    );
    Directory('$cfg/workspaces/ws').createSync(recursive: true);
    File('$cfg/workspaces/ws/workspace.yaml').writeAsStringSync(
      'gantry: 0\n'
      'name: ws\n'
      'workspace: ws\n'
      'projects:\n'
      '  - name: app\n'
      '    repo: $repo\n'
      '    stack: dart\n',
    );
    const runYaml =
        'gantry: 0\n'
        'run: rv\n'
        'intent: Change the greeting.\n'
        'workspace: ws\n'
        'routing:\n'
        '  default: fake:model-a\n'
        'steps:\n'
        '  - review\n';
    final liveRunFile = '$cfg/runs/rv.run.yaml';
    Directory('$cfg/runs').createSync(recursive: true);
    // The live run file is broken on purpose: the command must load the frozen copy of the run folder.
    File(liveRunFile).writeAsStringSync('this: [is not valid yaml\n');

    Directory(runDir).createSync(recursive: true);
    for (final sub in RunFolder.subfolders) {
      Directory('$runDir/$sub').createSync(recursive: true);
    }
    File('$runDir/run.yaml').writeAsStringSync(runYaml);
    final state = RunState.fresh(runId: runId)..status = RunStatus.succeeded;
    File('$runDir/state.json').writeAsStringSync(jsonEncode(state.toJson()));
    File('$runDir/artifacts.json').writeAsStringSync(
      jsonEncode({
        'baseCommits': {'app': base},
        'runBranch': 'gantry/$runId',
        'touchedProjects': ['app'],
        'finalGates': <Object?>[],
        'finalGatesRed': false,
        'reviewPreFixCommits': {'app': preFix},
        'review': {'passed': true, 'file': 'review.md'},
      }),
    );
    File('$runDir/origin.json').writeAsStringSync(
      jsonEncode({'runFile': liveRunFile, 'configRoot': cfg, 'machineFile': machinePath}),
    );
    File('$runDir/review.md').writeAsStringSync('# Review - original\n');
  });

  tearDown(() {
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  Map<String, String> frozenFiles() => {
    for (final n in ['state.json', 'artifacts.json', 'review.md', 'run.yaml']) n: File('$runDir/$n').readAsStringSync(),
  };

  test('gantry review writes review-label files and leaves the run unchanged', () async {
    final provider = FakeProvider('fake', [_mapJson, _reduceJson]);
    final before = frozenFiles();
    final headBefore = await branchHead();
    final out = _Capture();
    final err = _Capture();
    final code = await runCli(
      [...global(), 'review', runId, '--route', route],
      out: out.sink,
      err: err.sink,
      providers: <String, StructuredProvider>{'fake': provider},
    );
    final errText = await err.text();
    final outText = await out.text();
    expect(code, 0, reason: errText);
    expect(outText, contains('review-only of $runId on $route'));
    expect(reviewOnlyLabel(route), label);
    expect(File('$runDir/review-$label.md').existsSync(), isTrue);
    final jsonFile = File('$runDir/review-$label.json');
    expect(jsonFile.existsSync(), isTrue);
    final json = jsonDecode(jsonFile.readAsStringSync()) as Map<String, dynamic>;
    expect(json['beforeFix'], isFalse);
    expect((json['commits'] as Map)['app'], head);
    expect(json['route'], route);
    expect(provider.requests.length, 2);
    expect(provider.requests.every((r) => r.model == 'model-b'), isTrue);

    expect(frozenFiles(), before);
    expect(await branchHead(), headBefore);
    expect(File('$runDir/review-$label-before-fix.md').existsSync(), isFalse);
  });

  test('gantry review --before-fix reviews the pre-fix commit and writes the before-fix files', () async {
    final provider = FakeProvider('fake', [_mapJson, _reduceJson]);
    final before = frozenFiles();
    final headBefore = await branchHead();
    final err = _Capture();
    final out = _Capture();
    final code = await runCli(
      [...global(), 'review', runId, '--route', route, '--before-fix'],
      out: out.sink,
      err: err.sink,
      providers: <String, StructuredProvider>{'fake': provider},
    );
    final errText = await err.text();
    await out.text();
    expect(code, 0, reason: errText);
    expect(File('$runDir/review-$label-before-fix.md').existsSync(), isTrue);
    final jsonFile = File('$runDir/review-$label-before-fix.json');
    expect(jsonFile.existsSync(), isTrue);
    final json = jsonDecode(jsonFile.readAsStringSync()) as Map<String, dynamic>;
    expect(json['beforeFix'], isTrue);
    expect((json['commits'] as Map)['app'], preFix);
    expect(File('$runDir/review-$label.md').existsSync(), isFalse);

    expect(frozenFiles(), before);
    expect(await branchHead(), headBefore);
  });

  test('gantry review without --route is a usage error and writes nothing', () async {
    final provider = FakeProvider('fake', [_mapJson, _reduceJson]);
    final before = listing();
    final err = _Capture();
    final out = _Capture();
    final code = await runCli(
      [...global(), 'review', runId],
      out: out.sink,
      err: err.sink,
      providers: <String, StructuredProvider>{'fake': provider},
    );
    final errText = await err.text();
    await out.text();
    expect(code, isNot(0));
    expect(code, 64);
    expect(errText, contains('give --route'));
    expect(listing(), before);
    expect(provider.requests, isEmpty);
  });

  test('gantry review on an unknown run id fails with a clear message and writes nothing', () async {
    final provider = FakeProvider('fake', [_mapJson, _reduceJson]);
    final before = listing();
    final err = _Capture();
    final out = _Capture();
    final code = await runCli(
      [...global(), 'review', 'no-such-run', '--route', route],
      out: out.sink,
      err: err.sink,
      providers: <String, StructuredProvider>{'fake': provider},
    );
    final errText = await err.text();
    await out.text();
    expect(code, isNot(0));
    expect(errText, contains('run folder not found'));
    expect(Directory('$home/runs/no-such-run').existsSync(), isFalse);
    expect(listing(), before);
    expect(provider.requests, isEmpty);
  });
}
