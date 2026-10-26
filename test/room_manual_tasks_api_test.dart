@TestOn('mac-os || linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:ohlhof_software_gantry/src/config/run_config.dart';
import 'package:ohlhof_software_gantry/src/engine/run_state.dart';
import 'package:ohlhof_software_gantry/src/room/context_assembler.dart';
import 'package:ohlhof_software_gantry/src/room/escalation_inbox.dart';
import 'package:ohlhof_software_gantry/src/room/memory_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/path_roots.dart';
import 'package:ohlhof_software_gantry/src/room/recall_tools.dart';
import 'package:ohlhof_software_gantry/src/room/room_actions.dart';
import 'package:ohlhof_software_gantry/src/room/room_manual_tasks.dart';
import 'package:ohlhof_software_gantry/src/room/room_router.dart';
import 'package:ohlhof_software_gantry/src/room/room_rules.dart';
import 'package:ohlhof_software_gantry/src/room/room_service.dart';
import 'package:ohlhof_software_gantry/src/room/room_tools.dart';
import 'package:ohlhof_software_gantry/src/room/voice_caller.dart';
import 'package:ohlhof_software_gantry/src/room/voice_config.dart';
import 'package:ohlhof_software_gantry/src/server/auth.dart';
import 'package:ohlhof_software_gantry/src/server/run_queue.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'support/fake_provider.dart';

const _token = 'manual-tasks-test-token-0123456789abcdef';
const _runId = '2026-01-01_1200_ws_r1';
const _taskText = 'Set env FOO on the server';

final DateTime _epoch = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

void main() {
  late Directory tmp;
  late String root;
  late String home;
  late String cfg;
  late MemoryRoomStore store;
  late FakeProvider provider;
  late RoomService service;
  late RoomRouter router;

  void build([List<Object> responses = const []]) {
    store = MemoryRoomStore();
    final voices = VoiceConfig.defaults(
      cfg,
      defaultRoute: const RouteSpec(role: 'room', providerId: 'claude', model: 'test-model'),
    );
    provider = FakeProvider('claude', responses);
    final roots = PathRoots([root, home]);
    final caller = VoiceCaller(config: voices, providers: {'claude': provider}, roots: roots);
    service = RoomService(
      store: store,
      voices: voices,
      caller: caller,
      assembler: ContextAssembler(store),
      recallTools: RecallTools(store, roots),
      tools: RoomTools(roots: roots),
      inbox: EscalationInbox(home: home, store: store),
      actions: RoomActions(
        store: store,
        home: home,
        configRoot: cfg,
        gantryBin: '/opt/gantry/bin/gantry',
        environment: const {'PATH': '/usr/bin:/bin'},
      ),
      rules: const RoomRules.none(),
    );
    router = RoomRouter(auth: ServerAuth(_token), queue: RunQueue(home: home), service: service);
  }

  void writeRun() {
    final queue = RunQueue(home: home);
    Directory(queue.pathOf(_runId)).createSync(recursive: true);
    final now = DateTime.now().toUtc();
    queue.writeState(
      _runId,
      RunState(runId: _runId, status: RunStatus.succeeded, createdAt: now, updatedAt: now),
    );
    File('${queue.pathOf(_runId)}/derived.plan.json').writeAsStringSync(
      jsonEncode({
        'workPackages': [
          {
            'index': 1,
            'title': 'x',
            'manualTasks': [_taskText],
          },
        ],
      }),
    );
  }

  Future<Response> send(String method, String path, {Object? body}) async {
    final req = Request(
      method,
      Uri.parse('http://localhost$path'),
      headers: {'authorization': 'Bearer $_token', 'content-type': 'application/json'},
      body: body == null ? null : (body is String ? body : jsonEncode(body)),
    );
    return await router.handler(req);
  }

  Future<Map<String, dynamic>> jsonOf(Response r) async =>
      Map<String, dynamic>.from(jsonDecode(await r.readAsString()) as Map);

  Future<List<Map<String, dynamic>>> listTasks([String query = '']) async {
    final r = await send('GET', '/room/manual-tasks$query');
    expect(r.statusCode, 200);
    final body = await jsonOf(r);
    return [for (final t in body['tasks'] as List) Map<String, dynamic>.from(t as Map)];
  }

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_manual_tasks_api_');
    root = tmp.resolveSymbolicLinksSync();
    home = '$root/home';
    cfg = '$root/config';
    Directory(home).createSync(recursive: true);
    Directory(cfg).createSync(recursive: true);
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  test('GET lists the tasks of a finished run once, open with kind other and empty target', () async {
    build();
    writeRun();
    final first = await listTasks();
    expect(first, hasLength(1));
    final t = first.single;
    expect(t['runId'], _runId);
    expect(t['kind'], 'other');
    expect(t['target'], '');
    expect(t['text'], _taskText);
    expect(t['state'], ManualTaskState.open);
    final second = await listTasks();
    expect(second, hasLength(1));
  });

  test('POST state done sticks across later syncs; dismissed works too', () async {
    build();
    writeRun();
    final id = (await listTasks()).single['id'];
    final done = await send('POST', '/room/manual-tasks/$id/state', body: {'state': 'done'});
    expect(done.statusCode, 200);
    expect(((await jsonOf(done))['task'] as Map)['state'], ManualTaskState.done);
    final after = await listTasks();
    expect(after, hasLength(1));
    expect(after.single['state'], ManualTaskState.done);
    expect(await listTasks('?state=open'), isEmpty);

    final dismissed = await send('POST', '/room/manual-tasks/$id/state', body: {'state': 'dismissed'});
    expect(dismissed.statusCode, 200);
    expect(((await jsonOf(dismissed))['task'] as Map)['state'], ManualTaskState.dismissed);
  });

  test('invalid states, ids and bodies are rejected', () async {
    build();
    writeRun();
    final id = (await listTasks()).single['id'];
    expect((await send('POST', '/room/manual-tasks/$id/state', body: {'state': 'later'})).statusCode, 400);
    expect((await send('POST', '/room/manual-tasks/$id/state', body: <String, Object?>{})).statusCode, 400);
    expect((await send('POST', '/room/manual-tasks/$id/state', body: 'not json')).statusCode, 400);
    expect((await send('POST', '/room/manual-tasks/abc/state', body: {'state': 'done'})).statusCode, 400);
    expect((await send('POST', '/room/manual-tasks/999/state', body: {'state': 'done'})).statusCode, 404);
    expect((await send('GET', '/room/manual-tasks?state=later')).statusCode, 400);
  });

  test('a lead call gets the open tasks block; done and dismissed tasks are absent', () async {
    build([
      {'answer': 'ok', 'toolRequests': <Object?>[], 'proposedActions': <Object?>[]},
    ]);
    await store.ensureRoom();
    RoomManualTask task(String text) =>
        RoomManualTask(runId: _runId, text: text, created: _epoch, updated: _epoch);
    await store.upsertManualTask(task('Task A open'));
    final b = await store.upsertManualTask(task('Task B resolved'));
    final c = await store.upsertManualTask(task('Task C dismissed'));
    await store.setManualTaskState(b.id, ManualTaskState.done);
    await store.setManualTaskState(c.id, ManualTaskState.dismissed);

    final events = await service.postTurn(roomId: 'general', prompt: 'status?').toList();
    expect(events.map((e) => e.name), contains('answer'));
    final r = provider.requests.last;
    final joined = [r.input, ...r.contextSections, r.part.systemInstructions].join('\n');
    expect(joined, contains(kRoomManualTasksHeading));
    expect(joined, contains(kRoomManualTasksInstruction));
    expect(joined, contains('Task A open'));
    expect(joined, isNot(contains('Task B resolved')));
    expect(joined, isNot(contains('Task C dismissed')));
  });

  test('roomManualTasksBlock of no tasks is empty', () {
    expect(roomManualTasksBlock(const []), '');
    final block = roomManualTasksBlock([
      RoomManualTask(id: 3, runId: 'r', kind: 'env', target: 'FOO', text: 'set it', created: _epoch, updated: _epoch),
    ]);
    expect(block, contains('- [r] env FOO: set it (#3)'));
  });
}
