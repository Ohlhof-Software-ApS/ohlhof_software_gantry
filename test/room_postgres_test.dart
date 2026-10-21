import 'dart:io';

import 'package:ohlhof_software_gantry/src/room/postgres_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/room_migrations.dart';
import 'package:ohlhof_software_gantry/src/room/room_models.dart';
import 'package:postgres/postgres.dart';
import 'package:test/test.dart';

/// The only environment variable the Postgres integration tests read their database URL from.
const _testDbEnv = 'ROOM_TEST_DB_URL';

/// The trimmed `ROOM_TEST_DB_URL` of the process environment, or null when missing or empty.
String? _testDbUrl() {
  final v = Platform.environment[_testDbEnv]?.trim();
  return v == null || v.isEmpty ? null : v;
}

void main() {
  final url = _testDbUrl();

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
      final createdRooms = <String>[];
      final createdEscalations = <String>[];

      setUpAll(() async {
        store = await PostgresRoomStore.connect(url!);
      });

      tearDown(() async {
        final conn = store.connection;
        Future<void> run(String sql, Map<String, Object?> params) async {
          await conn.execute(Sql.named(sql), parameters: params);
        }

        for (final r in createdRooms.reversed) {
          final p = {'r': r};
          await run(
            'delete from artefact_refs where room_id = @r or turn_id in (select id from turns where room_id = @r)',
            p,
          );
          await run(
            'delete from turn_summaries where room_id = @r or turn_id in (select id from turns where room_id = @r)',
            p,
          );
          await run('delete from journal where room_id = @r', p);
          await run('delete from actions where room_id = @r', p);
          await run('delete from turns where room_id = @r', p);
          await run('delete from rooms where id = @r', p);
        }
        for (final e in createdEscalations) {
          await run('delete from escalation_decisions where escalation_id = @e', {'e': e});
        }
        createdRooms.clear();
        createdEscalations.clear();
      });

      tearDownAll(() async {
        await store.close();
      });

      String stamp() => '${DateTime.now().microsecondsSinceEpoch}';

      Future<Room> room(String workspace) async {
        final r = await store.ensureRoom(workspace: workspace);
        if (!createdRooms.contains(r.id)) createdRooms.add(r.id);
        return r;
      }

      test('migrations are recorded, idempotent and create tables plus GIN indexes', () async {
        expect(await applyRoomMigrations(store.connection), isEmpty);
        final versions = await store.connection.execute('select version from $kSchemaVersionTable');
        final applied = {for (final r in versions) (r[0] as num).toInt()};
        expect(applied, containsAll([for (final m in kRoomMigrations) m.version]));
        expect(applied, contains(2));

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
        final ws = 'gantrytest-$s';
        final r = await room(ws);
        expect(r.id, Room.idFor(ws));
        expect((await store.ensureRoom(workspace: ws)).id, r.id);
        expect((await store.room(r.id))!.workspace, ws);
        final generalExisted = await store.room(kGeneralRoomId) != null;
        final general = await store.ensureRoom();
        if (!generalExisted) createdRooms.add(kGeneralRoomId);
        expect(general.id, kGeneralRoomId);

        final t1 = await store.appendTurn(roomId: r.id, role: TurnRole.user, content: 'first $s');
        final t2 = await store.appendTurn(
          roomId: r.id,
          role: TurnRole.assistant,
          voice: 'lead',
          model: 'claude:opus',
          content: 'second $s',
        );
        final t3 = await store.appendTurn(roomId: r.id, role: TurnRole.user, content: 'third $s');
        expect(t2.id, greaterThan(t1.id));

        final fetched = (await store.turn(t2.id))!;
        expect(fetched.voice, 'lead');
        expect(fetched.model, 'claude:opus');
        expect(fetched.role, TurnRole.assistant);
        expect(fetched.content, 'second $s');
        expect(fetched.roomId, r.id);

        final last = await store.listTurns(r.id, last: 2);
        expect([for (final t in last) t.id], [t2.id, t3.id]);
        expect(await store.countTurns(r.id), 3);
        await expectLater(
          store.appendTurn(roomId: 'missing-$s', role: TurnRole.user, content: 'x'),
          throwsA(isA<RoomStoreException>()),
        );
      });

      test('summary, journal, artefact ref and escalation decision round-trip', () async {
        final s = stamp();
        final r = await room('gantrytest-$s');
        final turn = await store.appendTurn(roomId: r.id, role: TurnRole.user, content: 'turn $s');

        await store.addSummary(
          TurnSummary.fromJson({
            'roomId': r.id,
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
        expect(await store.listSummaries(r.id), hasLength(1));

        await store.upsertJournal(roomId: r.id, day: '2026-10-19', content: 'old');
        await store.upsertJournal(roomId: r.id, day: '2026-10-19', content: 'new');
        final journal = await store.listJournal(r.id);
        expect(journal, hasLength(1));
        expect((await store.journalFor(r.id, '2026-10-19'))!.content, 'new');

        await store.addArtefactRef(
          ArtefactRef.fromJson({
            'roomId': r.id,
            'turnId': turn.id,
            'tool': 'read',
            'ref': 'pkg/lib/a.dart:1',
            'content': 'line',
          }),
        );
        final refs = await store.artefactRefsForTurn(turn.id);
        expect(refs, hasLength(1));
        expect(refs.single.tool, 'read');

        final escalationId = 'gantrytest-run-$s.e1';
        createdEscalations.add(escalationId);
        final first = await store.saveEscalationDecision(
          EscalationDecision.fromJson({
            'escalationId': escalationId,
            'runId': 'gantrytest-run-$s',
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
        final roomA = await room('gantrytest-a-$s');
        final roomB = await room('gantrytest-b-$s');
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
        final r = await room('gantrytest-or-$s');
        await store.appendTurn(roomId: r.id, role: TurnRole.user, content: 'the postgres rollout $s');
        final hits = await store.search('unrelated postgres words', roomId: r.id);
        expect(hits, isNotEmpty);
        expect(await store.search('& | !', roomId: r.id), isEmpty);
      });

      test('actions persist argv, exit code and tail across status changes', () async {
        final s = stamp();
        final r = await room('gantrytest-$s');
        final proposed = await store.saveAction(
          RoomAction(
            roomId: r.id,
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
            roomId: r.id,
            kind: ActionKind.cancel,
            argv: const ['gantry', 'cancel', 'r1'],
            status: ActionStatus.rejected,
            proposedAt: DateTime.now().toUtc(),
          ),
        );
        expect((await store.action(rejected.id))!.status, ActionStatus.rejected);
        expect(await store.listActions(roomId: r.id, status: ActionStatus.rejected), hasLength(1));
        await expectLater(
          store.saveAction(rejected.copyWith(id: 999999999999)),
          throwsA(isA<RoomStoreException>()),
        );
      });

      test('failed turns: state and error persist, excludeFailed filters, retry reuses the turn', () async {
        final s = stamp();
        final r = await room('gantrytest-failed-$s');
        final u1 = await store.appendTurn(roomId: r.id, role: TurnRole.user, content: 'first $s');
        expect(u1.state, TurnState.ok);
        expect(u1.error, '');
        final a1 = await store.appendTurn(roomId: r.id, role: TurnRole.assistant, voice: 'lead', content: 'a $s');
        final u2 = await store.appendTurn(roomId: r.id, role: TurnRole.user, content: 'second $s');

        final failed = await store.updateTurnState(u1.id, state: TurnState.failed, error: 'provider timeout');
        expect(failed.id, u1.id);
        expect(failed.state, TurnState.failed);
        expect(failed.error, 'provider timeout');
        final back = (await store.turn(u1.id))!;
        expect(back.state, TurnState.failed);
        expect(back.error, 'provider timeout');

        expect([for (final t in await store.listTurns(r.id)) t.id], [u1.id, a1.id, u2.id]);
        expect([for (final t in await store.listTurns(r.id, excludeFailed: true)) t.id], [a1.id, u2.id]);
        expect(
          [for (final t in await store.listTurns(r.id, last: 3, excludeFailed: true)) t.id],
          [a1.id, u2.id],
        );
        expect(
          [for (final t in await store.listTurns(r.id, last: 1, excludeFailed: true)) t.id],
          [u2.id],
        );

        final before = await store.countTurns(r.id);
        final retried = await store.updateTurnState(u1.id, state: TurnState.ok);
        expect(retried.id, u1.id);
        expect(retried.state, TurnState.ok);
        expect(retried.error, '');
        expect(await store.countTurns(r.id), before);

        await expectLater(
          store.updateTurnState(999999999999, state: TurnState.failed, error: 'x'),
          throwsA(isA<RoomStoreException>()),
        );
      });

      test('tool trace: arguments and truncated survive the round trip, defaults are empty and false', () async {
        final s = stamp();
        final r = await room('gantrytest-trace-$s');
        final answer = await store.appendTurn(roomId: r.id, role: TurnRole.assistant, voice: 'lead', content: 'a $s');
        final withTrace = await store.addArtefactRef(
          ArtefactRef(
            roomId: r.id,
            turnId: answer.id,
            tool: 'read',
            ref: '[artefact lib/x.dart:10]',
            content: '10: bounded content',
            created: DateTime.now().toUtc(),
            arguments: 'lib/x.dart:10',
            truncated: true,
          ),
        );
        final plain = await store.addArtefactRef(
          ArtefactRef(
            roomId: r.id,
            turnId: answer.id,
            tool: 'run_list',
            ref: '[artefact run_list]',
            content: 'no runs',
            created: DateTime.now().toUtc(),
          ),
        );
        expect(withTrace.arguments, 'lib/x.dart:10');
        expect(withTrace.truncated, isTrue);

        final refs = await store.artefactRefsForTurn(answer.id);
        expect([for (final x in refs) x.id], [withTrace.id, plain.id]);
        expect(refs.first.tool, 'read');
        expect(refs.first.ref, '[artefact lib/x.dart:10]');
        expect(refs.first.content, '10: bounded content');
        expect(refs.first.arguments, 'lib/x.dart:10');
        expect(refs.first.truncated, isTrue);
        expect(refs.last.arguments, '');
        expect(refs.last.truncated, isFalse);
        expect((await store.artefactRef(withTrace.id))!.truncated, isTrue);
      });
    },
    skip: url == null ? 'set $_testDbEnv to run the Postgres room store integration tests' : false,
  );
}
