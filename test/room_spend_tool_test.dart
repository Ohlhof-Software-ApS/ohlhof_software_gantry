import 'dart:convert';
import 'dart:io';

import 'package:ohlhof_software_ai_core/usage.dart';
import 'package:ohlhof_software_gantry/src/config/run_config.dart';
import 'package:ohlhof_software_gantry/src/events/run_event.dart';
import 'package:ohlhof_software_gantry/src/room/context_assembler.dart';
import 'package:ohlhof_software_gantry/src/room/escalation_inbox.dart';
import 'package:ohlhof_software_gantry/src/room/memory_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/path_roots.dart';
import 'package:ohlhof_software_gantry/src/room/recall_tools.dart';
import 'package:ohlhof_software_gantry/src/room/room_actions.dart';
import 'package:ohlhof_software_gantry/src/room/room_call_record.dart';
import 'package:ohlhof_software_gantry/src/room/room_models.dart';
import 'package:ohlhof_software_gantry/src/room/room_server_entry.dart';
import 'package:ohlhof_software_gantry/src/room/room_service.dart';
import 'package:ohlhof_software_gantry/src/room/room_tools.dart';
import 'package:ohlhof_software_gantry/src/room/run_spend_reader.dart';
import 'package:ohlhof_software_gantry/src/room/spend_service.dart';
import 'package:ohlhof_software_gantry/src/room/voice_caller.dart';
import 'package:ohlhof_software_gantry/src/room/voice_config.dart';
import 'package:test/test.dart';

import 'support/fake_provider.dart';

