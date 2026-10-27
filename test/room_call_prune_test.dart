import 'package:ohlhof_software_gantry/src/room/memory_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/room_call_record.dart';
import 'package:ohlhof_software_gantry/src/room/room_server_entry.dart';
import 'package:ohlhof_software_gantry/src/room/spend_service.dart';
import 'package:test/test.dart';

void main() {
  test('prune clears only the request of old call records; metadata and spend totals stay', () async {
    final store = MemoryRoomStore();
    final now = DateTime.now().toUtc();
    final oldTime = now.subtract(const Duration(days: 40));
    final recentTime = now.subtract(const Duration(days: 1));
    await store.saveCallRecord(
      RoomCallRecord(
        roomId: 'ws-demo',
        turnId: 7,
        voice: 'lead',
        route: 'claude:claude-x',
        model: 'claude-x',
        inputTokens: 1200,
        outputTokens: 300,
        costUsd: 0.42,
        durationMs: 1500,
        request: '{"input":"old request"}',
        created: oldTime,
      ),
    );
    final recent = await store.saveCallRecord(
      RoomCallRecord(
        roomId: 'ws-demo',
        turnId: 9,
        voice: 'lead',
        model: 'claude-x',
        inputTokens: 10,
        outputTokens: 5,
        costUsd: 0.01,
        request: '{"input":"recent request"}',
        created: recentTime,
      ),
    );

    final pruned = await pruneCallRequests(store, olderThan: now.subtract(kCallRecordRetention));
    expect(pruned, 1);

    final all = await store.listCallRecords();
    expect(all, hasLength(2));
    final old = all.firstWhere((r) => r.turnId == 7);
    expect(old.roomId, 'ws-demo');
    expect(old.voice, 'lead');
    expect(old.route, 'claude:claude-x');
    expect(old.model, 'claude-x');
    expect(old.inputTokens, 1200);
    expect(old.outputTokens, 300);
    expect(old.costUsd, closeTo(0.42, 1e-9));
    expect(old.durationMs, 1500);
    expect(old.created.toUtc(), oldTime);
    final oldFull = await store.callRecord(old.id);
    expect(oldFull, isNotNull);
    expect(oldFull!.request, isEmpty);

    final recentFull = await store.callRecord(recent.id);
    expect(recentFull!.request, '{"input":"recent request"}');

    final local = oldTime.toLocal();
    final from = DateTime(local.year, local.month, 1);
    final to = DateTime(local.year, local.month + 1, 1);
    final totals = await SpendService(store: store).totalsJson(from: from, to: to, group: 'month');
    final total = (totals['total'] as Map)['total'] as Map;
    final inMonth = recentTime.isBefore(to) && !recentTime.isBefore(from);
    expect(total['calls'], inMonth ? 2 : 1);
    expect(total['costUsd'] as double, closeTo(inMonth ? 0.43 : 0.42, 1e-9));
    expect(total['inputTokens'], inMonth ? 1210 : 1200);

    final again = await pruneCallRequests(store, olderThan: now.subtract(kCallRecordRetention));
    expect(again, 0);
    expect(await store.listCallRecords(), hasLength(2));
  });
}
