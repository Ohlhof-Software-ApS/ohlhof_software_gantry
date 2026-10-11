@TestOn('mac-os || linux')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ohlhof_software_gantry/gantry.dart';
import 'package:ohlhof_software_gantry/src/server/api_router.dart';
import 'package:ohlhof_software_gantry/src/server/auth.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

const _token = 'test-token-0123456789-abcdefghijklmnop';

String _machine(String home) => '''
gantry: 0
name: test
home: "$home"
providers:
  claude:
    kind: anthropic
    keyEnv: GANTRY_TEST_KEY
toolchains:
  dart: fvm dart
limits:
  maxConcurrentRuns: 1
''';

const _workspace = '''
gantry: 0
workspace: srv
projects:
  - name: pkg
    repo: /tmp/gantry-server-test.git
    stack: dart
    scopes:
      write: [lib]
''';

const _run = '''
gantry: 0
run: server test
intent: Exercise the server.
workspace: srv
routing:
  default: "claude:claude-opus-5-5"
steps:
  - report
''';

void _quiet(String _) {}

class _Fx {
  _Fx(this.root);

  final String root;

  String get cfg => '$root/config';

  String get home => '$root/home';

  String get runRel => 'workspaces/srv/runs/srv.run.yaml';

  void write(String rel, String content) {
    final f = File('$root/$rel');
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(content);
  }

  void setup() {
    write('config/machine/machine.yaml', _machine(home));
    write('config/workspaces/srv/workspace.yaml', _workspace);
    write('config/$runRel', _run);
  }

  RunQueue queue() => RunQueue(home: home, environment: const {'GANTRY_TEST_KEY': 'test-key-not-real'});

  MachineConfig machine() {
    final issues = <ValidationIssue>[];
    final path = '$cfg/machine/machine.yaml';
    return MachineConfig.fromMap(loadConfigMap(path, issues)!, path, issues)!;
  }

  GantryApi api(RunQueue queue, {Supervisor? supervisor}) =>
      GantryApi(queue: queue, auth: ServerAuth(_token), configRoot: cfg, supervisor: supervisor);
}

Future<Response> _call(
  GantryApi api,
  String method,
  String path, {
  String? token = _token,
  Object? body,
  Map<String, String> headers = const {},
}) async {
  final h = <String, String>{
    if (token != null) 'authorization': 'Bearer $token',
    if (body != null) 'content-type': 'application/json',
    ...headers,
  };
  return await api.handler(
    Request(method, Uri.parse('http://localhost$path'), headers: h, body: body == null ? null : jsonEncode(body)),
  );
}

Future<Map<String, dynamic>> _jsonOf(Response res) async =>
    jsonDecode(await res.readAsString()) as Map<String, dynamic>;

