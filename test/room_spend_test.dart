import 'dart:io';

import 'package:ohlhof_software_ai_core/usage.dart';
import 'package:ohlhof_software_gantry/src/events/run_event.dart';
import 'package:ohlhof_software_gantry/src/events/run_folder.dart';
import 'package:ohlhof_software_gantry/src/room/room_call_record.dart';
import 'package:ohlhof_software_gantry/src/room/run_spend_reader.dart';
import 'package:ohlhof_software_gantry/src/room/spend.dart';
import 'package:test/test.dart';

DateTime utc(DateTime t) => t.toUtc();

SpendEntry entry(
  String id,
  DateTime time,
  String source,
  String model,
  String ws,
  int input,
  double? cost, {
  bool computed = false,
}) => SpendEntry(
  id: id,
  time: time,
  source: source,
  model: model,
  workspace: ws,
  inputTokens: input,
  outputTokens: input ~/ 10,
  costUsd: cost,
  costComputed: computed,
);

void main() {
  late Directory tmp;
  final table = PriceTable({'test-model': const TokenPrice(1, 2)});

  setUp(() => tmp = Directory.systemTemp.createTempSync('room_spend_'));
  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  group('grouping', () {
    final entries = [
      entry('a', DateTime.utc(2026, 1, 12, 10), SpendSource.room, 'm1', 'alpha', 100, 1.0),
      entry('b', DateTime.utc(2026, 1, 14, 10), SpendSource.run, 'm2', 'beta', 200, 2.0, computed: true),
      entry('c', DateTime.utc(2026, 1, 18, 23), SpendSource.room, 'm1', 'alpha', 300, null),
      entry('d', DateTime.utc(2026, 1, 19, 1), SpendSource.run, 'm2', 'beta', 400, 4.0),
      entry('e', DateTime.utc(2026, 2, 3, 12), SpendSource.room, 'm2', 'alpha', 500, 5.0),
    ];

    test('by day', () {
      final p = aggregateSpend(entries, SpendGroup.day, toLocal: utc);
      expect(p.map((x) => x.key), ['2026-01-12', '2026-01-14', '2026-01-18', '2026-01-19', '2026-02-03']);
      expect(p[2].total.unknownCostCalls, 1);
      expect(p[2].total.costUsd, 0);
    });

    test('by ISO week', () {
      final p = aggregateSpend(entries, SpendGroup.week, toLocal: utc);
      expect(p.map((x) => x.key), ['2026-W03', '2026-W04', '2026-W06']);
      expect(p[0].total.calls, 3);
      expect(p[0].total.inputTokens, 600);
      expect(p[0].total.outputTokens, 60);
      expect(p[0].total.costUsd, closeTo(3.0, 1e-9));
      expect(p[0].total.unknownCostCalls, 1);
      expect(p[0].start, DateTime.utc(2026, 1, 12));
      expect(p[1].total.costUsd, closeTo(4.0, 1e-9));
      expect(p[2].total.costUsd, closeTo(5.0, 1e-9));
    });

    test('by month with splits', () {
      final p = aggregateSpend(entries, SpendGroup.month, toLocal: utc);
      expect(p.map((x) => x.key), ['2026-01', '2026-02']);
      final jan = p[0];
      expect(jan.total.calls, 4);
      expect(jan.total.inputTokens, 1000);
      expect(jan.total.costUsd, closeTo(7.0, 1e-9));
      expect(jan.total.computedCostCalls, 1);
      expect(jan.total.unknownCostCalls, 1);
      expect(jan.bySource['room']!.calls, 2);
      expect(jan.bySource['room']!.costUsd, closeTo(1.0, 1e-9));
      expect(jan.bySource['room']!.unknownCostCalls, 1);
      expect(jan.bySource['run']!.calls, 2);
      expect(jan.bySource['run']!.costUsd, closeTo(6.0, 1e-9));
      expect(jan.byModel['m1']!.costUsd, closeTo(1.0, 1e-9));
      expect(jan.byModel['m2']!.costUsd, closeTo(6.0, 1e-9));
      expect(jan.byWorkspace['alpha']!.calls, 2);
      expect(jan.byWorkspace['beta']!.costUsd, closeTo(6.0, 1e-9));
      expect(p[1].total.costUsd, closeTo(5.0, 1e-9));
      expect(totalOf(entries).calls, 5);
      expect(jan.toJson()['key'], '2026-01');
    });

    test('ISO week edge cases', () {
      expect(spendPeriodKey(DateTime.utc(2027, 1, 1), SpendGroup.week, toLocal: utc), '2026-W53');
      expect(spendPeriodKey(DateTime.utc(2026, 1, 1), SpendGroup.week, toLocal: utc), '2026-W01');
      expect(SpendGroup.tryParse(' Week '), SpendGroup.week);
      expect(SpendGroup.tryParse('year'), isNull);
    });
  });

  group('room source', () {
    test('recorded cost is kept', () {
      final e = SpendEntry.fromCallRecord(
        RoomCallRecord(
          id: 7,
          roomId: 'ws-demo',
          turnId: 3,
          voice: 'lead',
          model: 'test-model',
          inputTokens: 10,
          outputTokens: 5,
          costUsd: 0.25,
          created: DateTime.utc(2026, 1, 2),
        ),
        prices: table,
      );
      expect(e.id, 'call:7');
      expect(e.costUsd, 0.25);
      expect(e.costComputed, isFalse);
      expect(e.workspace, 'demo');
      expect(e.role, 'lead');
      expect(e.turnId, 3);
      expect(e.source, SpendSource.room);
    });

    test('missing cost is computed from the price table', () {
      final e = SpendEntry.fromCallRecord(
        RoomCallRecord(
          roomId: 'ws-demo',
          voice: 'lead',
          model: 'test-model',
          inputTokens: 1000000,
          outputTokens: 1000000,
          created: DateTime.utc(2026, 1, 2),
        ),
        prices: table,
      );
      expect(e.costUsd, closeTo(3.0, 1e-9));
      expect(e.costComputed, isTrue);
      expect(roomWorkspace('general'), '');
    });
  });

  group('run folder', () {
    test('events without costUsd are priced and marked computed', () async {
      final home = tmp.path;
      final folder = await RunFolder.create(home: home, workspace: 'demo', run: 'r1', now: DateTime.utc(2026, 3, 2, 10, 15));
      folder.append(RunEventType.callFinished, {
        'role': 'implement',
        'ok': true,
        'model': 'test-model',
        'route': 'p:test-model',
        'inputTokens': 1000000,
        'outputTokens': 500000,
        'thoughtsTokens': 500000,
        'durationMs': 1200,
      }, step: 'implement', now: DateTime.utc(2026, 3, 2, 10, 20));
      folder.append(RunEventType.callFinished, {
        'ok': false,
        'error': 'boom',
      }, step: 'implement', now: DateTime.utc(2026, 3, 2, 10, 21));
      folder.append(RunEventType.callFinished, {
        'role': 'review',
        'ok': true,
        'route': 'p:test-model',
        'inputTokens': 10,
        'outputTokens': 10,
        'costUsd': 0.42,
      }, step: 'review', now: DateTime.utc(2026, 3, 2, 10, 22));
      folder.append(RunEventType.info, {'message': 'x'}, now: DateTime.utc(2026, 3, 2, 10, 23));

      final reader = RunSpendReader(home: home, prices: table);
      final list = await reader.entries();
      expect(list, hasLength(3));
      for (final e in list) {
        expect(e.source, SpendSource.run);
        expect(e.workspace, 'demo');
        expect(e.runId, folder.runId);
      }
      expect(list[0].costUsd, 0.42);
      expect(list[0].costComputed, isFalse);
      expect(list[0].model, 'test-model');
      expect(list[1].ok, isFalse);
      expect(list[1].costUsd, 0);
      expect(list[1].costComputed, isTrue);
      expect(list[1].error, 'boom');
      final priced = list[2];
      expect(priced.outputTokens, 1000000);
      expect(priced.costUsd, closeTo(3.0, 1e-9));
      expect(priced.costComputed, isTrue);
      expect(priced.durationMs, 1200);
      expect(priced.role, 'implement');
      expect(priced.step, 'implement');
      expect(list[0].time.isAfter(list[1].time), isTrue);
      expect(list[1].time.isAfter(list[2].time), isTrue);
    });

    test('cache by events.jsonl mtime', () async {
      final home = tmp.path;
      final folder = await RunFolder.create(home: home, workspace: 'demo', run: 'r2', now: DateTime.utc(2026, 3, 2, 10, 15));
      folder.append(RunEventType.callFinished, {
        'ok': true,
        'model': 'test-model',
        'inputTokens': 1,
        'outputTokens': 1,
      }, step: 'implement', now: DateTime.utc(2026, 3, 2, 10, 20));
      final reader = RunSpendReader(home: home, prices: table);
      expect(await reader.entries(), hasLength(1));
      expect(await reader.entries(), hasLength(1));
      expect(reader.folderReads, 1);

      folder.append(RunEventType.callFinished, {
        'ok': true,
        'model': 'test-model',
        'inputTokens': 2,
        'outputTokens': 2,
      }, step: 'implement', now: DateTime.utc(2026, 3, 2, 10, 30));
      File(folder.eventsPath).setLastModifiedSync(DateTime.utc(2030, 1, 1));
      final again = await reader.entries();
      expect(reader.folderReads, 2);
      expect(again, hasLength(2));
      expect(again.first.inputTokens, 2);

      final later = await reader.entries(from: DateTime.utc(2031, 1, 1));
      expect(later, isEmpty);
      expect(reader.folderReads, 2);
    });

    test('missing runs dir gives an empty list', () async {
      final reader = RunSpendReader(home: '${tmp.path}/nothing');
      expect(await reader.entries(), isEmpty);
      expect(reader.folderReads, 0);
    });
  });
}
