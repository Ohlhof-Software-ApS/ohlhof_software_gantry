import 'dart:convert';
import 'dart:io';

import 'package:ohlhof_software_ai_core/usage.dart';
import 'package:ohlhof_software_gantry/src/config/run_config.dart';
import 'package:ohlhof_software_gantry/src/engine/run_state.dart';
import 'package:ohlhof_software_gantry/src/events/run_event.dart';
import 'package:ohlhof_software_gantry/src/events/run_folder.dart';
import 'package:ohlhof_software_gantry/src/room/context_assembler.dart';
import 'package:ohlhof_software_gantry/src/room/escalation_inbox.dart';
import 'package:ohlhof_software_gantry/src/room/memory_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/path_roots.dart';
import 'package:ohlhof_software_gantry/src/room/recall_tools.dart';
import 'package:ohlhof_software_gantry/src/room/room_actions.dart';
import 'package:ohlhof_software_gantry/src/room/room_call_record.dart';
import 'package:ohlhof_software_gantry/src/room/room_debug_log.dart';
import 'package:ohlhof_software_gantry/src/room/room_models.dart';
import 'package:ohlhof_software_gantry/src/room/room_router.dart';
import 'package:ohlhof_software_gantry/src/room/room_service.dart';
import 'package:ohlhof_software_gantry/src/room/room_tools.dart';
import 'package:ohlhof_software_gantry/src/room/run_spend_reader.dart';
import 'package:ohlhof_software_gantry/src/room/spend_service.dart';
import 'package:ohlhof_software_gantry/src/room/voice_caller.dart';
import 'package:ohlhof_software_gantry/src/room/voice_config.dart';
import 'package:ohlhof_software_gantry/src/server/auth.dart';
import 'package:ohlhof_software_gantry/src/server/run_queue.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'support/fake_provider.dart';

const String _token = 'spend-api-test-token-0123456789abcdef';

DateTime _at(int y, int m, int d, [int h = 12]) => DateTime(y, m, d, h).toUtc();

class _Env {
  _Env() : root = Directory.systemTemp.createTempSync('room_spend_api_').path {
    Directory(home).createSync(recursive: true);
    Directory(cfg).createSync(recursive: true);
  }

  final String root;
  final MemoryRoomStore store = MemoryRoomStore();

  String get home => '$root/home';
  String get cfg => '$root/cfg';

  RoomRouter router({List<Object> responses = const [], PriceTable? prices, SpendService? spend}) {
    final roots = PathRoots([root]);
    final voices = VoiceConfig.defaults(
      cfg,
      defaultRoute: const RouteSpec(role: 'room', providerId: 'fake', model: 'fake-model'),
    );
    final provider = FakeProvider('fake', responses);
    final caller = VoiceCaller(config: voices, providers: {'fake': provider}, roots: roots);
    const env = {'PATH': '/usr/bin:/bin'};
    final service = RoomService(
      store: store,
      voices: voices,
      caller: caller,
      assembler: ContextAssembler(store),
      recallTools: RecallTools(store, roots),
      tools: RoomTools(roots: roots, environment: env),
      inbox: EscalationInbox(home: home, store: store),
      actions: RoomActions(store: store, home: home, configRoot: cfg, environment: env),
      debugLog: RoomDebugLog(sink: (_) {}),
      prices: prices,
    );
    return RoomRouter(
      auth: ServerAuth(_token),
      queue: RunQueue(home: home, environment: env),
      service: service,
      spend: spend,
    );
  }

  void dispose() {
    try {
      Directory(root).deleteSync(recursive: true);
    } catch (_) {}
  }
}

Future<(int, Map<String, dynamic>)> _get(RoomRouter router, String path) async {
  final res = await router.handler(
    Request('GET', Uri.parse('http://localhost$path'), headers: {'authorization': 'Bearer $_token'}),
  );
  final text = await res.readAsString();
  return (res.statusCode, (jsonDecode(text) as Map).cast<String, dynamic>());
}

Map<String, dynamic> _m(Object? v) => (v as Map).cast<String, dynamic>();

final PriceTable _prices = PriceTable({
  'room-model': const TokenPrice(1, 2),
  'run-model': const TokenPrice(1, 2),
});