void main() {
  late Directory tmp;
  late String home;
  late String cfg;
  late MemoryRoomStore store;
  late SpendService spend;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('room_spend_tool_');
    home = '${tmp.path}/home';
    cfg = '${tmp.path}/cfg';
    Directory(home).createSync(recursive: true);
    Directory(cfg).createSync(recursive: true);
    store = MemoryRoomStore();
    await store.ensureRoom();
    await store.saveCallRecord(
      RoomCallRecord(
        roomId: 'general',
        turnId: 1,
        voice: 'lead',
        model: 'claude-sonnet-4',
        inputTokens: 1000,
        outputTokens: 100,
        costUsd: 0.25,
        durationMs: 500,
        created: DateTime.utc(2026, 1, 5, 12),
      ),
    );
    await store.saveCallRecord(
      RoomCallRecord(
        roomId: 'general',
        turnId: 2,
        voice: 'lead',
        model: 'claude-sonnet-4',
        inputTokens: 2000,
        outputTokens: 200,
        costUsd: 0.5,
        durationMs: 700,
        created: DateTime.utc(2026, 1, 6, 12),
      ),
    );
    const runId = '2026-01-10_1200_ws_run';
    final runDir = Directory('$home/runs/$runId')..createSync(recursive: true);
    final event = RunEvent(
      ts: DateTime.utc(2026, 1, 10, 12),
      seq: 1,
      runId: runId,
      type: RunEventType.callFinished,
      step: 'implement',
      data: const {
        'role': 'implement',
        'stage': 'implement',
        'ok': true,
        'model': 'claude-sonnet-4',
        'route': 'claude:claude-sonnet-4',
        'inputTokens': 100,
        'outputTokens': 50,
        'thoughtsTokens': 0,
        'durationMs': 10,
        'costUsd': 1.0,
      },
    );
    File('${runDir.path}/events.jsonl').writeAsStringSync(
      '${jsonEncode(event.toJson(), toEncodable: (Object? o) => o is DateTime ? o.toUtc().toIso8601String() : '$o')}\n',
    );
    final prices = PriceTable.defaults();
    spend = SpendService(store: store, runs: RunSpendReader(home: home, prices: prices), prices: prices);
  });

  tearDown(() {
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {
      // Best effort.
    }
  });

  Map<String, dynamic> overallOf(String text) {
    final line = text.split('\n').firstWhere((l) => l.startsWith('overall: '));
    return (jsonDecode(line.substring('overall: '.length)) as Map).cast<String, dynamic>();
  }

  List<dynamic> periodsOf(String text) => [
    for (final l in text.split('\n'))
      if (l.startsWith('{')) jsonDecode(l),
  ];

  Map<String, dynamic> expectedOverall(Map<String, Object?> expected) => (jsonDecode(
    jsonEncode({
      'group': expected['group'],
      'from': expected['from'],
      'to': expected['to'],
      'total': expected['total'],
    }),
  ) as Map)
      .cast<String, dynamic>();

  test('read_spend returns the same totals as the spend service', () async {
    final tools = RoomTools(roots: PathRoots([tmp.path]), spend: roomSpendReader(spend), maxChars: 1000000);
    final r = await tools.dispatch({'tool': 'read_spend', 'from': '2026-01-01', 'to': '2026-01-31', 'group': 'day'});
    expect(r.denied, isFalse, reason: r.text);
    expect(r.text, startsWith('spend totals from 2026-01-01 to 2026-01-31 grouped by day'));
    final expected = await spend.totalsJson(from: DateTime(2026, 1, 1), to: DateTime(2026, 2, 1), group: 'day');
    expect(overallOf(r.text), equals(expectedOverall(expected)));
    expect(periodsOf(r.text), equals(jsonDecode(jsonEncode(expected['periods']))));
    expect((expected['total'] as Map)['total'], isNotNull);
    expect(r.text.indexOf('overall: '), lessThan(r.text.indexOf('{"period"')));
  });

  test('read_spend keeps the exact overall total first within the default cap for a month by day', () async {
    const models = ['claude-sonnet-4', 'gpt-5', 'gemini-2.5-pro'];
    const rooms = ['general', 'ws-alpha', 'ws-beta', 'ws-gamma'];
    var sum = 0.25 + 0.5 + 1.0;
    for (var d = 1; d <= 31; d++) {
      for (var m = 0; m < models.length; m++) {
        for (var w = 0; w < rooms.length; w++) {
          final cost = 0.001 * d + 0.0001 * m + 0.00001 * w;
          sum += cost;
          await store.saveCallRecord(
            RoomCallRecord(
              roomId: rooms[w],
              voice: 'lead',
              model: models[m],
              inputTokens: 100 * d,
              outputTokens: 10 * d,
              costUsd: cost,
              durationMs: 100,
              created: DateTime(2026, 1, d, 12),
            ),
          );
        }
      }
    }
    final tools = RoomTools(roots: PathRoots([tmp.path]), spend: roomSpendReader(spend));
    expect(tools.maxChars, kRoomToolOutputCap);
    final r = await tools.dispatch({'tool': 'read_spend', 'from': '2026-01-01', 'to': '2026-01-31'});
    expect(r.denied, isFalse, reason: r.text);
    expect(r.text.length, lessThanOrEqualTo(kRoomToolOutputCap));
    expect(r.text, startsWith('spend totals from 2026-01-01 to 2026-01-31 grouped by day'));
    expect(r.truncated, isTrue);

    final expected = await spend.totalsJson(from: DateTime(2026, 1, 1), to: DateTime(2026, 2, 1), group: 'day');
    final overall = overallOf(r.text);
    expect(overall, equals(expectedOverall(expected)));
    final cost = ((overall['total'] as Map)['total'] as Map)['costUsd'] as num;
    expect(cost, closeTo(sum, 1e-9));
    expect(((overall['total'] as Map)['byModel'] as Map).keys, containsAll(models));

    final noArgs = await tools.dispatch({'tool': 'read_spend'});
    expect(noArgs.denied, isFalse, reason: noArgs.text);
    expect(noArgs.text, contains('overall: '));
  });

  test('read_spend denies an invalid group, a bad date and a missing reader', () async {
    final tools = RoomTools(roots: PathRoots([tmp.path]), spend: roomSpendReader(spend));
    expect((await tools.dispatch({'tool': 'read_spend', 'group': 'year'})).denied, isTrue);
    expect((await tools.dispatch({'tool': 'read_spend', 'from': '2026-13-01'})).denied, isTrue);
    final without = RoomTools(roots: PathRoots([tmp.path]));
    final r = await without.dispatch({'tool': 'read_spend'});
    expect(r.denied, isTrue);
    expect(r.text, contains('not available'));
  });

  test('a voice requesting read_spend gets the totals and the answer is stored', () async {
    final expected = await spend.totalsJson(from: DateTime(2026, 1, 1), to: DateTime(2026, 2, 1), group: 'month');
    final total = ((expected['total'] as Map)['total'] as Map)['costUsd'] as num;
    expect(total, closeTo(1.75, 1e-9));

    final provider = FakeProvider('claude', [
      {
        'answer': '',
        'toolRequests': [
          {'tool': 'read_spend', 'arg': '2026-01-01 2026-01-31 month'},
        ],
        'proposedActions': <Object>[],
      },
      {'answer': 'January spend is 1.75 USD.', 'toolRequests': <Object>[], 'proposedActions': <Object>[]},
    ]);
    final voices = VoiceConfig.defaults(
      cfg,
      defaultRoute: const RouteSpec(role: 'room', providerId: 'claude', model: 'claude-test'),
    );
    final roots = PathRoots([tmp.path]);
    final caller = VoiceCaller(config: voices, providers: {'claude': provider}, roots: roots);
    final service = RoomService(
      store: store,
      voices: voices,
      caller: caller,
      assembler: ContextAssembler(store),
      recallTools: RecallTools(store, roots),
      tools: RoomTools(roots: roots, spend: roomSpendReader(spend)),
      inbox: EscalationInbox(home: home, store: store),
      actions: RoomActions(
        store: store,
        home: home,
        configRoot: cfg,
        environment: const {'PATH': '/usr/bin:/bin'},
      ),
    );

    final events = await service.postTurn(roomId: 'general', prompt: 'What did we spend in January?').toList();
    expect(events.where((e) => e.name == 'error'), isEmpty);
    expect(events.any((e) => e.name == 'answer'), isTrue);

    expect(provider.requests.length, 2);
    final second = provider.requests[1].input;
    expect(second, contains('spend totals from 2026-01-01 to 2026-01-31 grouped by month'));
    expect(second, contains('overall: '));
    expect(second, contains('"costUsd":1.75'));

    final turns = await store.listTurns('general');
    final answer = turns.lastWhere((t) => t.role == TurnRole.assistant);
    expect(answer.content, startsWith('January spend is 1.75 USD.'));
    expect(await store.listActions(), isEmpty);
  });
}
