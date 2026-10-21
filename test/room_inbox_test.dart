@TestOn('mac-os || linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:ohlhof_software_gantry/gantry.dart';
import 'package:ohlhof_software_gantry/src/room/context_assembler.dart';
import 'package:ohlhof_software_gantry/src/room/escalation_inbox.dart';
import 'package:ohlhof_software_gantry/src/room/memory_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/path_roots.dart';
import 'package:ohlhof_software_gantry/src/room/recall_tools.dart';
import 'package:ohlhof_software_gantry/src/room/room_actions.dart';
import 'package:ohlhof_software_gantry/src/room/room_router.dart';
import 'package:ohlhof_software_gantry/src/room/room_service.dart';
import 'package:ohlhof_software_gantry/src/room/room_tools.dart';
import 'package:ohlhof_software_gantry/src/room/voice_caller.dart';
import 'package:ohlhof_software_gantry/src/room/voice_config.dart';
import 'package:ohlhof_software_gantry/src/server/auth.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

const String _token = 'room-inbox-test-token-0123456789abcdef';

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

  Future<({RunFolder folder, String escId, MemoryRoomStore store, RoomRouter router})> handledFixture() async {
    final folder = await RunFolder.create(home: home, workspace: 'ws', run: 'r1', now: DateTime(2025, 1, 1, 12));
    final stored = EscalationStore(folder).write(
      const Escalation(
        escalationClass: EscalationClass.reviewRed,
        question: 'Q',
        recommendation: 'fix',
        options: kReviewRedOptions,
      ),
    );
    folder.writeState(
      RunState.fresh(runId: folder.runId)
        ..status = RunStatus.waitingHuman
        ..waitingEscalationId = stored.id,
    );
    final store = MemoryRoomStore();
    final inbox = EscalationInbox(home: home, store: store);
    final cfg = '${tmp.resolveSymbolicLinksSync()}/cfg';
    final voices = VoiceConfig.defaults(cfg);
    final roots = PathRoots([home]);
    final service = RoomService(
      store: store,
      voices: voices,
      caller: VoiceCaller(config: voices, providers: const {}),
      assembler: ContextAssembler(store),
      recallTools: RecallTools(store, roots),
      tools: RoomTools(roots: roots),
      inbox: inbox,
      actions: RoomActions(store: store, home: home, configRoot: cfg),
    );
    final router = RoomRouter(auth: ServerAuth(_token), queue: RunQueue(home: home), service: service);
    await inbox.recordHandled(stored.id, finalText: 'final', option: 'fix');
    folder.writeState(
      folder.readState()!
        ..status = RunStatus.succeeded
        ..waitingEscalationId = null,
    );
    return (folder: folder, escId: stored.id, store: store, router: router);
  }

  Request get(String path) =>
      Request('GET', Uri.parse('http://localhost$path'), headers: {'authorization': 'Bearer $_token'});

  test('GET /room/inbox writes the run outcome into escalation_decisions', () async {
    final fx = await handledFixture();
    expect((await fx.store.escalationDecision(fx.escId))!.outcome, isEmpty);

    final res = await fx.router.handler(get('/room/inbox'));
    expect(res.statusCode, 200);
    final body = jsonDecode(await res.readAsString()) as Map<String, dynamic>;
    expect(body['escalations'], isEmpty);

    final record = (await fx.store.escalationDecision(fx.escId))!;
    expect(record.outcome, 'succeeded');
    expect(record.finalText, 'final');
    expect(record.finalOption, 'fix');
  });

  test('GET /room/status writes the run outcome into escalation_decisions', () async {
    final fx = await handledFixture();

    final res = await fx.router.handler(get('/room/status'));
    expect(res.statusCode, 200);
    final body = jsonDecode(await res.readAsString()) as Map<String, dynamic>;
    expect(body['runs'], hasLength(1));

    expect((await fx.store.escalationDecision(fx.escId))!.outcome, 'succeeded');
  });
}