Future<void> _seed(_Env env) async {
  final s = env.store;
  await s.saveCallRecord(RoomCallRecord(
    roomId: 'ws-alpha',
    turnId: 1,
    voice: 'lead',
    model: 'room-model',
    inputTokens: 1000,
    outputTokens: 100,
    costUsd: 0.5,
    durationMs: 10,
    created: _at(2026, 3, 29),
  ));
  await s.saveCallRecord(RoomCallRecord(
    roomId: 'general',
    voice: 'condenser',
    model: 'other-model',
    inputTokens: 1000,
    outputTokens: 100,
    costUsd: 0.25,
    durationMs: 20,
    created: _at(2026, 3, 31),
  ));
  await s.saveCallRecord(RoomCallRecord(
    roomId: 'ws-alpha',
    turnId: 3,
    voice: 'critic',
    model: 'room-model',
    inputTokens: 1000,
    outputTokens: 100,
    durationMs: 30,
    created: _at(2026, 4, 1),
  ));

  final folder = await RunFolder.create(home: env.home, workspace: 'beta', run: 'r1', now: DateTime(2026, 3, 30, 11));
  folder.writeState(RunState.fresh(runId: folder.runId, now: _at(2026, 3, 30, 11)));
  folder.writeText('run.yaml', 'gantry: 0\nworkspace: beta\nrun: r1\n');
  folder.append(RunEventType.callFinished, {
    'role': 'implement',
    'stage': 'implement',
    'ok': true,
    'provider': 'fake',
    'model': 'run-model',
    'route': 'fake:run-model',
    'attempts': 1,
    'inputTokens': 1000,
    'outputTokens': 100,
    'thoughtsTokens': 0,
    'durationMs': 40,
    'costUsd': 0.1,
  }, step: 'implement', now: _at(2026, 3, 30));
  folder.append(RunEventType.callFinished, {
    'role': 'implement',
    'stage': 'implement',
    'ok': true,
    'provider': 'fake',
    'model': 'run-model',
    'route': 'fake:run-model',
    'attempts': 1,
    'inputTokens': 1000,
    'outputTokens': 100,
    'thoughtsTokens': 0,
    'durationMs': 50,
  }, step: 'implement', now: _at(2026, 4, 1, 13));
  folder.append(RunEventType.callFinished, {
    'error': 'boom',
    'role': 'review',
    'stage': 'review',
    'ok': false,
    'provider': 'fake',
    'model': 'run-model',
    'route': 'fake:run-model',
    'attempts': 3,
    'inputTokens': null,
    'outputTokens': null,
    'thoughtsTokens': null,
    'costUsd': null,
  }, step: 'review', now: _at(2026, 4, 2));
}

