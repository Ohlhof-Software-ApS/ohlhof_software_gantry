import 'package:ohlhof_software_gantry/src/room/memory_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/room_call_record.dart';
import 'package:ohlhof_software_gantry/src/room/room_migrations.dart';
import 'package:test/test.dart';

final DateTime _epoch = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

RoomCallRecord _rec(
  String room, {
  int? turnId,
  int inTok = 0,
  int outTok = 0,
  double? cost,
  DateTime? created,
  String request = 'BODY',
}) =>
    RoomCallRecord(
      roomId: room,
      turnId: turnId,
      voice: 'lead',
      route: 'claude:opus',
      model: 'opus',
      inputTokens: inTok,
      outputTokens: outTok,
      costUsd: cost,
      request: request,
      created: created ?? _epoch,
    );

void main() {
  late DateTime now;
  late MemoryRoomStore store;

  setUp(() {
    now = DateTime.utc(2026, 10, 21, 12);
    store = MemoryRoomStore(clock: () => now);
  });

  test('round trip keeps every field; list omits the request, get returns it', () async {
    final saved = await store.saveCallRecord(
      RoomCallRecord(
        roomId: 'general',
        turnId: 7,
        voice: 'critic',
        route: 'claude:sonnet',
        model: 'sonnet',
        inputTokens: 1200,
        outputTokens: 300,
        costUsd: 0.012,
        durationMs: 845,
        error: 'boom',
        request: 'REQ BODY',
        created: _epoch,
      ),
    );
    expect(saved.id, greaterThan(0));
    expect(saved.created, now);

    final got = (await store.callRecord(saved.id))!;
    expect(got.roomId, 'general');
    expect(got.turnId, 7);
    expect(got.voice, 'critic');
    expect(got.route, 'claude:sonnet');
    expect(got.model, 'sonnet');
    expect(got.inputTokens, 1200);
    expect(got.outputTokens, 300);
    expect(got.costUsd, 0.012);
    expect(got.durationMs, 845);
    expect(got.error, 'boom');
    expect(got.failed, isTrue);
    expect(got.request, 'REQ BODY');
    expect(got.created, now);

    final listed = await store.listCallRecords(roomId: 'general', turnId: 7);
    expect(listed, hasLength(1));
    expect(listed.single.id, saved.id);
    expect(listed.single.request, '');
    expect(listed.single.costUsd, 0.012);

    expect(got.toJson(includeRequest: false).containsKey('request'), isFalse);
    expect(got.toJson()['request'], 'REQ BODY');
    expect(RoomCallRecord.fromJson(got.toJson()).toJson(), got.toJson());
    expect(await store.callRecord(9999), isNull);
  });

  test('fromJson is tolerant', () {
    final r = RoomCallRecord.fromJson({'room': 'x', 'voice': 'lead', 'created': 'garbage'});
    expect(r.id, 0);
    expect(r.turnId, isNull);
    expect(r.costUsd, isNull);
    expect(r.inputTokens, 0);
    expect(r.created, _epoch);
  });

  test('filters by room and turn, newest first', () async {
    final a1 = await store.saveCallRecord(_rec('a', turnId: 1));
    final a2 = await store.saveCallRecord(_rec('a', turnId: 2));
    final b1 = await store.saveCallRecord(_rec('b', turnId: 1));
    final aBg = await store.saveCallRecord(_rec('a'));

    List<int> ids(List<RoomCallRecord> l) => [for (final r in l) r.id];
    expect(ids(await store.listCallRecords()), [aBg.id, b1.id, a2.id, a1.id]);
    expect(ids(await store.listCallRecords(roomId: 'a')), [aBg.id, a2.id, a1.id]);
    expect(ids(await store.listCallRecords(turnId: 1)), [b1.id, a1.id]);
    expect(ids(await store.listCallRecords(roomId: 'a', turnId: 1)), [a1.id]);
    expect(await store.listCallRecords(roomId: 'zzz'), isEmpty);
    for (final r in await store.listCallRecords()) {
      expect(r.request, '');
    }
  });

  test('usage totals per call, room and day', () async {
    final day1 = DateTime.utc(2026, 10, 20, 9);
    final day2 = DateTime.utc(2026, 10, 21, 9);
    await store.saveCallRecord(_rec('a', turnId: 1, inTok: 10, outTok: 1, cost: 0.01, created: day1));
    await store.saveCallRecord(_rec('a', turnId: 2, inTok: 20, outTok: 2, cost: 0.02, created: day2));
    await store.saveCallRecord(_rec('b', inTok: 30, outTok: 3, created: day2));

    final u = await store.callUsage();
    expect(u.calls, hasLength(3));
    for (final r in u.calls) {
      expect(r.request, '');
    }
    expect(u.calls.first.created, day1);
    expect(u.total.calls, 3);
    expect(u.total.inputTokens, 60);
    expect(u.total.outputTokens, 6);
    expect(u.total.costUsd, closeTo(0.03, 1e-9));
    expect(u.total.unknownCostCalls, 1);

    expect(u.byRoom['a']!.calls, 2);
    expect(u.byRoom['a']!.inputTokens, 30);
    expect(u.byRoom['a']!.costUsd, closeTo(0.03, 1e-9));
    expect(u.byRoom['b']!.calls, 1);
    expect(u.byRoom['b']!.unknownCostCalls, 1);
    expect(u.byRoom['b']!.costUsd, 0);

    expect(u.byDay['2026-10-20']!.calls, 1);
    expect(u.byDay['2026-10-20']!.costUsd, closeTo(0.01, 1e-9));
    expect(u.byDay['2026-10-21']!.calls, 2);
    expect(u.byDay['2026-10-21']!.inputTokens, 50);
    expect(u.byDay['2026-10-21']!.outputTokens, 5);

    final byDay = await store.callUsage(day: '2026-10-21');
    expect(byDay.total.calls, 2);
    expect(byDay.total.inputTokens, 50);

    final byRoom = await store.callUsage(roomId: 'b');
    expect(byRoom.total.calls, 1);
    expect(byRoom.byRoom.keys, ['b']);

    final both = await store.callUsage(roomId: 'a', day: '2026-10-20');
    expect(both.total.calls, 1);

    final json = u.toJson();
    expect((json['calls'] as List).first, isNot(contains('request')));
    expect((json['total'] as Map)['calls'], 3);
  });

  test('pruning removes only records older than the retention', () async {
    final old = await store.saveCallRecord(_rec('a', created: now.subtract(const Duration(days: 31))));
    final recent = await store.saveCallRecord(_rec('a', created: now.subtract(const Duration(days: 29))));
    final removed = await store.pruneCallRecords(olderThan: callRecordRetentionCutoff(now));
    expect(removed, 1);
    expect(await store.callRecord(old.id), isNull);
    expect(await store.callRecord(recent.id), isNotNull);
    expect(await store.listCallRecords(), hasLength(1));
  });

  test('helpers', () {
    expect(callRecordDayKey(DateTime.utc(2026, 1, 2, 23, 59)), '2026-01-02');
    expect(callRecordRetentionCutoff(DateTime.utc(2026, 10, 31)), DateTime.utc(2026, 10, 1));
    expect(kCallRecordRetentionDays, 30);
  });

  test('migration 4 adds room_calls additively after the released migrations', () {
    expect([for (final m in kRoomMigrations) m.version], [1, 2, 3]);
    expect([for (final m in kAllRoomMigrations) m.version], [1, 2, 3, 4]);
    final last = kAllRoomMigrations.last;
    expect(last.version, 4);
    expect(identical(last, kRoomCallRecordsMigration), isTrue);
    expect(last.statements.any((s) => s.contains('room_calls')), isTrue);
    expect(last.statements.every((s) => s.contains('if not exists')), isTrue);
  });
}
