import 'dart:io';

import 'package:ohlhof_software_gantry/src/room/postgres_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/room_migrations.dart';
import 'package:ohlhof_software_gantry/src/room/room_models.dart';
import 'package:test/test.dart';

void main() {
  final url = PostgresRoomStore.urlFromEnv(Platform.environment);

  group('connection string', () {
    test('urlFromEnv returns null for a missing or empty value and trims', () {
      expect(PostgresRoomStore.urlFromEnv(const {}), isNull);
      expect(PostgresRoomStore.urlFromEnv(const {'ROOM_DB_URL': ''}), isNull);
      expect(PostgresRoomStore.urlFromEnv(const {'ROOM_DB_URL': '   '}), isNull);
      expect(
        PostgresRoomStore.urlFromEnv(const {'ROOM_DB_URL': ' postgres://u@h/db '}),
        'postgres://u@h/db',
      );
    });

    test('a malformed URL throws ArgumentError without the password', () async {
      await expectLater(PostgresRoomStore.connect('not a url'), throwsArgumentError);
      await expectLater(
        PostgresRoomStore.connect('mysql://user:s3cretpw@localhost/db'),
        throwsA(
          isA<ArgumentError>().having((e) => '${e.message}', 'message', allOf(contains('ROOM_DB_URL'), isNot(contains('s3cretpw')))),
        ),
      );
      await expectLater(
        PostgresRoomStore.connect('postgres://user:s3cretpw@localhost'),
        throwsA(isA<ArgumentError>().having((e) => '${e.message}', 'message', isNot(contains('s3cretpw')))),
      );
    });
  });

  group('tsQueryOf', () {
    test('joins the tokens with OR', () {
      expect(PostgresRoomStore.tsQueryOf('Postgres migration!'), 'postgres | migration');
    });

    test('drops every to_tsquery syntax character', () {
      expect(PostgresRoomStore.tsQueryOf('a & b | !c'), 'a | b | c');
    });

    test('blank and punctuation-only queries give null', () {
      expect(PostgresRoomStore.tsQueryOf('  '), isNull);
      expect(PostgresRoomStore.tsQueryOf('!!!'), isNull);
    });
  });

  group(
    'PostgresRoomStore',
    () {
      late PostgresRoomStore store;

      setUpAll(() async {
        store = await PostgresRoomStore.connect(url!);
      });

      tearDownAll(() async {
        await store.close();
      });

      String stamp() => '${DateTime.now().microsecondsSinceEpoch}';

      test('migrations are recorded, idempotent and create tables plus GIN indexes', () async {
        expect(await applyRoomMigrations(store.connection), isEmpty);
        final versions = await store.connection.execute('select version from $kSchemaVersionTable');
        final applied = {for (final r in versions) (r[0] as num).toInt()};
        expect(applied, containsAll([for (final m in kRoomMigrations) m.version]));

        final tables = await store.connection.execute(
          'select table_name from information_schema.tables where table_schema = current_schema()',
        );
        final names = {for (final r in tables) '${r[0]}'};
        expect(
          names,
          containsAll(['rooms', 'turns', 'turn_summaries', 'journal', 'artefact_refs', 'actions', 'escalation_decisions']),
        );

        final indexes = await store.connection.execute(
          "select tablename, indexdef from pg_indexes where indexname in "
          "('turns_search_idx', 'turn_summaries_search_idx', 'journal_search_idx')",
        );
        final byTable = {for (final r in indexes) '${r[0]}': '${r[1]}'.toLowerCase()};
        for (final t in ['turns', 'turn_summaries', 'journal']) {
          expect(byTable[t], contains('gin'), reason: t);
        }
      });

      test('rooms and turns round-trip with last-N ordering', () async {
        final s = stamp();
        final room = await store.ensureRoom(workspace: 'pgtest-$s');
        expect(room.id, Room.idFor('pgtest-$s'));
        expect((await store.ensureRoom(workspace: 'pgtest-$s')).id, room.id);
        expect((await store.room(room.id))!.workspace, 'pgtest-$s');
        final general = await store.ensureRoom();
        expect(general.id, kGeneralRoomId);

        final t1 = await store.appendTurn(roomId: room.id, role: TurnRole.user, content: 'first $s');
        final t2 = await store.appendTurn(
          roomId: room.id,
          role: TurnRole.assistant,
          voice: 'lead',
          model: 'claude:opus',
          content: 'second $s',
        );
        final t3 = await store.appendTurn(roomId: room.id, role: TurnRole.user, content: 'third $s');
        expect(t2.id, greaterThan(t1.id));

        final fetched = (await store.turn(t2.id))!;
        expect(fetched.voice, 'lead');
        expect(fetched.model, 'claude:opus');
        expect(fetched.role, TurnRole.assistant);
        expect(fetched.content, 'second $s');
        expect(fetched.roomId, room.id);

        final last = await store.listTurns(room.id, last: 2);
        expect([for (final t in last) t.id], [t2.id, t3.id]);
        expect(await store.countTurns(room.id), 3);
        expect(
          () => store.appendTurn(roomId: 'missing-$s', role: TurnRole.user, content: 'x'),
          throwsA(isA<RoomStoreException>()),
        );
      });

      test('summary, journal, artefact ref and escalation decision round-trip', () async {
        final s = stamp();
        final room = await store.ensureRoom(workspace: 'pgtest-$s');
        final turn = await store.appendTurn(roomId: room.id, role: TurnRole.user, content: 'turn $s');

        await store.addSummary(
          TurnSummary.fromJson({
            'roomId': room.id,
            'turnId': turn.id,
            'consensus': 'agreed $s',
            'decisions': ['use postgres'],
            'status': 'open',
            'openPoints': ['none'],
            'tags': ['store'],
          }),
        );
        final summary = await store.summaryForTurn(turn.id);
        expect(summary, isNotNull);
        expect(summary!.turnId, turn.id);
        expect(summary.decisions, ['use postgres']);
        expect(await store.listSummaries(room.id), hasLength(1));

        await store.upsertJournal(roomId: room.id, day: '2026-10-19', content: 'old');
        await store.upsertJournal(roomId: room.id, day: '2026-10-19', content: 'new');
        final journal = await store.listJournal(room.id);
        expect(journal, hasLength(1));
        expect((await store.journalFor(room.id, '2026-10-19'))!.content, 'new');

        await store.addArtefactRef(
          ArtefactRef.fromJson({
            'roomId': room.id,
            'turnId': turn.id,
            'tool': 'read',
            'ref': 'pkg/lib/a.dart:1',
            'content': 'line',
          }),
        );
        final refs = await store.artefactRefsForTurn(turn.id);
        expect(refs, hasLength(1));
        expect(refs.single.tool, 'read');

        final escalationId = 'run-$s.e1';
        final first = await store.saveEscalationDecision(
          EscalationDecision.fromJson({
            'escalationId': escalationId,
            'runId': 'run-$s',
            'category': 'other',
            'recommendation': 'yes',
            'draftAnswer': 'draft',
            'finalText': 'final',
            'finalOption': 'yes',
          }),
        );
        await store.saveEscalationDecision(first.copyWith(outcome: 'succeeded'));
        final stored = (await store.escalationDecision(escalationId))!;
        expect(stored.outcome, 'succeeded');
        expect(stored.draftAnswer, 'draft');
        expect(stored.id, first.id);
      });

      test('full-text search finds turns, summaries and journal and honours the room filter', () async {
        final s = stamp();
        final word = 'zebra$s';
        final roomA = await store.ensureRoom(workspace: 'pgtest-$s');
        final roomB = await store.ensureRoom(workspace: 'pgtestb-$s');
        final turn = await store.appendTurn(roomId: roomA.id, role: TurnRole.user, content: 'talk about $word');
        await store.addSummary(
          TurnSummary.fromJson({'roomId': roomA.id, 'turnId': turn.id, 'consensus': 'the $word plan'}),
        );
        await store.upsertJournal(roomId: roomA.id, day: '2026-10-20', content: 'journal $word');
        await store.appendTurn(roomId: roomB.id, role: TurnRole.user, content: 'other $word');

        final scoped = await store.search(word, roomId: roomA.id);
        expect(scoped, hasLength(3));
        expect({for (final h in scoped) h.kind}, {SearchKind.turn, SearchKind.summary, SearchKind.journal});
        expect(await store.search(word), hasLength(4));
        expect(await store.search('unrelated$s'), isEmpty);
        expect(await store.search('   '), isEmpty);
      });

      test('search ORs the query terms and never raises on to_tsquery syntax characters', () async {
        final s = stamp();
        final room = await store.ensureRoom(workspace: 'pgtestor-$s');
        await store.appendTurn(roomId: room.id, role: TurnRole.user, content: 'the postgres rollout $s');
        final hits = await store.search('unrelated postgres words', roomId: room.id);
        expect(hits, isNotEmpty);
        expect(await store.search('& | !', roomId: room.id), isEmpty);
      });

      test('actions persist argv, exit code and tail across status changes', () async {
        final s = stamp();
        final room = await store.ensureRoom(workspace: 'pgtest-$s');
        final proposed = await store.saveAction(
          RoomAction(
            roomId: room.id,
            kind: ActionKind.run,
            argv: const ['gantry', 'run', 'x.run.yaml'],
            proposedAt: DateTime.now().toUtc(),
          ),
        );
        expect(proposed.id, isNot(0));
        final approved = await store.saveAction(
          proposed.copyWith(status: ActionStatus.approved, approvedAt: DateTime.now().toUtc()),
        );
        await store.saveAction(
          approved.copyWith(
            status: ActionStatus.executed,
            executedAt: DateTime.now().toUtc(),
            exitCode: 0,
            outputTail: 'done',
          ),
        );
        final stored = (await store.action(proposed.id))!;
        expect(stored.status, ActionStatus.executed);
        expect(stored.argv, ['gantry', 'run', 'x.run.yaml']);
        expect(stored.exitCode, 0);
        expect(stored.outputTail, 'done');

        final rejected = await store.saveAction(
          RoomAction(
            roomId: room.id,
            kind: ActionKind.cancel,
            argv: const ['gantry', 'cancel', 'r1'],
            status: ActionStatus.rejected,
            proposedAt: DateTime.now().toUtc(),
          ),
        );
        expect((await store.action(rejected.id))!.status, ActionStatus.rejected);
        expect(await store.listActions(roomId: room.id, status: ActionStatus.rejected), hasLength(1));
        expect(
          () => store.saveAction(rejected.copyWith(id: 999999999999)),
          throwsA(isA<RoomStoreException>()),
        );
      });
    },
    skip: url == null
        ? 'ROOM_DB_URL is not set: Postgres integration tests skipped '
              '(set ROOM_DB_URL to a separate database such as gantry_room to run them)'
        : false,
  );
}
