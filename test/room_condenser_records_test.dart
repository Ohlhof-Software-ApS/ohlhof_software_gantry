import 'dart:io';

import 'package:ohlhof_software_ai_core/usage.dart';
import 'package:ohlhof_software_gantry/src/config/run_config.dart';
import 'package:ohlhof_software_gantry/src/room/condenser.dart';
import 'package:ohlhof_software_gantry/src/room/memory_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/path_roots.dart';
import 'package:ohlhof_software_gantry/src/room/room_models.dart';
import 'package:ohlhof_software_gantry/src/room/room_redactor.dart';
import 'package:ohlhof_software_gantry/src/room/room_service.dart';
import 'package:ohlhof_software_gantry/src/room/voice_caller.dart';
import 'package:ohlhof_software_gantry/src/room/voice_config.dart';
import 'package:test/test.dart';

import 'support/fake_provider.dart';

void main() {
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_condenser_records_');
  });

  tearDown(() {
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {
      // Best effort cleanup.
    }
  });

  test('a condensation in room A records a background call for A only and counts in usage', () async {
    final store = MemoryRoomStore();
    final roomA = await store.ensureRoom(workspace: 'a');
    final roomB = await store.ensureRoom(workspace: 'b');
    final created = DateTime.utc(2026, 10, 21, 10);
    for (final room in [roomA, roomB]) {
      for (var i = 0; i < 3; i++) {
        await store.appendTurn(roomId: room.id, role: TurnRole.user, content: 'turn $i of ${room.id}', created: created);
      }
    }

    final provider = FakeProvider('fake', [
      <String, dynamic>{'summaries': <Object>[]},
    ]);
    final config = VoiceConfig.defaults(
      tmp.path,
      defaultRoute: const RouteSpec(role: 'room', providerId: 'fake', model: 'test-model'),
    );
    final caller = VoiceCaller(config: config, providers: {'fake': provider}, roots: PathRoots([tmp.path]));
    final clock = DateTime.utc(2026, 10, 21, 12);
    final prices = PriceTable({'test-model': const TokenPrice(1, 2)});
    final perRoom = roomVoiceInvokeFor(
      caller,
      now: () => clock,
      prices: prices,
      store: store,
      redactor: RoomRedactor.none(),
    );
    final condenser = Condenser(store, perRoom(''), windowTurns: 1, invokeForRoom: perRoom);

    await condenser.condenseAfterAnswer(roomA.id, now: clock);

    expect(provider.requests, hasLength(1));
    final recordsA = await store.listCallRecords(roomId: roomA.id);
    expect(recordsA, hasLength(1));
    final record = recordsA.single;
    expect(record.turnId, isNull);
    expect(record.voice, 'condenser');
    expect(record.route, 'fake:test-model');
    expect(record.inputTokens, provider.inputTokens);
    expect(await store.listCallRecords(roomId: roomB.id), isEmpty);

    final full = await store.callRecord(record.id);
    expect(full, isNotNull);
    expect(full!.request, contains('condenser'));

    final usage = await store.callUsage(roomId: roomA.id, day: '2026-10-21');
    expect(usage.total.calls, 1);
    expect(usage.byRoom[roomA.id]?.calls, 1);
    expect(usage.byRoom[roomA.id]?.inputTokens, record.inputTokens);
    expect(usage.byRoom[roomA.id]?.outputTokens, record.outputTokens);
    expect(usage.byRoom[roomA.id]?.costUsd, record.costUsd ?? 0);
    expect(usage.byDay['2026-10-21']?.calls, 1);
    final usageB = await store.callUsage(roomId: roomB.id, day: '2026-10-21');
    expect(usageB.total.calls, 0);
  });
}