void main() {
  late _Env env;
  late RoomRouter router;

  setUp(() async {
    env = _Env();
    await _seed(env);
    router = env.router(
      prices: _prices,
      spend: SpendService(
        store: env.store,
        runs: RunSpendReader(home: env.home, prices: _prices),
        prices: _prices,
      ),
    );
  });

  tearDown(() => env.dispose());

  test('GET /room/spend groups by day, week and month split by source, model and workspace', () async {
    final (status, day) = await _get(router, '/room/spend?group=day');
    expect(status, 200);
    final periods = [for (final p in day['periods'] as List) _m(p)];
    expect([for (final p in periods) p['period']], [
      '2026-03-29',
      '2026-03-30',
      '2026-03-31',
      '2026-04-01',
      '2026-04-02',
    ]);
    expect(_m(periods[3]['total'])['calls'], 2);

    final total = _m(day['total']);
    expect(_m(total['total'])['calls'], 6);
    final room = _m(_m(total['bySource'])['room']);
    final runs = _m(_m(total['bySource'])['runs']);
    expect(room['calls'], 3);
    expect(room['costUsd'] as num, closeTo(0.7512, 1e-9));
    expect(room['computedCostCalls'], 1);
    expect(runs['calls'], 3);
    expect(runs['costUsd'] as num, closeTo(0.1012, 1e-9));
    expect(runs['computedCostCalls'], 2);

    final byModel = _m(total['byModel']);
    expect(_m(byModel['room-model'])['calls'], 2);
    expect(_m(byModel['other-model'])['calls'], 1);
    expect(_m(byModel['run-model'])['calls'], 3);
    final byWs = _m(total['byWorkspace']);
    expect(_m(byWs['alpha'])['calls'], 2);
    expect(_m(byWs['beta'])['calls'], 3);
    expect(_m(byWs['(none)'])['calls'], 1);

    final (_, week) = await _get(router, '/room/spend?group=week');
    final weeks = [for (final p in week['periods'] as List) _m(p)];
    expect([for (final p in weeks) p['period']], ['2026-03-23', '2026-03-30']);
    expect(_m(weeks[1]['total'])['calls'], 5);

    final (_, month) = await _get(router, '/room/spend?group=month');
    final months = [for (final p in month['periods'] as List) _m(p)];
    expect([for (final p in months) p['period']], ['2026-03', '2026-04']);
    expect(_m(months[1]['total'])['calls'], 3);
    expect(_m(_m(months[0]['bySource'])['runs'])['calls'], 1);

    final (_, ranged) = await _get(router, '/room/spend?group=day&from=2026-03-31&to=2026-04-01');
    expect(_m(_m(ranged['total'])['total'])['calls'], 3);
  });

  test('GET /room/spend/items pages newest first with the computed marker', () async {
    final (status, page) = await _get(router, '/room/spend/items?limit=2');
    expect(status, 200);
    expect(page['total'], 6);
    expect(page['nextOffset'], 2);
    final items = [for (final i in page['items'] as List) _m(i)];
    expect(items, hasLength(2));
    for (final key in [
      'time',
      'source',
      'workspace',
      'roomId',
      'runId',
      'role',
      'model',
      'inputTokens',
      'outputTokens',
      'costUsd',
      'computed',
      'durationMs',
    ]) {
      expect(items.first.containsKey(key), isTrue, reason: key);
    }
    expect(items[0]['source'], 'runs');
    expect(items[0]['time'], _at(2026, 4, 2).toIso8601String());
    expect(items[0]['roomId'], isNull);
    expect(items[0]['runId'], isNotNull);
    expect(items[1]['source'], 'runs');
    expect(items[1]['computed'], isTrue);

    final (_, next) = await _get(router, '/room/spend/items?offset=2&limit=1');
    final third = _m((next['items'] as List).single);
    expect(third['source'], 'room');
    expect(third['roomId'], 'ws-alpha');
    expect(third['workspace'], 'alpha');
    expect(third['computed'], isTrue);
    expect(third['costUsd'] as num, closeTo(0.0012, 1e-9));

    final (last, end) = await _get(router, '/room/spend/items?offset=5&limit=10');
    expect(last, 200);
    expect(end['nextOffset'], isNull);

    final (bad, _) = await _get(router, '/room/spend?group=year');
    expect(bad, 400);
    final (badLimit, _) = await _get(router, '/room/spend/items?limit=abc');
    expect(badLimit, 400);
    final (badDay, _) = await _get(router, '/room/spend?from=2026-13-01');
    expect(badDay, 400);
  });

  test('an answer with two tool rounds reports three calls and their summed cost', () async {
    final local = _Env();
    addTearDown(local.dispose);
    await local.store.ensureRoom();
    final turnRouter = local.router(
      prices: PriceTable({'fake-model': const TokenPrice(3, 15)}),
      responses: [
        {
          'answer': '',
          'toolRequests': [
            {'tool': 'list', 'arg': local.root},
          ],
        },
        {
          'answer': '',
          'toolRequests': [
            {'tool': 'list', 'arg': local.cfg},
          ],
        },
        {'answer': 'done', 'toolRequests': <Object>[]},
      ],
    );
    final res = await turnRouter.handler(
      Request(
        'POST',
        Uri.parse('http://localhost/room/rooms/general/turns'),
        headers: {'authorization': 'Bearer $_token', 'content-type': 'application/json'},
        body: jsonEncode({'prompt': 'look around', 'voice': 'lead'}),
      ),
    );
    expect(res.statusCode, 200);
    await res.readAsString();

    final turns = await local.store.listTurns('general');
    final answer = turns.lastWhere((t) => t.role == TurnRole.assistant);
    final records = await local.store.listCallRecords(turnId: answer.id);
    expect(records, hasLength(3));
    var expected = 0.0;
    for (final r in records) {
      expect(r.costUsd, isNotNull);
      expected += r.costUsd!;
    }

    final (status, single) = await _get(turnRouter, '/room/turns/${answer.id}');
    expect(status, 200);
    final totals = _m(_m(single['turn'])['callTotals']);
    expect(totals['calls'], 3);
    expect(totals['inputTokens'], 3000);
    expect(totals['outputTokens'], 300);
    expect(totals['costUsd'] as num, closeTo(expected, 1e-12));
    expect(totals['unknownCostCalls'], 0);
    expect(totals.containsKey('durationMs'), isTrue);

    final (_, list) = await _get(turnRouter, '/room/rooms/general/turns');
    final listed = [for (final t in list['turns'] as List) _m(t)];
    final listedAnswer = listed.firstWhere((t) => t['id'] == answer.id);
    final listedTotals = _m(listedAnswer['callTotals']);
    expect(listedTotals['calls'], 3);
    expect(listedTotals['costUsd'] as num, closeTo(expected, 1e-12));
    final user = listed.firstWhere((t) => t['role'] == TurnRole.user);
    expect(user.containsKey('callTotals'), isFalse);
  });
}
