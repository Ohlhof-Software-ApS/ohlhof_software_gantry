@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:ohlhof_software_ai_core/workspace.dart';
import 'package:ohlhof_software_gantry/src/engine/run_state.dart';
import 'package:ohlhof_software_gantry/src/events/run_folder.dart';
import 'package:ohlhof_software_gantry/src/room/memory_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/room_actions.dart';
import 'package:ohlhof_software_gantry/src/room/room_models.dart';
import 'package:ohlhof_software_gantry/src/server/run_queue.dart';
import 'package:test/test.dart';

class _FakeShell extends ShellRunner {
  _FakeShell() : super();

  final List<(String, List<String>)> calls = [];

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
    calls.add((executable, List<String>.of(args)));
    return const ShellResult(exitCode: 0, output: 'ok', timedOut: false, cancelled: false, durationMs: 1);
  }
}

class _RecordingQueue extends RunQueue {
  _RecordingQueue({required super.home});

  final List<(String, String, String?, bool)> calls = [];

  @override
  Future<String> enqueue({
    required String configRoot,
    required String runFileRel,
    bool acceptCommands = false,
    String? machineFile,
  }) async {
    calls.add((configRoot, runFileRel, machineFile, acceptCommands));
    final f = await RunFolder.create(home: home, workspace: 'ws', run: 'r');
    f.writeState(RunState.fresh(runId: f.runId));
    return f.runId;
  }
}

void main() {
  late Directory tmp;
  late String root;
  late String home;
  late String cfg;
  late String machineFile;
  late _FakeShell shell;
  late MemoryRoomStore store;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('gantry_room_actions_queue_');
    root = tmp.resolveSymbolicLinksSync();
    home = '$root/home';
    cfg = '$root/cfg';
    machineFile = '$root/machine/missing.yaml';
    Directory(home).createSync(recursive: true);
    Directory(cfg).createSync(recursive: true);
    shell = _FakeShell();
    store = MemoryRoomStore();
    await store.ensureRoom();
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  RoomActions actionsWith(RunQueue? queue) => RoomActions(
    store: store,
    home: home,
    configRoot: cfg,
    machineFile: machineFile,
    gantryBin: '/opt/gantry/bin/gantry',
    shell: shell,
    environment: const {'PATH': '/usr/bin:/bin'},
    queue: queue,
  );

  test('approving a run action enqueues exactly one run and returns without waiting', () async {
    final queue = _RecordingQueue(home: home);
    final actions = actionsWith(queue);
    final a = await actions.propose(kind: ActionKind.run, params: const {'runFile': 'runs/x.yaml'});
    final done = await actions.approve('${a.id}').timeout(const Duration(seconds: 5));
    expect(queue.calls, [(cfg, 'runs/x.yaml', machineFile, false)]);
    final ids = queue.runIds();
    expect(ids, hasLength(1));
    expect(queue.queued(), contains(ids.single));
    expect(done.status, ActionStatus.executed);
    expect(done.exitCode, 0);
    expect(done.outputTail, contains(ids.single));
    expect(done.executedAt, isNotNull);
    expect(shell.calls, isEmpty);
  });

  test('a missing run file gives a failed action naming the 404', () async {
    final actions = actionsWith(RunQueue(home: home));
    final a = await actions.propose(kind: ActionKind.run, params: const {'runFile': 'runs/missing.yaml'});
    final done = await actions.approve('${a.id}');
    expect(done.status, ActionStatus.failed);
    expect(done.error, contains('404'));
    expect(shell.calls, isEmpty);
  });

  test('an invalid run file gives a failed action listing the issues and no run folder', () async {
    File('$cfg/runs/bad.yaml')
      ..createSync(recursive: true)
      ..writeAsStringSync('gantry: 0\n');
    final queue = RunQueue(home: home, environment: const {});
    final actions = actionsWith(queue);
    final a = await actions.propose(kind: ActionKind.run, params: const {'runFile': 'runs/bad.yaml'});
    final done = await actions.approve('${a.id}');
    expect(done.status, ActionStatus.failed);
    expect(done.error, contains('run file invalid'));
    expect(done.error, contains('[error]'));
    expect(queue.runIds(), isEmpty);
    expect(shell.calls, isEmpty);
  });

  test('without a queue the legacy foreground run path is kept', () async {
    final actions = actionsWith(null);
    final a = await actions.propose(kind: ActionKind.run, params: const {'runFile': 'runs/x.yaml'});
    final done = await actions.approve('${a.id}');
    expect(shell.calls, hasLength(1));
    expect(shell.calls.single.$2, contains('run'));
    expect(done.status, ActionStatus.executed);
  });
}
