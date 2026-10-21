@TestOn('mac-os || linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:ohlhof_software_ai_core/schema.dart';
import 'package:ohlhof_software_ai_core/workspace.dart';
import 'package:ohlhof_software_gantry/src/room/memory_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/room_actions.dart';
import 'package:ohlhof_software_gantry/src/room/room_models.dart';
import 'package:ohlhof_software_gantry/src/server/supervisor.dart'
    show resolveGantryBin, isCompiledGantryBinary, kDefaultGantryBin;
import 'package:test/test.dart';

class _FakeShell extends ShellRunner {
  _FakeShell() : super();

  final List<(String, List<String>, String)> calls = [];

  ShellResult Function(String executable, List<String> args)? script;

  @override
  Future<ShellResult> runProcess(
    String executable,
    List<String> args, {
    required String workingDirectory,
    Map<String, String> environment = const {},
    bool includeParentEnvironment = false,
    Duration timeout = ShellRunner.defaultTimeout,
    CancelSignal? cancel,
    void Function(String chunk)? onOutput,
  }) async {
    calls.add((executable, List<String>.of(args), workingDirectory));
    final s = script;
    if (s != null) return s(executable, args);
    return const ShellResult(exitCode: 0, output: 'ok', timedOut: false, cancelled: false, durationMs: 1);
  }
}

ShellResult _result(int code, String output) =>
    ShellResult(exitCode: code, output: output, timedOut: false, cancelled: false, durationMs: 1);

Map<String, Object?> _j(RoomAction a) => Map<String, Object?>.from(a.toJson());

String _id(RoomAction a) => '${_j(a)['id']}';

String _status(RoomAction a) => '${_j(a)['status']}';

List<String> _argv(RoomAction a) {
  Object? raw = _j(a)['argv'];
  if (raw is String) raw = jsonDecode(raw);
  return [for (final x in raw as List) '$x'];
}

bool _set(Object? v) => v != null && '$v'.isNotEmpty && '$v' != 'null';

Matcher _code(int code) => throwsA(isA<RoomActionException>().having((e) => e.statusCode, 'statusCode', code));

Matcher _refused(String needle) => throwsA(
  isA<RoomActionException>()
      .having((e) => e.statusCode, 'statusCode', 400)
      .having((e) => e.message, 'message', contains(needle)),
);

const _runId = '2025-01-01_1200_ws_r1';

const _runFile = 'workspaces/ws/runs/r.run.yaml';

void main() {
  late Directory tmp;
  late String root;
  late String home;
  late String cfg;
  late String repo;
  late _FakeShell shell;
  late RoomActions actions;

  void writeRun({String workspace = 'ws'}) {
    File('$home/runs/$_runId/run.yaml')
      ..createSync(recursive: true)
      ..writeAsStringSync('gantry: 0\nworkspace: $workspace\nrun: r1\n');
  }

  void writeWorkspace(List<(String, String)> projects) {
    final sb = StringBuffer('gantry: 0\nname: ws\nprojects:\n');
    for (final p in projects) {
      sb
        ..writeln('  - name: ${p.$1}')
        ..writeln('    repo: ${p.$2}')
        ..writeln('    stack: dart');
    }
    File('$cfg/workspaces/ws/workspace.yaml')
      ..createSync(recursive: true)
      ..writeAsStringSync(sb.toString());
  }

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_room_actions_');
    root = tmp.resolveSymbolicLinksSync();
    home = '$root/home';
    cfg = '$root/config';
    repo = '$root/repo';
    Directory(home).createSync(recursive: true);
    Directory(cfg).createSync(recursive: true);
    Directory(repo).createSync(recursive: true);
    shell = _FakeShell();
    actions = RoomActions(
      store: MemoryRoomStore(),
      home: home,
      configRoot: cfg,
      gantryBin: '/opt/gantry/bin/gantry',
      shell: shell,
      environment: const {'PATH': '/usr/bin:/bin'},
    );
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  test('propose stores the argv and never executes', () async {
    final a = await actions.propose(
      kind: 'answer',
      params: {'escalationId': '$_runId.e1', 'option': 'fix', 'text': 'go'},
    );
    expect(_status(a), ActionStatus.proposed);
    expect(_argv(a), [
      '/opt/gantry/bin/gantry', '--config-root', cfg, '--home', home,
      'answer', '$_runId.e1', '--option', 'fix', '--text', 'go',
    ]);
    expect(shell.calls, isEmpty);
  });

  test('a rejected action cannot be approved later', () async {
    final a = await actions.propose(kind: 'cancel', params: {'runId': _runId});
    final rejected = await actions.reject(_id(a));
    expect(_status(rejected), ActionStatus.rejected);
    await expectLater(actions.approve(_id(a)), _code(409));
    expect(shell.calls, isEmpty);
    final listed = await actions.list();
    expect(_status(listed.single), ActionStatus.rejected);
  });

  test('approve executes exactly the stored argv once and logs it', () async {
    shell.script = (_, _) => _result(3, 'boom');
    final a = await actions.propose(kind: 'validate', params: {'runFile': _runFile});
    final done = await actions.approve(_id(a));
    expect(shell.calls, hasLength(1));
    final call = shell.calls.single;
    expect([call.$1, ...call.$2], _argv(a));
    expect(call.$3, cfg);
    final j = _j(done);
    expect(j['status'], ActionStatus.executed);
    expect(_set(j['created']) || _set(j['proposedAt']), isTrue);
    expect(_set(j['approvedAt']), isTrue);
    expect(_set(j['executedAt']), isTrue);
    expect(j['exitCode'], 3);
    expect('${j['outputTail']}', contains('boom'));
    await expectLater(actions.approve(_id(a)), _code(409));
    expect(shell.calls, hasLength(1));
  });

  test('a long output is cut to a bounded tail', () async {
    shell.script = (_, _) => _result(0, 'x' * 10000);
    final a = await actions.propose(kind: 'run', params: {'runFile': 'r.run.yaml'});
    final done = await actions.approve(_id(a));
    final tail = '${_j(done)['outputTail']}';
    expect(tail, isNotEmpty);
    expect(tail.length, lessThanOrEqualTo(kActionOutputTailChars));
  });

  test('invalid kinds and params are rejected at propose; unknown ids are 404', () async {
    await expectLater(actions.propose(kind: 'deploy', params: const {}), _code(400));
    await expectLater(actions.propose(kind: 'answer', params: const {'text': 'x'}), _code(400));
    await expectLater(actions.propose(kind: 'answer', params: {'escalationId': '$_runId.e1'}), _code(400));
    await expectLater(actions.propose(kind: 'validate', params: const {'runFile': '../x.run.yaml'}), _code(400));
    await expectLater(actions.propose(kind: 'run', params: const {'runFile': '/abs/x.run.yaml'}), _code(400));
    await expectLater(actions.propose(kind: 'cancel', params: const {'runId': 'a..b'}), _code(400));
    await expectLater(actions.propose(kind: 'merge', params: const {'runId': _runId}), _code(400));
    await expectLater(actions.approve('999'), _code(404));
    await expectLater(actions.reject('nope'), _code(404));
    expect(await actions.list(), isEmpty);
    expect(shell.calls, isEmpty);
  });

  group('proposal definition', () {
    test('a validate proposal with runFile is accepted and nothing runs', () async {
      final a = await actions.propose(kind: 'validate', params: const {'runFile': _runFile});
      expect(_status(a), ActionStatus.proposed);
      expect((_j(a)['params'] as Map)['runFile'], _runFile);
      expect(shell.calls, isEmpty);
    });

    test('a validate proposal without runFile is refused with 400 naming runFile', () async {
      await expectLater(actions.propose(kind: 'validate', params: const {}), _refused('runFile'));
      await expectLater(actions.propose(kind: 'validate', params: const {'runFile': '  '}), _refused('runFile'));
      expect(await actions.list(), isEmpty);
      expect(shell.calls, isEmpty);
    });

    test('an undeclared parameter is refused naming it; empty unused fields are tolerated', () async {
      await expectLater(
        actions.propose(kind: 'validate', params: const {'runFile': _runFile, 'bogus': 'x'}),
        _refused('bogus'),
      );
      await expectLater(
        actions.propose(kind: 'cancel', params: const {'runId': _runId, 'runFile': _runFile}),
        _refused('runFile'),
      );
      final a = await actions.propose(
        kind: 'validate',
        params: const {'runFile': _runFile, 'runId': '', 'project': '', 'text': ' ', 'option': '', 'escalationId': ''},
      );
      expect(_status(a), ActionStatus.proposed);
    });

    test('kRoomActionKinds equals ActionKind.all and the definition keys', () {
      expect(kRoomActionKinds.toSet(), ActionKind.all.toSet());
      expect(kRoomActionKinds, kRoomActionSpecs.keys.toList());
      for (final e in kRoomActionSpecs.entries) {
        expect(e.value.kind, e.key);
      }
    });

    test('the generated schema lists every kind and every declared parameter', () {
      final schema = roomProposalProperty().toSchema(SchemaDialect.claude);
      final items = schema['items'] as Map;
      final props = items['properties'] as Map;
      final kind = props['kind'] as Map;
      expect((kind['enum'] as List).toSet(), {'answer', 'validate', 'run', 'cancel', 'merge'});
      for (final spec in kRoomActionSpecs.values) {
        for (final p in spec.params) {
          expect(props.containsKey(p.name), isTrue, reason: '${spec.kind}.${p.name}');
        }
      }
      expect(props.keys, containsAll(['runFile', 'escalationId', 'runId']));
      expect('${(props['runFile'] as Map)['description']}', allOf(contains('validate'), contains('run')));
      expect(() => roomProposalProperty().toSchema(SchemaDialect.gemini), returnsNormally);
      expect(() => roomProposalProperty().toSchema(SchemaDialect.openaiStrict), returnsNormally);
    });

    test('the help text names every kind and the runFile requirement of validate', () {
      final help = roomActionHelpText();
      for (final k in kRoomActionKinds) {
        expect(help, contains('- $k:'));
      }
      final validateLine = help.split('\n').firstWhere((l) => l.startsWith('- validate:'));
      expect(validateLine, contains('required: runFile'));
      expect(help, isNot(contains('<')));
    });

    test('proposalFromJson keeps the kind and only non-empty parameters', () {
      final p = proposalFromJson({'kind': 'validate', 'runFile': 'x.yaml', 'runId': ''});
      expect(p.kind, 'validate');
      expect(p.params, {'runFile': 'x.yaml'});
      final q = proposalFromJson({'kind': ' cancel ', 'runId': ' r1 ', 'n': 3, 'x': null});
      expect(q.kind, 'cancel');
      expect(q.params, {'runId': 'r1', 'n': '3'});
      expect(proposalFromJson(const {}).kind, '');
    });
  });

  test('a merge proposed with only runId resolves the developer repo from workspace.yaml', () async {
    writeRun();
    writeWorkspace([('pkg', repo)]);
    final a = await actions.propose(kind: 'merge', params: const {'runId': _runId});
    expect(_status(a), ActionStatus.proposed);
    expect('${(_j(a)['params'] as Map)['repoPath']}', repo);
    expect(_argv(a), ['git', 'merge', '--ff-only', 'gantry/$_runId']);
    expect(shell.calls, isEmpty);
  });

  test('merge on a clean tree runs status, then merge --ff-only of the run branch in the resolved repo', () async {
    writeRun();
    writeWorkspace([('pkg', repo)]);
    shell.script = (_, args) => args.contains('status') ? _result(0, '') : _result(0, 'Fast-forward');
    final a = await actions.propose(kind: 'merge', params: const {'runId': _runId});
    final done = await actions.approve(_id(a));
    expect(shell.calls, hasLength(2));
    expect(shell.calls[0].$1, 'git');
    expect(shell.calls[0].$2, ['status', '--porcelain']);
    expect(shell.calls[0].$3, repo);
    expect(shell.calls[1].$1, 'git');
    expect(shell.calls[1].$2, ['merge', '--ff-only', 'gantry/$_runId']);
    expect(shell.calls[1].$3, repo);
    expect(_j(done)['exitCode'], 0);
  });

  test('merge refuses on a dirty working tree', () async {
    writeRun();
    writeWorkspace([('pkg', repo)]);
    shell.script = (_, args) => args.contains('status') ? _result(0, ' M a.dart') : _result(0, 'merged');
    final a = await actions.propose(kind: 'merge', params: const {'runId': _runId});
    final done = await actions.approve(_id(a));
    final j = _j(done);
    expect(j['status'], ActionStatus.executed);
    expect(j['exitCode'], 1);
    expect('${j['outputTail']}', startsWith('refused: working tree of $repo is not clean'));
    expect(shell.calls.any((c) => c.$2.contains('merge')), isFalse);
  });

  test('merge refuses the cache clone below home/repos', () async {
    final cacheClone = '$home/repos/pkg';
    Directory(cacheClone).createSync(recursive: true);
    writeRun();
    writeWorkspace([('pkg', cacheClone)]);
    final a = await actions.propose(kind: 'merge', params: const {'runId': _runId});
    final done = await actions.approve(_id(a));
    final j = _j(done);
    expect(j['exitCode'], 1);
    expect('${j['outputTail']}', startsWith('refused:'));
    expect(shell.calls.any((c) => c.$2.contains('merge')), isFalse);
  });

  test('merge picks the named project and refuses unknown or ambiguous projects with the runId', () async {
    final other = '$root/other';
    Directory(other).createSync(recursive: true);
    writeRun();
    writeWorkspace([('pkg', repo), ('app', other)]);
    await expectLater(
      actions.propose(kind: 'merge', params: const {'runId': _runId}),
      throwsA(isA<RoomActionException>().having((e) => e.message, 'message', contains(_runId))),
    );
    await expectLater(
      actions.propose(kind: 'merge', params: const {'runId': _runId, 'project': 'nope'}),
      throwsA(
        isA<RoomActionException>()
            .having((e) => e.statusCode, 'statusCode', 400)
            .having((e) => e.message, 'message', allOf(contains('nope'), contains(_runId))),
      ),
    );
    final a = await actions.propose(kind: 'merge', params: const {'runId': _runId, 'project': 'app'});
    expect('${(_j(a)['params'] as Map)['repoPath']}', other);
  });

  test('the repo resolver is injectable', () async {
    final injected = RoomActions(
      store: MemoryRoomStore(),
      home: home,
      configRoot: cfg,
      shell: shell,
      environment: const {'PATH': '/usr/bin:/bin'},
      repoResolver: (runId, project) => runId == _runId ? repo : throw RoomActionException(400, 'unknown $runId'),
    );
    shell.script = (_, args) => args.contains('status') ? _result(0, '') : _result(0, 'Fast-forward');
    final a = await injected.propose(kind: 'merge', params: const {'runId': _runId});
    await injected.approve(_id(a));
    expect(shell.calls.last.$3, repo);
    expect(shell.calls.last.$2, ['merge', '--ff-only', 'gantry/$_runId']);
  });

  group('GANTRY_BIN default', () {
    test('unset GANTRY_BIN with a dart executable resolves to gantry via PATH', () {
      expect(resolveGantryBin(environment: const {}, executable: '/usr/lib/dart/bin/dart'), 'gantry');
    });

    test('unset GANTRY_BIN with a compiled gantry binary resolves to that path', () {
      expect(resolveGantryBin(environment: const {}, executable: '/opt/gantry/gantry'), '/opt/gantry/gantry');
    });

    test('a set GANTRY_BIN wins over the executable', () {
      expect(
        resolveGantryBin(environment: const {'GANTRY_BIN': '/custom/bin/gantry-x'}, executable: '/opt/gantry/gantry'),
        '/custom/bin/gantry-x',
      );
    });

    test('a blank GANTRY_BIN behaves like unset', () {
      expect(resolveGantryBin(environment: const {'GANTRY_BIN': '  '}, executable: '/usr/lib/dart/bin/dart'), 'gantry');
    });

    test('an explicit bin wins over GANTRY_BIN', () {
      expect(
        resolveGantryBin(
          explicit: '/x/gantry',
          environment: const {'GANTRY_BIN': '/env/gantry'},
          executable: '/usr/lib/dart/bin/dart',
        ),
        '/x/gantry',
      );
    });

    test('isCompiledGantryBinary accepts only a basename of exactly gantry', () {
      expect(isCompiledGantryBinary('/a/gantry'), isTrue);
      expect(isCompiledGantryBinary('/a/gantry.exe'), isFalse);
      expect(isCompiledGantryBinary('/a/dart'), isFalse);
      expect(isCompiledGantryBinary(''), isFalse);
      expect(isCompiledGantryBinary('/a/gantry/server'), isFalse);
    });

    test('the fallback is gantry, never the image path', () {
      expect(kDefaultGantryBin, 'gantry');
      expect(kDefaultGantryBin, isNot('/app/bin/gantry'));
    });

    test('RoomActions takes GANTRY_BIN from its environment', () {
      final fromEnv = RoomActions(
        store: MemoryRoomStore(),
        home: home,
        configRoot: cfg,
        shell: shell,
        environment: const {'GANTRY_BIN': '/env/gantry'},
      );
      expect(fromEnv.gantryBin, '/env/gantry');
    });
  });
}
