import 'dart:convert';
import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:ohlhof_software_gantry/src/room/room_router.dart';
import 'package:ohlhof_software_gantry/src/server/api_router.dart';
import 'package:ohlhof_software_gantry/src/server/auth.dart';
import 'package:ohlhof_software_gantry/src/server/run_detail.dart';
import 'package:ohlhof_software_gantry/src/server/run_queue.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

const _token = 'api-run-detail-token-0123456789-abcdefghijklmnop';

void main() {
  late Directory tmp;
  late String home;
  late ServerAuth auth;
  late RunQueue queue;
  late GantryApi api;
  late RoomRouter room;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_run_detail_');
    home = '${tmp.path}/home';
    Directory(home).createSync(recursive: true);
    auth = ServerAuth(_token);
    queue = RunQueue(home: home, environment: const {}, isAlive: (_) => true);
    api = GantryApi(queue: queue, auth: auth, configRoot: tmp.path);
    room = RoomRouter(auth: auth, queue: queue);
  });

  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  Future<({int status, String body})> get(Handler handler, String path, {bool withToken = true}) async {
    final res = await handler(
      Request(
        'GET',
        Uri.parse('http://localhost$path'),
        headers: {if (withToken) 'authorization': 'Bearer $_token'},
      ),
    );
    return (status: res.statusCode, body: await res.readAsString());
  }

  Future<RunFolder> makeRun(
    String name, {
    RunStatus status = RunStatus.running,
    String step = 'implement',
    Map<String, Object?> wpData = const {'wp': 2},
    String? planFile = 'derived.plan.json',
    String log = '',
  }) async {
    final folder = await RunFolder.create(home: home, workspace: 'ws', run: name);
    final state = RunState.fresh(runId: folder.runId)
      ..status = status
      ..currentStepIndex = 1;
    folder.writeState(state);
    folder.append(RunEventType.stepStarted, {}, step: step);
    folder.append(RunEventType.info, wpData, step: step);
    if (planFile != null) {
      folder.writeText(
        planFile,
        jsonEncode({
          'workPackages': [
            {'index': 1, 'title': 'One'},
            {'index': 2, 'title': 'Two'},
          ],
        }),
      );
    }
    if (log.isNotEmpty) File(folder.logPath).writeAsStringSync(log);
    return folder;
  }

  test('GET /runs/<id> of a running run in implement carries step, wp and a capped logTail', () async {
    final log = '${'x' * (kRunDetailLogTailChars + 500)}END';
    final folder = await makeRun('r', log: log);
    final r = await get(api.handler, '/runs/${folder.runId}');
    expect(r.status, 200, reason: r.body);
    final body = jsonDecode(r.body) as Map<String, dynamic>;
    for (final key in ['runId', 'summary', 'state', 'escalations', 'supervisor']) {
      expect(body.containsKey(key), isTrue, reason: key);
    }
    expect(body['runId'], folder.runId);
    expect(body['step'], 'implement');
    expect(body['stepIndex'], 1);
    expect(body['wp']['index'], 2);
    expect(body['wp']['title'], 'Two');
    final tail = body['logTail'] as String;
    expect(tail.length, lessThanOrEqualTo(kRunDetailLogTailChars));
    expect(tail, isNotEmpty);
    expect(log.endsWith(tail), isTrue);
  });

  test('a run whose last step_started is gate has a step but no wp', () async {
    final folder = await makeRun('g', step: 'gate');
    final body = jsonDecode((await get(api.handler, '/runs/${folder.runId}')).body) as Map<String, dynamic>;
    expect(body['step'], 'gate');
    expect(body.containsKey('wp'), isFalse);
  });

  test('a succeeded run has no step and no wp but a logTail', () async {
    final folder = await makeRun('s', status: RunStatus.succeeded);
    final body = jsonDecode((await get(api.handler, '/runs/${folder.runId}')).body) as Map<String, dynamic>;
    expect(body.containsKey('step'), isFalse);
    expect(body.containsKey('stepIndex'), isFalse);
    expect(body.containsKey('wp'), isFalse);
    expect(body['logTail'], isA<String>());
  });

  test('without derived.plan.json the title comes from plan.json', () async {
    final folder = await makeRun('p', planFile: 'plan.json', wpData: const {'wpIndex': '1'});
    final body = jsonDecode((await get(api.handler, '/runs/${folder.runId}')).body) as Map<String, dynamic>;
    expect(body['wp']['index'], 1);
    expect(body['wp']['title'], 'One');
  });

  test('GET /room/runs/<id> returns the same payload as GET /runs/<id>', () async {
    final folder = await makeRun('m', log: 'line one\nline two\n');
    final a = await get(api.handler, '/runs/${folder.runId}');
    final b = await get(room.handler, '/room/runs/${folder.runId}');
    expect(b.status, 200, reason: b.body);
    expect(jsonDecode(b.body), jsonDecode(a.body));
  });

  test('an unknown run id is 404 on both routes', () async {
    expect((await get(api.handler, '/runs/nope')).status, 404);
    expect((await get(room.handler, '/room/runs/nope')).status, 404);
  });

  test('GET /version and GET /room/version return the build triple; no token is 401', () async {
    final a = await get(api.handler, '/version');
    final b = await get(room.handler, '/room/version');
    expect(a.status, 200, reason: a.body);
    expect(b.status, 200, reason: b.body);
    final body = jsonDecode(a.body) as Map<String, dynamic>;
    for (final key in ['version', 'commit', 'buildTime']) {
      expect(body[key], isA<String>(), reason: key);
    }
    expect(jsonDecode(b.body), body);
    expect((await get(api.handler, '/version', withToken: false)).status, 401);
    expect(versionPayload(version: '1', commit: 'abc', buildTime: 't'), {'version': '1', 'commit': 'abc', 'buildTime': 't'});
  });

  test('latestWpIndex stops at the last step_started; logTailOf keeps short text whole', () {
    RunEvent ev(int seq, String type, String step, Map<String, Object?> data) =>
        RunEvent(ts: DateTime.utc(2026), seq: seq, runId: 'r', type: type, step: step, data: data);
    final older = [
      ev(1, RunEventType.stepStarted, 'implement', const {}),
      ev(2, RunEventType.info, 'implement', const {'wp': 3}),
      ev(3, RunEventType.stepStarted, 'gate', const {}),
      ev(4, RunEventType.info, 'gate', const {'message': 'x'}),
    ];
    expect(latestWpIndex(older), isNull);
    expect(latestWpIndex(older.take(2).toList()), 3);
    expect(latestWpIndex([ev(1, RunEventType.stepStarted, 'implement', const {}), ev(2, RunEventType.info, 'implement', const {'wpIndex': '4'})]), 4);
    expect(logTailOf('short'), 'short');
    expect(logTailOf('abcdef', maxChars: 3), 'def');
    expect(wpTitleFrom({'workPackages': [{'title': ' A '}, {'title': 'B'}]}, 1), 'A');
    expect(wpTitleFrom('nonsense', 1), '');
  });
}
