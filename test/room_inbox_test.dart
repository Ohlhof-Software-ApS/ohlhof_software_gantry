@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:ohlhof_software_gantry/gantry.dart';
import 'package:ohlhof_software_gantry/src/room/escalation_inbox.dart';
import 'package:ohlhof_software_gantry/src/room/memory_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/room_actions.dart';
import 'package:test/test.dart';

void main() {
  late Directory tmp;
  late String home;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_room_inbox_');
    home = '${tmp.resolveSymbolicLinksSync()}/home';
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  test('inbox lists the waiting escalation and fills escalation_decisions', () async {
    final folder = await RunFolder.create(home: home, workspace: 'ws', run: 'r1', now: DateTime(2025, 1, 1, 12));
    final escalations = EscalationStore(folder);
    final stored = escalations.write(
      const Escalation(
        escalationClass: EscalationClass.reviewRed,
        question: 'Q',
        recommendation: 'fix',
        options: kReviewRedOptions,
      ),
    );
    final state = RunState.fresh(runId: folder.runId)
      ..status = RunStatus.waitingHuman
      ..waitingEscalationId = stored.id;
    folder.writeState(state);

    final other = await RunFolder.create(home: home, workspace: 'ws', run: 'r2', now: DateTime(2025, 1, 1, 13));
    other.writeState(RunState.fresh(runId: other.runId)..status = RunStatus.succeeded);

    final store = MemoryRoomStore();
    final inbox = EscalationInbox(home: home, store: store);

    final items = await inbox.waiting();
    expect(items, hasLength(1));
    final item = items.single;
    expect(item.runId, folder.runId);
    expect(item.escalation.id, stored.id);
    expect(item.escalation.question, 'Q');
    expect(item.escalation.escalationClass, EscalationClass.reviewRed);
    expect(item.escalation.recommendation, 'fix');
    expect(item.toJson()['runId'], folder.runId);

    expect(await inbox.find('nope.e1'), isNull);
    await expectLater(
      inbox.draft('nope.e1', (_) async => 'x'),
      throwsA(isA<RoomActionException>().having((e) => e.statusCode, 'statusCode', 404)),
    );

    final draft = await inbox.draft(stored.id, (i) async => 'draft text');
    expect(draft, 'draft text');
    await inbox.recordHandled(stored.id, finalText: 'final', option: 'fix');

    var record = (await store.escalationDecision(stored.id))!;
    expect(record.runId, folder.runId);
    expect(record.category, 'review_red');
    expect(record.recommendation, 'fix');
    expect(record.draftAnswer, 'draft text');
    expect(record.finalText, 'final');
    expect(record.finalOption, 'fix');
    expect(record.outcome, isEmpty);

    escalations.writeAnswer(
      EscalationAnswer(escalationId: stored.id, optionId: 'fix', text: 'final', at: DateTime.now().toUtc()),
    );
    expect(await inbox.waiting(), isEmpty);
    expect(folder.readState()!.status, RunStatus.waitingHuman);

    expect(await inbox.refreshOutcomes(), 0);
    folder.writeState(
      folder.readState()!
        ..status = RunStatus.succeeded
        ..waitingEscalationId = null,
    );
    expect(await inbox.refreshOutcomes(), 1);
    record = (await store.escalationDecision(stored.id))!;
    expect(record.outcome, 'succeeded');
    expect(record.draftAnswer, 'draft text');
    expect(await inbox.refreshOutcomes(), 0);
  });
}
