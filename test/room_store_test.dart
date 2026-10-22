import 'dart:convert';

import 'package:ohlhof_software_gantry/src/room/memory_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/room_migrations.dart';
import 'package:ohlhof_software_gantry/src/room/room_models.dart';
import 'package:ohlhof_software_gantry/src/room/room_store.dart';
import 'package:test/test.dart';

final DateTime _epoch = DateTime.utc(1970);

void main() {
  late DateTime now;
  late RoomStore store;

  setUp(() {
    now = DateTime.utc(2026, 10, 19, 9);
    store = MemoryRoomStore(clock: () => now);
  });

  tearDown(() => store.close());

  test('rooms: general and one per workspace, created on first use', () async {
    expect(await store.room('ws-unknown'), isNull);
    final g1 = await store.ensureRoom();
    final g2 = await store.ensureRoom(workspace: '  ');
    expect(g1.id, kGeneralRoomId);
    expect(g1.kind, RoomKind.general);
    expect(g2.id, kGeneralRoomId);
    expect(g2.created, g1.created);

    now = now.add(const Duration(minutes: 1));
    final w1 = await store.ensureRoom(workspace: 'gantry');
    expect(w1.id, 'ws-gantry');
    expect(w1.kind, RoomKind.workspace);
    expect(w1.workspace, 'gantry');
    now = now.add(const Duration(minutes: 1));
    final w2 = await store.ensureRoom(workspace: 'gantry');
    expect(w2.created, w1.created);

    final rooms = await store.listRooms();
    expect(rooms, hasLength(2));
    expect(rooms.map((r) => r.id), [kGeneralRoomId, 'ws-gantry']);
    expect(await store.room('ws-gantry'), isNotNull);
  });

  test('turns: global ids, per-room listing and filters', () async {
    await store.ensureRoom();
    await store.ensureRoom(workspace: 'gantry');
    final t1 = await store.appendTurn(roomId: 'ws-gantry', role: TurnRole.user, content: 'hello');
    final t2 = await store.appendTurn(roomId: kGeneralRoomId, role: TurnRole.user, content: 'other');
    final t3 = await store.appendTurn(
      roomId: 'ws-gantry',
      role: TurnRole.assistant,
      voice: 'lead',
      model: 'claude:opus',
      content: 'answer',
    );
    final t4 = await store.appendTurn(roomId: 'ws-gantry', role: TurnRole.user, content: 'next');
    expect(t1.id < t2.id && t2.id < t3.id && t3.id < t4.id, isTrue);

    final all = await store.listTurns('ws-gantry');
    expect(all.map((t) => t.id), [t1.id, t3.id, t4.id]);
    final a = all[1];
    expect(a.role, TurnRole.assistant);
    expect(a.voice, 'lead');
    expect(a.model, 'claude:opus');
    expect(a.content, 'answer');

    expect((await store.listTurns('ws-gantry', last: 2)).map((t) => t.id), [t3.id, t4.id]);
    expect((await store.listTurns('ws-gantry', afterId: t1.id)).map((t) => t.id), [t3.id, t4.id]);
    expect((await store.listTurns('ws-gantry', beforeId: t4.id)).map((t) => t.id), [t1.id, t3.id]);
    expect(await store.countTurns('ws-gantry'), 3);
    expect(await store.countTurns(kGeneralRoomId), 1);
    expect((await store.turn(t3.id))!.content, 'answer');

    await expectLater(
      store.appendTurn(roomId: 'nope', role: TurnRole.user, content: 'x'),
      throwsA(isA<RoomStoreException>()),
    );
  });

  test('search: scoped to one room or across all rooms, ranked, filtered by kind', () async {
    await store.ensureRoom();
    await store.ensureRoom(workspace: 'gantry');
    final plan = await store.appendTurn(roomId: 'ws-gantry', role: TurnRole.user, content: 'postgres migration plan');
    await store.appendTurn(roomId: 'ws-gantry', role: TurnRole.user, content: 'migration notes');
    await store.appendTurn(roomId: kGeneralRoomId, role: TurnRole.user, content: 'postgres backup');

    final all = await store.search('postgres');
    expect(all.map((h) => h.roomId).toSet(), {'ws-gantry', kGeneralRoomId});
    final scoped = await store.search('postgres', roomId: 'ws-gantry');
    expect(scoped, hasLength(1));
    expect(scoped.single.roomId, 'ws-gantry');

    final ranked = await store.search('migration plan');
    expect(ranked.first.id, plan.id);
    expect(ranked.first.kind, SearchKind.turn);
    expect(ranked.first.turnId, plan.id);
    expect(ranked, hasLength(2));

    expect(await store.search('   '), isEmpty);

    await store.addSummary(TurnSummary(
      roomId: 'ws-gantry',
      turnId: plan.id,
      consensus: 'agreed',
      decisions: const ['use shelf router'],
      tags: const ['sse'],
      created: _epoch,
    ));
    final bySse = await store.search('sse');
    expect(bySse.single.kind, SearchKind.summary);
    expect(bySse.single.turnId, plan.id);
    expect((await store.search('shelf')).single.kind, SearchKind.summary);

    await store.upsertJournal(roomId: 'ws-gantry', day: '2026-10-19', content: 'deployed postgres on hetzner');
    final journal = await store.search('hetzner');
    expect(journal.single.kind, SearchKind.journal);
    expect(journal.single.day, '2026-10-19');

    final onlyJournal = await store.search('postgres', kinds: {SearchKind.journal});
    expect(onlyJournal, hasLength(1));
    expect(onlyJournal.every((h) => h.kind == SearchKind.journal), isTrue);

    expect(await store.search('postgres', limit: 1), hasLength(1));
  });

  test('M1 summaries round trip and filter by creation time', () async {
    await store.ensureRoom(workspace: 'gantry');
    final t = await store.appendTurn(roomId: 'ws-gantry', role: TurnRole.user, content: 'x');
    final day1 = now;
    final s = await store.addSummary(TurnSummary(
      roomId: 'ws-gantry',
      turnId: t.id,
      consensus: 'c',
      decisions: const ['d1', 'd2'],
      status: 'green',
      openPoints: const ['o1'],
      tags: const ['t1'],
      created: _epoch,
    ));
    expect(s.id, greaterThan(0));
    expect(s.created, day1);

    final back = (await store.summaryForTurn(t.id))!;
    expect(back.id, s.id);
    expect(back.consensus, 'c');
    expect(back.decisions, ['d1', 'd2']);
    expect(back.status, 'green');
    expect(back.openPoints, ['o1']);
    expect(back.tags, ['t1']);

    now = DateTime.utc(2026, 10, 20, 9);
    final t2 = await store.appendTurn(roomId: 'ws-gantry', role: TurnRole.user, content: 'y');
    await store.addSummary(TurnSummary(roomId: 'ws-gantry', turnId: t2.id, created: _epoch));

    final first = await store.listSummaries(
      'ws-gantry',
      from: DateTime.utc(2026, 10, 19),
      to: DateTime.utc(2026, 10, 20),
    );
    expect(first.map((x) => x.turnId), [t.id]);
    expect((await store.listSummaries('ws-gantry')).map((x) => x.turnId), [t.id, t2.id]);
    await expectLater(
      store.addSummary(TurnSummary(roomId: 'nope', turnId: 1, created: _epoch)),
      throwsA(isA<RoomStoreException>()),
    );
  });

  test('M2 journal upserts per room and day', () async {
    await store.ensureRoom();
    final a = await store.upsertJournal(roomId: kGeneralRoomId, day: '2026-10-19', content: 'one');
    final b = await store.upsertJournal(roomId: kGeneralRoomId, day: '2026-10-19', content: 'two');
    expect(b.id, a.id);
    expect((await store.journalFor(kGeneralRoomId, '2026-10-19'))!.content, 'two');
    await store.upsertJournal(roomId: kGeneralRoomId, day: '2026-10-18', content: 'zero');
    final list = await store.listJournal(kGeneralRoomId);
    expect(list.map((j) => j.day), ['2026-10-18', '2026-10-19']);
    await expectLater(
      store.upsertJournal(roomId: 'nope', day: '2026-10-19', content: 'x'),
      throwsA(isA<RoomStoreException>()),
    );
  });

  test('artefact refs round trip per turn', () async {
    await store.ensureRoom();
    final t = await store.appendTurn(roomId: kGeneralRoomId, role: TurnRole.tool, content: 'tool');
    final r1 = await store.addArtefactRef(ArtefactRef(
      roomId: kGeneralRoomId,
      turnId: t.id,
      tool: 'read',
      ref: 'lib/a.dart:10',
      content: 'code',
      created: _epoch,
    ));
    final r2 = await store.addArtefactRef(ArtefactRef(
      roomId: kGeneralRoomId,
      turnId: t.id,
      tool: 'grep',
      ref: 'pattern',
      created: _epoch,
    ));
    final refs = await store.artefactRefsForTurn(t.id);
    expect(refs.map((r) => r.id), [r1.id, r2.id]);
    final back = (await store.artefactRef(r1.id))!;
    expect(back.tool, 'read');
    expect(back.ref, 'lib/a.dart:10');
    expect(back.content, 'code');
    expect(back.turnId, t.id);
  });

  test('actions insert, update and filter', () async {
    await store.ensureRoom();
    final a = await store.saveAction(RoomAction(
      roomId: kGeneralRoomId,
      kind: ActionKind.run,
      params: const {'runFile': 'x.run.yaml'},
      proposedAt: now,
    ));
    expect(a.id, greaterThan(0));
    expect(a.status, ActionStatus.proposed);
    final b = await store.saveAction(RoomAction(roomId: kGeneralRoomId, kind: ActionKind.cancel, proposedAt: now));

    final approvedAt = now.add(const Duration(minutes: 1));
    final updated = await store.saveAction(a.copyWith(status: ActionStatus.approved, approvedAt: approvedAt));
    expect(updated.id, a.id);
    expect((await store.action(a.id))!.approvedAt, approvedAt);

    final approved = await store.listActions(status: ActionStatus.approved);
    expect(approved.map((x) => x.id), [a.id]);
    expect((await store.listActions()).map((x) => x.id), [b.id, a.id]);

    await expectLater(store.saveAction(a.copyWith(id: 999)), throwsA(isA<RoomStoreException>()));
  });

  test('escalation decisions upsert by escalation id', () async {
    final first = await store.saveEscalationDecision(EscalationDecision(
      escalationId: 'run1.e1',
      runId: 'run1',
      category: 'review_red',
      recommendation: 'fix',
      draftAnswer: 'fix it',
      created: _epoch,
      updated: _epoch,
    ));
    expect(first.id, greaterThan(0));
    expect(first.created, now);

    now = now.add(const Duration(hours: 1));
    final second = await store.saveEscalationDecision(
      first.copyWith(finalText: 'fix now', finalOption: 'fix', outcome: 'succeeded'),
    );
    expect(second.id, first.id);
    expect(second.created, first.created);
    expect(second.updated.isAfter(first.updated), isTrue);
    expect((await store.escalationDecision('run1.e1'))!.outcome, 'succeeded');
    expect(await store.listEscalationDecisions(), hasLength(1));
  });

  test('models survive a JSON round trip', () {
    final created = DateTime.utc(2026, 10, 19, 9, 30);
    final turn = Turn(
      id: 7,
      roomId: 'ws-gantry',
      role: TurnRole.assistant,
      voice: 'lead',
      model: 'claude:opus',
      content: 'hi',
      created: created,
    );
    final t = Turn.fromJson(turn.toJson());
    expect(t.id, 7);
    expect(t.roomId, 'ws-gantry');
    expect(t.role, TurnRole.assistant);
    expect(t.voice, 'lead');
    expect(t.model, 'claude:opus');
    expect(t.content, 'hi');
    expect(t.created, created);

    final summary = TurnSummary(
      id: 3,
      roomId: 'ws-gantry',
      turnId: 7,
      consensus: 'c',
      decisions: const ['d'],
      status: 's',
      openPoints: const ['o'],
      tags: const ['t'],
      created: created,
    );
    final s = TurnSummary.fromJson(summary.toJson());
    expect(s.id, 3);
    expect(s.roomId, 'ws-gantry');
    expect(s.turnId, 7);
    expect(s.consensus, 'c');
    expect(s.decisions, ['d']);
    expect(s.status, 's');
    expect(s.openPoints, ['o']);
    expect(s.tags, ['t']);
    expect(s.created, created);

    final action = RoomAction(
      id: 4,
      roomId: kGeneralRoomId,
      turnId: 7,
      kind: ActionKind.answer,
      params: const {'escalationId': 'r.e1', 'option': 'yes'},
      status: ActionStatus.executed,
      argv: const ['gantry', 'answer', 'r.e1', '--option', 'yes'],
      outputTail: 'answered',
      exitCode: 0,
      error: '',
      proposedAt: created,
      approvedAt: created.add(const Duration(minutes: 1)),
      executedAt: created.add(const Duration(minutes: 2)),
    );
    final a = RoomAction.fromJson(action.toJson());
    expect(a.id, 4);
    expect(a.roomId, kGeneralRoomId);
    expect(a.turnId, 7);
    expect(a.kind, ActionKind.answer);
    expect(a.params, action.params);
    expect(a.status, ActionStatus.executed);
    expect(a.argv, action.argv);
    expect(a.outputTail, 'answered');
    expect(a.exitCode, 0);
    expect(a.error, '');
    expect(a.proposedAt, created);
    expect(a.approvedAt, action.approvedAt);
    expect(a.executedAt, action.executedAt);
    expect(a.rejectedAt, isNull);

    final decision = EscalationDecision(
      id: 5,
      escalationId: 'r.e1',
      runId: 'r',
      category: 'review_red',
      recommendation: 'fix',
      draftAnswer: 'draft',
      finalText: 'final',
      finalOption: 'fix',
      outcome: 'succeeded',
      created: created,
      updated: created.add(const Duration(hours: 1)),
    );
    final d = EscalationDecision.fromJson(decision.toJson());
    expect(d.id, 5);
    expect(d.escalationId, 'r.e1');
    expect(d.runId, 'r');
    expect(d.category, 'review_red');
    expect(d.recommendation, 'fix');
    expect(d.draftAnswer, 'draft');
    expect(d.finalText, 'final');
    expect(d.finalOption, 'fix');
    expect(d.outcome, 'succeeded');
    expect(d.created, created);
    expect(d.updated, decision.updated);

    final empty = Turn.fromJson(const <String, dynamic>{});
    expect(empty.content, '');
    expect(empty.id, 0);
    expect(empty.created.millisecondsSinceEpoch, 0);
  });

  test('tokenize lowercases, splits on non-letters and keeps distinct tokens in order', () {
    expect(MemoryRoomStore.tokenize('Postgres, postgres! Migration-Plan 2026'), ['postgres', 'migration', 'plan', '2026']);
    expect(MemoryRoomStore.tokenize('  '), isEmpty);
  });

  group('turn state and tool trace', () {
    test('a freshly appended turn is ok with an empty error', () async {
      await store.ensureRoom();
      final t = await store.appendTurn(roomId: kGeneralRoomId, role: TurnRole.user, content: 'hi');
      expect(t.state, TurnState.ok);
      expect(t.error, '');
      expect(t.isFailed, isFalse);
      final back = (await store.turn(t.id))!;
      expect(back.state, TurnState.ok);
      expect(back.error, '');
    });

    test('a failed turn keeps its error, is excluded by excludeFailed and included by default', () async {
      await store.ensureRoom();
      final u1 = await store.appendTurn(roomId: kGeneralRoomId, role: TurnRole.user, content: 'first');
      final a1 = await store.appendTurn(
        roomId: kGeneralRoomId,
        role: TurnRole.assistant,
        voice: 'lead',
        content: 'answer',
      );
      final u2 = await store.appendTurn(roomId: kGeneralRoomId, role: TurnRole.user, content: 'second');

      final updated = await store.updateTurnState(u1.id, state: TurnState.failed, error: 'provider timeout');
      expect(updated.id, u1.id);
      expect(updated.state, TurnState.failed);
      expect(updated.error, 'provider timeout');

      final back = (await store.turn(u1.id))!;
      expect(back.state, TurnState.failed);
      expect(back.error, 'provider timeout');
      expect(back.isFailed, isTrue);
      expect(back.content, 'first');

      final roundTrip = Turn.fromJson(back.toJson());
      expect(roundTrip.state, TurnState.failed);
      expect(roundTrip.error, 'provider timeout');

      expect((await store.listTurns(kGeneralRoomId)).map((t) => t.id), [u1.id, a1.id, u2.id]);
      expect(
        (await store.listTurns(kGeneralRoomId, excludeFailed: true)).map((t) => t.id),
        [a1.id, u2.id],
      );
      final lastThree = await store.listTurns(kGeneralRoomId, last: 3, excludeFailed: true);
      expect(lastThree.map((t) => t.id), [a1.id, u2.id]);
      expect(lastThree.every((t) => !t.isFailed), isTrue);
      expect(
        (await store.listTurns(kGeneralRoomId, last: 1, excludeFailed: true)).map((t) => t.id),
        [u2.id],
      );
    });

    test('retry sets the same turn back to ok and clears its error without appending', () async {
      await store.ensureRoom();
      final u1 = await store.appendTurn(roomId: kGeneralRoomId, role: TurnRole.user, content: 'first');
      await store.appendTurn(roomId: kGeneralRoomId, role: TurnRole.assistant, voice: 'lead', content: 'a');
      await store.updateTurnState(u1.id, state: TurnState.failed, error: 'provider timeout');
      final before = await store.countTurns(kGeneralRoomId);

      final retried = await store.updateTurnState(u1.id, state: TurnState.ok);
      expect(retried.id, u1.id);
      expect(retried.state, TurnState.ok);
      expect(retried.error, '');
      final back = (await store.turn(u1.id))!;
      expect(back.state, TurnState.ok);
      expect(back.error, '');
      expect(await store.countTurns(kGeneralRoomId), before);
      expect(
        (await store.listTurns(kGeneralRoomId, excludeFailed: true)).map((t) => t.id),
        contains(u1.id),
      );
    });

    test('updating an unknown turn throws RoomStoreException, an unknown state ArgumentError', () async {
      await store.ensureRoom();
      await expectLater(
        store.updateTurnState(4242, state: TurnState.failed, error: 'x'),
        throwsA(isA<RoomStoreException>()),
      );
      final t = await store.appendTurn(roomId: kGeneralRoomId, role: TurnRole.user, content: 'x');
      await expectLater(store.updateTurnState(t.id, state: 'weird'), throwsArgumentError);
    });

    test('tool trace: arguments and truncated survive the round trip, defaults are empty and false', () async {
      await store.ensureRoom();
      final answer = await store.appendTurn(
        roomId: kGeneralRoomId,
        role: TurnRole.assistant,
        voice: 'lead',
        content: 'answer',
      );
      final withTrace = await store.addArtefactRef(ArtefactRef(
        roomId: kGeneralRoomId,
        turnId: answer.id,
        tool: 'read',
        ref: '[artefact lib/x.dart:10]',
        content: '10: bounded content',
        created: _epoch,
        arguments: 'lib/x.dart:10',
        truncated: true,
      ));
      final plain = await store.addArtefactRef(ArtefactRef(
        roomId: kGeneralRoomId,
        turnId: answer.id,
        tool: 'run_list',
        ref: '[artefact run_list]',
        content: 'no runs',
        created: _epoch,
      ));

      final refs = await store.artefactRefsForTurn(answer.id);
      expect(refs.map((r) => r.id), [withTrace.id, plain.id]);
      final first = refs.first;
      expect(first.tool, 'read');
      expect(first.ref, '[artefact lib/x.dart:10]');
      expect(first.content, '10: bounded content');
      expect(first.arguments, 'lib/x.dart:10');
      expect(first.truncated, isTrue);
      expect(refs.last.arguments, '');
      expect(refs.last.truncated, isFalse);

      final json = ArtefactRef.fromJson(first.toJson());
      expect(json.arguments, 'lib/x.dart:10');
      expect(json.truncated, isTrue);
    });
  });

  group('turn attachments', () {
    const png = TurnAttachment(mimeType: 'image/png', sizeBytes: 4, base64Data: 'iVBORw==');
    const jpeg = TurnAttachment(mimeType: 'image/jpeg', sizeBytes: 3, base64Data: '/9j/');

    void expectMeta(List<TurnAttachment> got) {
      expect(got, hasLength(2));
      expect(got[0].id, greaterThan(0));
      expect(got[1].id, greaterThan(0));
      expect(got[0].id, isNot(got[1].id));
      expect(got[0].mimeType, 'image/png');
      expect(got[0].sizeBytes, 4);
      expect(got[1].mimeType, 'image/jpeg');
      expect(got[1].sizeBytes, 3);
      expect(got.every((a) => a.base64Data == null), isTrue);
    }

    test('appended attachments get real unique ids; turn and listTurns carry only metadata', () async {
      await store.ensureRoom();
      final t = await store.appendTurn(
        roomId: kGeneralRoomId,
        role: TurnRole.user,
        content: 'look at these',
        attachments: const [png, jpeg],
      );
      expectMeta(t.attachments);
      final back = (await store.turn(t.id))!;
      expectMeta(back.attachments);
      expect(back.attachments.map((a) => a.id), t.attachments.map((a) => a.id));
      final listed = await store.listTurns(kGeneralRoomId);
      expectMeta(listed.single.attachments);

      final json = jsonEncode(listed.single.toJson());
      expect(json, isNot(contains('iVBORw')));
      expect(json, isNot(contains('/9j/')));
      expect(json, isNot(contains('base64')));
      final entries = listed.single.toJson()['attachments']! as List;
      for (final e in entries) {
        expect((e as Map).keys.toSet(), {'id', 'mimeType'});
      }
    });

    test('attachment(id) returns mime type and bytes; an unknown id returns null', () async {
      await store.ensureRoom();
      final t = await store.appendTurn(
        roomId: kGeneralRoomId,
        role: TurnRole.user,
        content: 'images',
        attachments: const [png, jpeg],
      );
      final first = (await store.attachment(t.attachments[0].id))!;
      expect(first.mimeType, 'image/png');
      expect(first.turnId, t.id);
      expect(first.bytes, [0x89, 0x50, 0x4E, 0x47]);
      final second = (await store.attachment(t.attachments[1].id))!;
      expect(second.mimeType, 'image/jpeg');
      expect(second.bytes, [0xFF, 0xD8, 0xFF]);
      expect(await store.attachment(9999), isNull);
    });

    test('attachment ids are unique across turns', () async {
      await store.ensureRoom();
      final a = await store.appendTurn(roomId: kGeneralRoomId, role: TurnRole.user, content: 'a', attachments: const [png]);
      final b = await store.appendTurn(roomId: kGeneralRoomId, role: TurnRole.user, content: 'b', attachments: const [png]);
      expect(a.attachments.single.id, greaterThan(0));
      expect(b.attachments.single.id, isNot(a.attachments.single.id));
    });

    test('a turn without attachments has an empty list and is otherwise unchanged', () async {
      await store.ensureRoom();
      final t = await store.appendTurn(
        roomId: kGeneralRoomId,
        role: TurnRole.assistant,
        voice: 'lead',
        model: 'claude:opus',
        content: 'answer',
      );
      final back = (await store.turn(t.id))!;
      expect(back.attachments, isEmpty);
      expect(back.role, TurnRole.assistant);
      expect(back.voice, 'lead');
      expect(back.model, 'claude:opus');
      expect(back.content, 'answer');
      expect(back.state, TurnState.ok);
      expect(back.error, '');
      expect(back.toJson().containsKey('attachments'), isFalse);
    });

    test('updateTurnState to failed keeps the attachment metadata', () async {
      await store.ensureRoom();
      final t = await store.appendTurn(
        roomId: kGeneralRoomId,
        role: TurnRole.user,
        content: 'images',
        attachments: const [png, jpeg],
      );
      final failed = await store.updateTurnState(t.id, state: TurnState.failed, error: 'boom');
      expect(failed.state, TurnState.failed);
      expectMeta(failed.attachments);
      expectMeta((await store.turn(t.id))!.attachments);
    });

    test('migrations: versions 1, 2, 3 and v3 creates the turn_attachments table without touching turns', () {
      expect(kRoomMigrations.map((m) => m.version).toList(), [1, 2, 3]);
      final v3 = kRoomMigrations.firstWhere((m) => m.version == 3);
      expect(v3.statements, hasLength(2));
      final table = v3.statements.first;
      expect(table, contains('create table if not exists turn_attachments'));
      expect(table, contains('turn_id bigint not null references turns(id)'));
      expect(table, contains('mime_type'));
      expect(table, contains('size_bytes'));
      expect(table, contains('data bytea'));
      expect(table, contains('created_at'));
      expect(v3.statements[1], contains('on turn_attachments (turn_id'));
      expect(v3.statements.any((s) => s.contains('alter table turns')), isFalse);
    });
  });
}
