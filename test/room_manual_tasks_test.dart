@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:ohlhof_software_gantry/src/engine/run_state.dart';
import 'package:ohlhof_software_gantry/src/room/memory_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/room_manual_tasks.dart';
import 'package:ohlhof_software_gantry/src/room/room_migrations.dart';
import 'package:ohlhof_software_gantry/src/room/room_models.dart';
import 'package:ohlhof_software_gantry/src/server/run_queue.dart';
import 'package:test/test.dart';

const _plan =
    '{"workPackages":[{"index":1,"manualTasks":["Set ENV X","none",""]},'
    '{"index":2,"manualTasks":["Install pkg y","Set ENV X"]}]}';

void main() {
  late Directory tmp;
  late String home;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_manual_tasks_');
    home = tmp.resolveSymbolicLinksSync();
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  void makeRun(String id, RunStatus status, {String? plan}) {
    final dir = Directory('$home/runs/$id')..createSync(recursive: true);
    final state = RunState.fresh(runId: id)..status = status;
    RunQueue(home: home).writeState(id, state);
    if (plan != null) File('${dir.path}/derived.plan.json').writeAsStringSync(plan);
  }

  test('collecting a succeeded run yields the deduped tasks with kind other and empty target', () async {
    makeRun('2026-01-01_1200_ws_r1', RunStatus.succeeded, plan: _plan);
    final store = MemoryRoomStore();
    final collected = await collectManualTasks(store, home: home);
    expect(collected.map((t) => t.text).toList(), ['Set ENV X', 'Install pkg y']);
    final listed = await store.listManualTasks();
    expect(listed, hasLength(2));
    for (final t in listed) {
      expect(t.runId, '2026-01-01_1200_ws_r1');
      expect(t.kind, 'other');
      expect(t.target, '');
      expect(t.state, ManualTaskState.open);
      expect(t.id, greaterThan(0));
    }
    expect(listed.first.toJson().keys, ['id', 'runId', 'kind', 'target', 'text', 'state', 'created', 'updated']);
  });

  test('a second collect pass creates no duplicates', () async {
    makeRun('2026-01-01_1200_ws_r1', RunStatus.succeeded, plan: _plan);
    final store = MemoryRoomStore();
    await collectManualTasks(store, home: home);
    await collectManualTasks(store, home: home);
    expect(await store.listManualTasks(), hasLength(2));
  });

  test('a queued run contributes nothing', () async {
    makeRun('2026-01-02_1200_ws_q1', RunStatus.queued, plan: _plan);
    final store = MemoryRoomStore();
    expect(await collectManualTasks(store, home: home), isEmpty);
    expect(await store.listManualTasks(), isEmpty);
  });

  test('a finished run without or with a broken derived.plan.json contributes nothing', () async {
    makeRun('2026-01-03_1200_ws_a', RunStatus.failed);
    makeRun('2026-01-03_1300_ws_b', RunStatus.succeeded, plan: '{not json');
    final store = MemoryRoomStore();
    expect(await collectManualTasks(store, home: home), isEmpty);
    expect(await store.listManualTasks(), isEmpty);
    expect(readRunManualTasks('$home/runs/does-not-exist', 'x'), isEmpty);
  });

  test('state changes persist and survive a further collect pass', () async {
    makeRun('2026-01-01_1200_ws_r1', RunStatus.succeeded, plan: _plan);
    final store = MemoryRoomStore();
    await collectManualTasks(store, home: home);
    final tasks = await store.listManualTasks();
    final done = await store.setManualTaskState(tasks[0].id, ManualTaskState.done);
    expect(done.state, ManualTaskState.done);
    await store.setManualTaskState(tasks[1].id, ManualTaskState.dismissed);
    expect(await store.listManualTasks(state: ManualTaskState.open), isEmpty);

    await collectManualTasks(store, home: home);
    final after = await store.listManualTasks();
    expect(after, hasLength(2));
    expect(after[0].state, ManualTaskState.done);
    expect(after[1].state, ManualTaskState.dismissed);

    expect(() => store.setManualTaskState(tasks[0].id, 'weird'), throwsArgumentError);
    await expectLater(store.setManualTaskState(999, ManualTaskState.done), throwsA(isA<RoomStoreException>()));
  });

  test('migration 5 is appended after the earlier versions without editing them', () {
    expect(kCurrentRoomMigrations.last.version, 5);
    expect(kCurrentRoomMigrations.last, same(kRoomManualTasksMigration));
    for (var i = 1; i < kCurrentRoomMigrations.length; i++) {
      expect(kCurrentRoomMigrations[i].version, greaterThan(kCurrentRoomMigrations[i - 1].version));
    }
    for (var i = 0; i < kRoomMigrations.length; i++) {
      expect(kCurrentRoomMigrations[i], same(kRoomMigrations[i]));
    }
    expect(kCurrentRoomMigrations[kRoomMigrations.length], same(kRoomCallRecordsMigration));
    expect(kCurrentRoomMigrations.length, kAllRoomMigrations.length + 1);
    for (var i = 0; i < kAllRoomMigrations.length; i++) {
      expect(kCurrentRoomMigrations[i], same(kAllRoomMigrations[i]));
    }
  });
}
