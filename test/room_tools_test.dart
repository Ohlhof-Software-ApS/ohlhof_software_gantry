@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:ohlhof_software_ai_core/workspace.dart' show CancelSignal, ShellResult, ShellRunner;
import 'package:ohlhof_software_gantry/gantry.dart';
import 'package:ohlhof_software_gantry/src/room/path_roots.dart';
import 'package:ohlhof_software_gantry/src/room/room_tools.dart';
import 'package:ohlhof_software_gantry/src/room/run_readers.dart';
import 'package:test/test.dart';

class _RecordingShell extends ShellRunner {
  _RecordingShell();

  int calls = 0;
  bool? lastIncludeParent;
  Map<String, String> lastEnv = const {};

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
    calls++;
    lastIncludeParent = includeParentEnvironment;
    lastEnv = environment;
    return const ShellResult(exitCode: 0, output: 'abc123 fake commit', timedOut: false, cancelled: false, durationMs: 1);
  }
}

void main() {
  late Directory base;
  late Directory root;
  late Directory home;
  late Directory outside;
  late PathRoots roots;
  late _RecordingShell shell;
  late RoomTools tools;

  setUp(() {
    final tmp = Directory.systemTemp.createTempSync('room_tools_');
    base = Directory(tmp.resolveSymbolicLinksSync());
    root = Directory('${base.path}/root')..createSync();
    home = Directory('${base.path}/home')..createSync();
    outside = Directory('${base.path}/outside')..createSync();
    File('${root.path}/a.txt').writeAsStringSync('hello room\nsecond line\n');
    File('${outside.path}/secret.txt').writeAsStringSync('top secret\n');
    roots = PathRoots([root.path, home.path]);
    shell = _RecordingShell();
    tools = RoomTools(roots: roots, shell: shell, environment: const {'PATH': '/usr/bin', 'SECRET_KEY': 'x'});
  });

  tearDown(() => base.deleteSync(recursive: true));

  test('a path outside the roots is denied', () {
    expect(tools.read('${outside.path}/secret.txt').denied, isTrue);
    expect(tools.read('${root.path}/../outside/secret.txt').denied, isTrue);
    expect(() => roots.resolve('${outside.path}/secret.txt'), throwsA(isA<RoomToolDenied>()));
    expect(roots.contains('${outside.path}/secret.txt'), isFalse);

    final ok = tools.read('${root.path}/a.txt');
    expect(ok.denied, isFalse);
    expect(ok.text, contains('hello room'));
    expect(ok.text, contains('1: hello room'));
  });

  test('a symlink escape is denied', () {
    Link('${root.path}/escape').createSync(outside.path);
    Link('${root.path}/secret-link.txt').createSync('${outside.path}/secret.txt');

    expect(tools.read('${root.path}/escape/secret.txt').denied, isTrue);
    expect(tools.read('${root.path}/secret-link.txt').denied, isTrue);
    expect(tools.list('${root.path}/escape').denied, isTrue);

    final grep = tools.grep('secret', path: root.path);
    expect(grep.denied, isFalse);
    expect(grep.text, isNot(contains('top secret')));
  });

  test('a non-allowlisted command is denied and never reaches the shell', () async {
    expect((await tools.runCommand(['rm', '-rf', root.path], workingDirectory: root.path)).denied, isTrue);
    expect((await tools.runCommand(['git', 'push'], workingDirectory: root.path)).denied, isTrue);
    expect((await tools.runCommand(['git', 'diff', '--output=/tmp/x'], workingDirectory: root.path)).denied, isTrue);
    expect((await tools.gitShow(root.path, '--exec=x')).denied, isTrue);
    expect((await tools.dispatch({'tool': 'shell'})).denied, isTrue);
    expect(shell.calls, 0);

    final allowed = await tools.runCommand(['git', 'log', '--oneline'], workingDirectory: root.path);
    expect(allowed.denied, isFalse);
    expect(allowed.text, startsWith('exit 0'));
    expect(shell.calls, 1);
    expect(shell.lastIncludeParent, isFalse);
    expect(shell.lastEnv.containsKey('SECRET_KEY'), isFalse);
    expect(shell.lastEnv['GIT_TERMINAL_PROMPT'], '0');
  });

  test('truncation is marked', () {
    File('${root.path}/big.txt').writeAsStringSync('y' * 20000);
    final res = tools.read('${root.path}/big.txt');
    expect(res.truncated, isTrue);
    expect(res.text.length, lessThanOrEqualTo(kRoomToolOutputCap));
    expect(res.text, endsWith(kRoomTruncationMarker));

    final capped = capOutput('x' * 9000);
    expect(capped, endsWith(kRoomTruncationMarker));
    expect(capped.length, lessThanOrEqualTo(8000));
    expect(capOutput('short'), 'short');
  });

  test('run readers read the report and deny invalid run ids', () async {
    final folder = await RunFolder.create(home: home.path, workspace: 'ws', run: 'r');
    folder.writeState(RunState.fresh(runId: folder.runId));
    folder.writeText('REPORT.md', 'the room report text');
    final readers = RunReaders(home: home.path);

    final report = await readers.report(folder.runId);
    expect(report.denied, isFalse);
    expect(report.text, contains('the room report text'));
    expect((await readers.status('../x')).denied, isTrue);
    expect(await readers.escalationsOf('../x'), isEmpty);

    final viaDispatch = await RoomTools(roots: roots, runs: readers, shell: shell)
        .dispatch({'tool': 'run_report', 'runId': folder.runId});
    expect(viaDispatch.text, contains('the room report text'));
    expect((await tools.dispatch({'tool': 'run_status', 'runId': folder.runId})).denied, isTrue);
  });
}