Future<T> _eventually<T extends Object>(T? Function() probe, {Duration timeout = const Duration(seconds: 10)}) async {
  final deadline = DateTime.now().add(timeout);
  while (true) {
    final value = probe();
    if (value != null) return value;
    if (DateTime.now().isAfter(deadline)) fail('condition not reached within $timeout');
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

List<int> _children(int pid) {
  final r = Process.runSync('/bin/sh', ['-c', 'pgrep -P $pid']);
  if (r.exitCode != 0) return const [];
  return '${r.stdout}'.split('\n').map((l) => int.tryParse(l.trim())).whereType<int>().toList();
}

class _FakeSpawner implements Spawner {
  final List<(String, List<String>, Map<String, String>)> calls = [];
  final List<Completer<int>> exits = [];

  @override
  Future<SpawnedProcess> spawn(
    String executable,
    List<String> arguments, {
    required Map<String, String> environment,
    required String workingDirectory,
  }) async {
    calls.add((executable, arguments, environment));
    final c = Completer<int>();
    exits.add(c);
    return SpawnedProcess(pid: 99990 + calls.length, exitCode: c.future);
  }
}

class _ShellSpawner extends ProcessSpawner {
  const _ShellSpawner(this.script) : super(log: _quiet);

  final String script;

  @override
  Future<SpawnedProcess> spawn(
    String executable,
    List<String> arguments, {
    required Map<String, String> environment,
    required String workingDirectory,
  }) => super.spawn('/bin/sh', ['-c', script], environment: environment, workingDirectory: workingDirectory);
}

void main() {
  late Directory tmp;
  late String root;
  late _Fx fx;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_server_');
    root = tmp.resolveSymbolicLinksSync();
    fx = _Fx(root)..setup();
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  test('POST /runs queues a run folder with a callback token that is never logged', () async {
    final queue = fx.queue();
    final api = fx.api(queue);
    final res = await _call(api, 'POST', '/runs', body: {'runFile': fx.runRel, 'acceptCommands': false});
    expect(res.statusCode, 202);
    final id = (await _jsonOf(res))['runId'] as String;

    expect(queue.readState(id)!.status, RunStatus.queued);
    expect(File('${queue.pathOf(id)}/run.yaml').existsSync(), isTrue);
    final origin = jsonDecode(File('${queue.pathOf(id)}/origin.json').readAsStringSync()) as Map;
    expect(origin['runFileRel'], fx.runRel);
    final token = queue.callbackToken(id)!;
    expect(token.length, RunQueue.callbackTokenLength);
    expect(File('${queue.pathOf(id)}/events.jsonl').readAsStringSync(), isNot(contains(token)));
    expect(File('${queue.pathOf(id)}/run.log').readAsStringSync(), isNot(contains(token)));
    expect(queue.queued(), [id]);

    expect((await _call(api, 'POST', '/runs', body: {'runFile': '../escape.run.yaml'})).statusCode, 400);
    expect(
      (await _call(api, 'POST', '/runs', body: {'runFile': 'workspaces/srv/runs/missing.run.yaml'})).statusCode,
      404,
    );
  });

  test('GET /runs lists it; GET /runs/<id> and the log', () async {
    final queue = fx.queue();
    final api = fx.api(queue);
    final id = await queue.enqueue(configRoot: fx.cfg, runFileRel: fx.runRel);

    final res = await _call(api, 'GET', '/runs');
    expect(res.statusCode, 200);
    final runs = (await _jsonOf(res))['runs'] as List;
    final entry = runs.single as Map;
    expect(entry['runId'], id);
    expect(entry['status'], 'queued');
    expect(entry['workspace'], 'srv');
    expect(entry['run'], 'server test');

    final detail = await _call(api, 'GET', '/runs/$id');
    expect(detail.statusCode, 200);
    expect(((await _jsonOf(detail))['state'] as Map)['status'], 'queued');
    final log = await _call(api, 'GET', '/runs/$id/log');
    expect(await log.readAsString(), contains('queued via the Gantry server'));
    expect((await _call(api, 'GET', '/runs/nope')).statusCode, 404);
  });

  test('auth rejects a wrong or missing token (constant-time compare); short tokens refuse', () async {
    final api = fx.api(fx.queue());
    expect((await _call(api, 'GET', '/runs', token: 'wrong-token-wrong-token-wrong-token-xx')).statusCode, 401);
    expect((await _call(api, 'GET', '/runs', token: null)).statusCode, 401);
    expect((await _call(api, 'GET', '/runs')).statusCode, 200);
    expect(() => ServerAuth('too-short'), throwsArgumentError);
    expect(secureEquals('abc', 'abc'), isTrue);
    expect(secureEquals('abc', 'abd'), isFalse);
    expect(secureEquals('abc', 'abcd'), isFalse);

    final cookie = '${ServerAuth.cookieName}=${Uri.encodeComponent(_token)}';
    expect((await _call(api, 'GET', '/runs', token: null, headers: {'cookie': cookie})).statusCode, 401);
    expect(
      (await _call(api, 'GET', '/runs', token: null, headers: {'cookie': cookie, 'x-gantry-ui': '1'})).statusCode,
      200,
    );
  });

  test('POST /escalations/<id>/answer writes the answer file', () async {
    final queue = fx.queue();
    final api = fx.api(queue);
    final id = await queue.enqueue(configRoot: fx.cfg, runFileRel: fx.runRel);
    final store = EscalationStore(await queue.open(id));
    final escalation = store.write(
      const Escalation(
        escalationClass: EscalationClass.other,
        question: 'Go on?',
        options: [
          EscalationOption(id: 'yes', label: 'Yes'),
          EscalationOption(id: 'no', label: 'No'),
        ],
      ),
    );

    final bad = await _call(api, 'POST', '/escalations/${escalation.id}/answer', body: {'option': 'maybe'});
    expect(bad.statusCode, 400);
    final res = await _call(api, 'POST', '/escalations/${escalation.id}/answer', body: {'option': 'yes', 'text': 'fine'});
    expect(res.statusCode, 200);
    expect(File('${queue.pathOf(id)}/answers/${escalation.id}.json').existsSync(), isTrue);
    final answer = store.readAnswer(escalation.id)!;
    expect(answer.optionId, 'yes');
    expect(answer.text, 'fine');
    expect((await _call(api, 'POST', '/escalations/${escalation.id}/answer', body: {'option': 'no'})).statusCode, 409);
    expect((await _call(api, 'POST', '/escalations/nope.e1/answer', body: {'option': 'no'})).statusCode, 404);
  });

  test('POST /callbacks/codemagic/<jobId> needs the run callback token, not the bearer', () async {
    final queue = fx.queue();
    final api = fx.api(queue);
    final id = await queue.enqueue(configRoot: fx.cfg, runFileRel: fx.runRel);
    final body = {'runId': id, 'status': 'finished'};
    final wrong = await _call(api, 'POST', '/callbacks/codemagic/job1', token: null, body: body,
        headers: {'x-gantry-callback-token': 'nope'});
    expect(wrong.statusCode, 401);
    final ok = await _call(api, 'POST', '/callbacks/codemagic/job1', token: null, body: body,
        headers: {'x-gantry-callback-token': queue.callbackToken(id)!});
    expect(ok.statusCode, 200);
    final stored = jsonDecode(File('${queue.pathOf(id)}/callbacks/job1.json').readAsStringSync()) as Map;
    expect((stored['body'] as Map)['runId'], id);
  });

  test('boot recovery marks a dead running run interrupted and leaves live ones alone', () async {
    final queue = fx.queue();
    final dead = await queue.enqueue(configRoot: fx.cfg, runFileRel: fx.runRel);
    final waiting = await queue.enqueue(configRoot: fx.cfg, runFileRel: fx.runRel);
    final queued = await queue.enqueue(configRoot: fx.cfg, runFileRel: fx.runRel);
    final finished = await Process.start('true', const []);
    await finished.exitCode;

    final s1 = queue.readState(dead)!
      ..status = RunStatus.running
      ..pid = finished.pid;
    queue.writeState(dead, s1);
    final s2 = queue.readState(waiting)!
      ..status = RunStatus.waitingHuman
      ..pid = pid;
    queue.writeState(waiting, s2);

    final recovered = await queue.bootRecovery();
    expect(recovered, [dead]);
    expect(queue.readState(dead)!.status, RunStatus.interrupted);
    expect(queue.readState(waiting)!.status, RunStatus.waitingHuman);
    expect(queue.readState(queued)!.status, RunStatus.queued);
    final events = (await queue.open(dead)).readEvents();
    expect(events.any((e) => '${e.data['message']}'.contains('boot recovery')), isTrue);
  });

  test('supervisor spawns without setsid when it is not detected, records the pid, respects capacity', () async {
    final queue = fx.queue();
    final a = await queue.enqueue(configRoot: fx.cfg, runFileRel: fx.runRel);
    await queue.enqueue(configRoot: fx.cfg, runFileRel: fx.runRel);
    final spawner = _FakeSpawner();
    final sup = Supervisor(
      queue: queue,
      machine: fx.machine(),
      configRoot: fx.cfg,
      gantryBin: '/opt/gantry/bin/gantry',
      spawner: spawner,
      setsid: false,
      environment: {'HOME': root, 'GANTRY_TEST_KEY': 'k-123456', 'GANTRY_SERVER_TOKEN': _token, 'UNRELATED': 'x'},
      log: _quiet,
    );
    expect(sup.useSetsid, isFalse);
    expect(await sup.tick(), [a]);
    final call = spawner.calls.single;
    expect(call.$1, '/opt/gantry/bin/gantry');
    expect(call.$2, ['--config-root', fx.cfg, '--home', fx.home, 'run', '--server-mode', a]);
    expect(call.$3['PATH'], isNotNull);
    expect(call.$3['GANTRY_TEST_KEY'], 'k-123456');
    expect(call.$3.containsKey('GANTRY_SERVER_TOKEN'), isFalse);
    expect(call.$3.containsKey('UNRELATED'), isFalse);
    expect(queue.readState(a)!.pid, 99991);
    expect(queue.supervisorPid(a), 99991);
    expect(sup.isExecuting(a), isTrue);
    expect(await sup.tick(), isEmpty);

    spawner.exits.single.complete(1);
    await _eventually(() => queue.readState(a)!.status == RunStatus.interrupted ? true : null);
    expect(sup.isExecuting(a), isFalse);

    final withSetsid = Supervisor(
      queue: queue,
      machine: fx.machine(),
      configRoot: fx.cfg,
      gantryBin: '/opt/gantry/bin/gantry',
      spawner: spawner,
      setsid: true,
      log: _quiet,
    ).launchCommand(['run']);
    expect(withSetsid.executable, 'setsid');
    expect(withSetsid.arguments, ['/opt/gantry/bin/gantry', 'run']);
  });

  test('cancel kills the whole spawned tree without setsid', () async {
    final queue = fx.queue();
    final id = await queue.enqueue(configRoot: fx.cfg, runFileRel: fx.runRel);
    final sup = Supervisor(
      queue: queue,
      machine: fx.machine(),
      configRoot: fx.cfg,
      spawner: const _ShellSpawner('sleep 30 & sleep 30; wait'),
      setsid: false,
      environment: {'HOME': root},
      cancelGrace: const Duration(milliseconds: 300),
      killGrace: const Duration(seconds: 2),
      log: _quiet,
    );
    expect(await sup.tick(), [id]);
    final parent = sup.pidOf(id)!;
    final kids = await _eventually(() {
      final c = _children(parent);
      return c.length >= 2 ? c : null;
    });
    final tree = [parent, ...kids];
    expect(tree.every(processAlive), isTrue);

    expect(await sup.cancel(id), 'killed');
    expect(File('${queue.pathOf(id)}/cancel.request').existsSync(), isTrue);
    await _eventually(() => tree.any(processAlive) ? null : true);
    await _eventually(() => queue.readState(id)!.status == RunStatus.cancelled ? true : null);
    expect(sup.isExecuting(id), isFalse);
  });

  test('HTML pages render escaped text; ?token= sets an HttpOnly cookie', () async {
    final queue = fx.queue();
    final api = fx.api(queue);
    final id = await queue.enqueue(configRoot: fx.cfg, runFileRel: fx.runRel);
    EscalationStore(await queue.open(id)).write(
      const Escalation(
        escalationClass: EscalationClass.other,
        question: '<script>alert(1)</script> ok?',
        options: [EscalationOption(id: 'yes', label: 'Yes')],
        recommendation: 'yes',
      ),
    );

    final list = await _call(api, 'GET', '/ui');
    expect(list.statusCode, 200);
    expect(list.headers['content-type'], contains('text/html'));
    expect(await list.readAsString(), contains(id));

    final detail = await _call(api, 'GET', '/ui/runs/$id');
    expect(detail.statusCode, 200);
    final html = await detail.readAsString();
    expect(html, contains('copy run log'));
    expect(html, contains('<textarea id="runlog"'));
    expect(html, contains('navigator.clipboard'));
    expect(html, contains('&lt;script&gt;alert(1)'));
    expect(html, isNot(contains('<script>alert')));
    expect(html, isNot(contains('http://')));
    expect(html, isNot(contains('https://')));

    expect((await _call(api, 'GET', '/ui', token: null)).statusCode, 401);
    expect((await _call(api, 'GET', '/ui?token=wrong', token: null)).statusCode, 401);
    final login = await _call(api, 'GET', '/ui?token=${Uri.encodeQueryComponent(_token)}', token: null);
    expect(login.statusCode, 302);
    expect(login.headers['location'], '/ui');
    final cookie = login.headers['set-cookie']!;
    expect(cookie, contains('HttpOnly'));
    final pair = cookie.split(';').first;
    expect((await _call(api, 'GET', '/ui/runs/$id', token: null, headers: {'cookie': pair})).statusCode, 200);
  });
}
