import 'dart:io';

import 'package:ohlhof_software_gantry/gantry.dart';
import 'package:test/test.dart';

Future<({int code, String out, String err})> _status(String root, List<String> args) async {
  final outFile = File('$root/out_${DateTime.now().microsecondsSinceEpoch}.txt');
  final errFile = File('$root/err_${DateTime.now().microsecondsSinceEpoch}.txt');
  final out = outFile.openWrite();
  final err = errFile.openWrite();
  final code = await runCli(['--home', '$root/home', 'status', ...args], out: out, err: err);
  await out.flush();
  await out.close();
  await err.flush();
  await err.close();
  return (code: code, out: outFile.readAsStringSync(), err: errFile.readAsStringSync());
}

void main() {
  late Directory tmp;
  late String root;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_cli_status_');
    root = tmp.resolveSymbolicLinksSync();
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  test('gantry status prints the waiting escalation class and needs_changes', () async {
    final home = '$root/home';
    final waiting = await RunFolder.create(
      home: home,
      workspace: 'ws',
      run: 'waiting',
      now: DateTime(2025, 1, 1, 12),
    );
    final stored = EscalationStore(waiting).write(
      const Escalation(
        escalationClass: EscalationClass.reviewRed,
        question: 'The review is NOT PASSED. Fix, accept or stop?',
        options: kReviewRedOptions,
        recommendation: 'fix',
      ),
      step: 'review',
    );
    final waitingState = RunState.fresh(runId: waiting.runId)
      ..status = RunStatus.waitingHuman
      ..waitingEscalationId = stored.id;
    waiting.writeState(waitingState);

    final finished = await RunFolder.create(
      home: home,
      workspace: 'ws',
      run: 'finished',
      now: DateTime(2025, 1, 1, 13),
    );
    final finishedState = RunState.fresh(runId: finished.runId)
      ..status = RunStatus.needsChanges
      ..stepResults.add(const StepResult(index: 0, type: 'review', status: 'red', note: 'stopped by a human'));
    finished.writeState(finishedState);

    final all = await _status(root, const []);
    expect(all.code, 0, reason: all.err);
    final lines = all.out.trim().split('\n');
    expect(lines, hasLength(2), reason: all.out);

    final waitingLine = lines.firstWhere((l) => l.startsWith(waiting.runId));
    expect(waitingLine, contains('waiting: ${stored.id} (review_red)'));
    // No live pid: a waiting run is rewritten to interrupted, the waiting escalation stays visible.
    expect(waitingLine, contains('interrupted'));
    expect(waiting.readState()!.status, RunStatus.interrupted);
    expect(waiting.readState()!.waitingEscalationId, stored.id);

    final finishedLine = lines.firstWhere((l) => l.startsWith(finished.runId));
    expect(finishedLine, contains('needs_changes'));
    expect(finishedLine, contains('review findings left open by a human'));
    expect(finishedLine, isNot(contains('waiting:')));

    final single = await _status(root, [finished.runId]);
    expect(single.code, 0, reason: single.err);
    final singleLines = single.out.trim().split('\n');
    expect(singleLines.first, startsWith(finished.runId));
    expect(singleLines.first, contains('needs_changes'));
    expect(single.out, contains('1. review'));
    expect(single.out, contains('stopped by a human'));
  });

  test('gantry status without runs says so', () async {
    final result = await _status(root, const []);
    expect(result.code, 0, reason: result.err);
    expect(result.out, contains('no runs below'));
  });
}
