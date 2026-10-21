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

  group('RunReaders fixture run folder (real layout)', () {
    test('review.md, REPORT.md, escalations and answers are read where the steps write them', () async {
      final folder = await RunFolder.create(home: home.path, workspace: 'ws', run: 'r');
      final escId = '${folder.runId}.e1';
      folder.writeState(
        RunState.fresh(runId: folder.runId)
          ..status = RunStatus.waitingHuman
          ..waitingEscalationId = escId,
      );
      folder.writeText('review.md', '# Review\nREVIEW-MD-MARKER');
      folder.writeText('REPORT.md', '# Report\nREPORT-MARKER');
      final store = EscalationStore(folder);
      store.write(
        Escalation(
          id: escId,
          escalationClass: EscalationClass.other,
          question: 'Q-MARKER',
          options: const [EscalationOption(id: 'continue', label: 'Continue')],
        ),
      );
      store.writeAnswer(
        EscalationAnswer(escalationId: escId, optionId: 'continue', text: 'ANSWER-MARKER', at: DateTime.utc(2025, 1, 1)),
      );
      expect(File('${home.path}/runs/${folder.runId}/review.md').existsSync(), isTrue);
      expect(File('${home.path}/runs/${folder.runId}/escalations/$escId.json').existsSync(), isTrue);
      expect(File('${home.path}/runs/${folder.runId}/answers/$escId.json').existsSync(), isTrue);

      final readers = RunReaders(home: home.path);
      final review = await readers.review(folder.runId);
      expect(review.denied, isFalse);
      expect(review.text, contains('REVIEW-MD-MARKER'));
      expect(review.text, contains('review.md'));

      final report = await readers.report(folder.runId);
      expect(report.text, contains('REPORT-MARKER'));

      final escalations = await readers.escalations(folder.runId);
      expect(escalations.text, contains(escId));
      expect(escalations.text, contains('Q-MARKER'));
      expect(escalations.text, contains('ANSWER-MARKER'));
      expect(escalations.text, contains('(WAITING)'));

      final list = await readers.escalationsOf(folder.runId);
      expect(list, hasLength(1));
      expect(list.single.id, escId);
    });

    test('a run without review files says so; an unknown run id stays an error', () async {
      final folder = await RunFolder.create(home: home.path, workspace: 'ws', run: 'r');
      folder.writeState(RunState.fresh(runId: folder.runId));
      final readers = RunReaders(home: home.path);

      final review = await readers.review(folder.runId);
      expect(review.denied, isFalse);
      expect(review.text, contains('no review yet'));

      final unknown = await readers.review('no-such-run');
      expect(unknown.denied, isTrue);
      expect(unknown.text, contains('unknown run'));
    });
  });
}
