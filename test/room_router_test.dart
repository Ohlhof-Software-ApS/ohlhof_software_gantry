@TestOn('mac-os || linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:ohlhof_software_ai_core/workspace.dart';
import 'package:ohlhof_software_gantry/gantry.dart';
import 'package:ohlhof_software_gantry/src/room/condenser.dart';
import 'package:ohlhof_software_gantry/src/room/context_assembler.dart';
import 'package:ohlhof_software_gantry/src/room/escalation_inbox.dart';
import 'package:ohlhof_software_gantry/src/room/memory_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/path_roots.dart';
import 'package:ohlhof_software_gantry/src/room/recall_tools.dart';
import 'package:ohlhof_software_gantry/src/room/room_actions.dart';
import 'package:ohlhof_software_gantry/src/room/room_call_record.dart';
import 'package:ohlhof_software_gantry/src/room/room_debug_log.dart';
import 'package:ohlhof_software_gantry/src/room/room_models.dart';
import 'package:ohlhof_software_gantry/src/room/room_redactor.dart';
import 'package:ohlhof_software_gantry/src/room/room_router.dart';
import 'package:ohlhof_software_gantry/src/room/room_service.dart';
import 'package:ohlhof_software_gantry/src/room/room_tools.dart';
import 'package:ohlhof_software_gantry/src/room/run_readers.dart';
import 'package:ohlhof_software_gantry/src/room/voice_caller.dart';
import 'package:ohlhof_software_gantry/src/room/voice_config.dart';
import 'package:ohlhof_software_gantry/src/server/api_router.dart';
import 'package:ohlhof_software_gantry/src/server/auth.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'support/fake_provider.dart';

const _token = 'room-test-token-0123456789-abcdefghijkl';

class _FakeShell extends ShellRunner {
  _FakeShell();

  final List<List<String>> calls = [];

  int exitCode = 0;

  @override
  Future<ShellResult> runProcess(
    String executable,
    List<String> args, {
    required String workingDirectory,
    Map<String, String> environment = const {},
    bool includeParentEnvironment = false,
    Duration timeout = ShellRunner.defaultTimeout,
    CancelSignal? cancel,
    void Function(String chunk)? onOutput,
  }) async {
    calls.add([executable, ...args]);
    return ShellResult(exitCode: exitCode, output: 'ok', timedOut: false, cancelled: false, durationMs: 1);
  }
}

class _Fx {
  _Fx(this.root);

  final String root;
  final MemoryRoomStore store = MemoryRoomStore();
  final _FakeShell shell = _FakeShell();
  final RoomDebugLog log = RoomDebugLog(sink: (_) {});
  late FakeProvider provider;
  late RoomActions actions;
  late RoomService service;
  late RoomRouter router;

  String get home => '$root/home';

  String get cfg => '$root/config';

  void build(
    List<Object> responses, {
    Map<String, String> env = const {'PATH': '/usr/bin:/bin'},
    bool loadVoices = false,
  }) {
    Directory(cfg).createSync(recursive: true);
    provider = FakeProvider('fake', responses);
    final voices = loadVoices
        ? VoiceConfig.load(cfg)
        : VoiceConfig.defaults(
            cfg,
            defaultRoute: const RouteSpec(role: 'default', providerId: 'fake', model: 'm'),
          );
    final roots = PathRoots([root]);
    final redactor = RoomRedactor.fromEnvironment(env);
    actions = RoomActions(
      store: store,
      home: home,
      configRoot: cfg,
      gantryBin: '/opt/gantry/bin/gantry',
      shell: shell,
      environment: env,
    );
    service = RoomService(
      store: store,
      voices: voices,
      caller: VoiceCaller(config: voices, providers: {'fake': provider}),
      assembler: ContextAssembler(store),
      condenser: Condenser(store, (part, input, sections) async => <String, dynamic>{}),
      recallTools: RecallTools(store, roots),
      tools: RoomTools(roots: roots, runs: RunReaders(home: home)),
      inbox: EscalationInbox(home: home, store: store),
      actions: actions,
      debugLog: log,
      redactor: redactor,
    );
    router = RoomRouter(
      auth: ServerAuth(_token),
      queue: RunQueue(home: home),
      service: service,
      debugLog: log,
      redactor: redactor,
    );
  }
}

Future<Response> _call(Handler handler, String method, String path, {String? token = _token, Object? body}) async {
  final headers = <String, String>{
    if (token != null) 'authorization': 'Bearer $token',
    if (body != null) 'content-type': 'application/json',
  };
  return await handler(
    Request(method, Uri.parse('http://localhost$path'), headers: headers, body: body == null ? null : jsonEncode(body)),
  );
}

List<String> _events(String sse) =>
    [for (final m in RegExp(r'^event: (\w+)$', multiLine: true).allMatches(sse)) m.group(1)!];

Map<String, dynamic> _answer(
  String text, {
  List<Map<String, String>> tools = const [],
  List<Map<String, String>> proposals = const [],
}) => {
  'answer': text,
  'toolRequests': tools,
  'proposedActions': [...proposals],
};

Future<Map<String, dynamic>> _json(Response res) async =>
    jsonDecode(await res.readAsString()) as Map<String, dynamic>;

Future<List<Map<String, dynamic>>> _turns(Handler h) async {
  final res = await _call(h, 'GET', '/room/rooms/general/turns');
  expect(res.statusCode, 200);
  return [for (final t in (await _json(res))['turns'] as List) Map<String, dynamic>.from(t as Map)];
}

Future<String> _waitingEscalation(String home, String runId) async {
  final folder = await RunFolder.open(home, runId);
  final escId = '$runId.e1';
  folder.writeJson(
    'escalations/$escId.json',
    Escalation(
      id: escId,
      escalationClass: EscalationClass.other,
      question: 'Continue with the postgres migration?',
      options: const [
        EscalationOption(id: 'continue', label: 'Continue'),
        EscalationOption(id: 'stop', label: 'Stop'),
      ],
      recommendation: 'continue',
      createdAt: DateTime.utc(2025, 1, 1, 12),
    ).toJson(),
  );
  final state = RunState.fresh(runId: runId)
    ..status = RunStatus.waitingHuman
    ..waitingEscalationId = escId;
  folder.writeState(state);
  return escId;
}

Future<void> _expectNotHandled(MemoryRoomStore store, String escId) async {
  final d = await store.escalationDecision(escId);
  expect(d == null || d.finalText.isEmpty, isTrue, reason: 'unexpected handled row: ${d?.toJson()}');
}

const List<int> _pngSignature = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];

Map<String, String> _png({int padding = 4}) => {
  'mimeType': 'image/png',
  'data': base64.encode([..._pngSignature, ...List<int>.filled(padding, 0)]),
};

RoomCallRecord _record({
  required String room,
  int? turn,
  int inTokens = 0,
  int outTokens = 0,
  double? cost,
  required DateTime created,
  String request = '',
}) => RoomCallRecord(
  roomId: room,
  turnId: turn,
  voice: 'lead',
  route: 'fake:m',
  model: 'm',
  inputTokens: inTokens,
  outputTokens: outTokens,
  costUsd: cost,
  durationMs: 7,
  request: request,
  created: created,
);

Map<String, dynamic> _byKey(List<dynamic> list, String key, Object value) =>
    Map<String, dynamic>.from(list.firstWhere((e) => (e as Map)[key] == value) as Map);

void main() {
  late Directory tmp;
  late _Fx fx;
  late String runId;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('gantry_room_router_');
    fx = _Fx(tmp.resolveSymbolicLinksSync());
    final folder = await RunFolder.create(home: fx.home, workspace: 'ws', run: 'one', now: DateTime(2025, 1, 1, 12));
    folder.writeState(RunState.fresh(runId: folder.runId));
    runId = folder.runId;
    await fx.store.ensureRoom();
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  test('room routes answer 401 without a bearer', () async {
    fx.build(const []);
    final h = fx.router.handler;
    expect((await _call(h, 'GET', '/room/rooms', token: null)).statusCode, 401);
    expect((await _call(h, 'GET', '/room/status', token: null)).statusCode, 401);
    final post = await _call(h, 'POST', '/room/rooms/general/turns', token: null, body: {'prompt': 'hi'});
    expect(post.statusCode, 401);
    expect(post.headers['www-authenticate'], 'Bearer');
  });

  test('POST a turn streams SSE phase events ending in done and stores both turns', () async {
    fx.build([_answer('hello Frank')]);
    final res = await _call(fx.router.handler, 'POST', '/room/rooms/general/turns', body: {'prompt': 'plan the next run'});
    expect(res.statusCode, 200);
    expect(res.headers['content-type'], contains('text/event-stream'));
    final names = _events(await res.readAsString());
    expect(names, containsAll(['started', 'context', 'answer']));
    expect(names.last, 'done');
    final turns = await fx.store.listTurns(kGeneralRoomId);
    expect(turns.map((t) => t.role).toList(), [TurnRole.user, TurnRole.assistant]);
    expect(turns.last.content, 'hello Frank');
  });

  test('summary voice context carries FTS-selected condensed and journal items matching the prompt', () async {
    fx.build([_answer('noted')]);
    await fx.store.addSummary(TurnSummary(
      roomId: kGeneralRoomId,
      turnId: 87,
      consensus: 'postgres migration uses versioned sql files',
      created: DateTime.utc(2025, 1, 1),
    ));
    await fx.store.addSummary(TurnSummary(
      roomId: kGeneralRoomId,
      turnId: 5,
      consensus: 'frontend colours stay blue',
      created: DateTime.utc(2025, 1, 1),
    ));
    await fx.store.upsertJournal(roomId: kGeneralRoomId, day: '2025-01-01', content: 'postgres migration rehearsal planned');
    final res = await _call(
      fx.router.handler,
      'POST',
      '/room/rooms/general/turns',
      body: {'prompt': 'what about the postgres migration plan', 'voice': 'ux'},
    );
    expect(_events(await res.readAsString()).last, 'done');
    final sections = fx.provider.requests.first.contextSections;
    final condensed = sections.where((s) => s.startsWith('[condensed t87]')).toList();
    expect(condensed, hasLength(1));
    expect(condensed.single, contains('postgres'));
    expect(sections.any((s) => s.startsWith('[journal 2025-01-01]')), isTrue);
    expect(sections.any((s) => s.startsWith('[condensed t5]')), isFalse);
    expect(sections.any((s) => s.contains('what about the postgres migration plan')), isFalse);
  });

  test('critic context has no earlier user turns, only the last lead answer', () async {
    final earlier = await fx.store.appendTurn(roomId: kGeneralRoomId, role: TurnRole.user, content: 'secret earlier note');
    final lead = await fx.store.appendTurn(
      roomId: kGeneralRoomId,
      role: TurnRole.assistant,
      voice: 'lead',
      content: 'lead proposes a plan',
    );
    fx.build([_answer('critique')]);
    final res = await _call(
      fx.router.handler,
      'POST',
      '/room/rooms/general/turns',
      body: {'prompt': 'challenge it', 'voice': 'critic'},
    );
    expect(_events(await res.readAsString()).last, 'done');
    expect(fx.provider.requests, hasLength(1));
    final sections = fx.provider.requests.first.contextSections;
    expect(sections.any((s) => s.contains('secret earlier note')), isFalse);
    expect(sections.any((s) => s.startsWith(verbatimLabel(earlier.id))), isFalse);
    expect(sections.any((s) => s.startsWith('[verbatim')), isFalse);
    final leadSections = sections.where((s) => s.contains(kLastLeadAnswerLabel)).toList();
    expect(leadSections, hasLength(1));
    expect(leadSections.single, startsWith('[t${lead.id} · '));
    expect(leadSections.single, endsWith('$kLastLeadAnswerLabel\nlead proposes a plan'));
  });

  test('tool loop: recall then answer; at most 4 tool rounds plus a forced final', () async {
    final earlier = await fx.store.appendTurn(roomId: kGeneralRoomId, role: TurnRole.user, content: 'earlier note');
    final recall = {'tool': 'recall', 'arg': '${earlier.id}'};
    fx.build([
      _answer('', tools: [recall]),
      _answer('final answer'),
    ]);
    final res = await _call(fx.router.handler, 'POST', '/room/rooms/general/turns', body: {'prompt': 'what did I note?'});
    final names = _events(await res.readAsString());
    expect(names, contains('tool'));
    expect(names.last, 'done');
    expect(fx.provider.requests, hasLength(2));
    final answerTurn = (await fx.store.listTurns(kGeneralRoomId)).last;
    expect(answerTurn.content, 'final answer');
    expect(await fx.store.artefactRefsForTurn(answerTurn.id), hasLength(1));

    fx.build([for (var i = 0; i < 5; i++) _answer('', tools: [recall])]);
    final res2 = await _call(fx.router.handler, 'POST', '/room/rooms/general/turns', body: {'prompt': 'again'});
    final names2 = _events(await res2.readAsString());
    expect(names2.last, 'done');
    expect(names2, isNot(contains('error')));
    expect(fx.provider.requests, hasLength(5));
    expect(fx.provider.remaining, 0);
  });

  test('[action-schema] a validate proposal without runFile is refused and the refusal reaches the voice', () async {
    fx.build([
      _answer('', proposals: [
        {'kind': 'validate', 'runFile': ''},
      ]),
      _answer('The validate proposal was refused: it needs a runFile.'),
    ]);
    final res = await _call(fx.router.handler, 'POST', '/room/rooms/general/turns', body: {'prompt': 'validate my run'});
    expect(res.statusCode, 200);
    final names = _events(await res.readAsString());
    expect(names, contains('answer'));
    expect(names.last, 'done');
    expect(fx.provider.requests, hasLength(2));
    expect(fx.provider.requests[0].input, isNot(contains('refused (validate)')));
    final second = fx.provider.requests[1].input;
    expect(second, contains('refused (validate)'));
    expect(second, contains('requires parameter runFile'));
    expect(await fx.store.listActions(), isEmpty);
    final answer = (await fx.store.listTurns(kGeneralRoomId)).last;
    expect(answer.role, TurnRole.assistant);
    expect(answer.content, contains('refused'));
    expect(answer.content, isNot(contains('proposed #')));
    expect(fx.shell.calls, isEmpty);
  });

  test('[action-schema] a validate proposal with runFile is accepted as proposed and never executes', () async {
    fx.build([
      _answer('', proposals: [
        {'kind': 'validate', 'runFile': 'workspaces/ws/runs/x.run.yaml'},
      ]),
      _answer('I proposed validating the run file.'),
    ]);
    final res = await _call(fx.router.handler, 'POST', '/room/rooms/general/turns', body: {'prompt': 'validate my run'});
    final sse = await res.readAsString();
    expect(_events(sse).last, 'done');
    final stored = await fx.store.listActions();
    expect(stored, hasLength(1));
    expect(stored.single.kind, ActionKind.validate);
    expect(stored.single.status, ActionStatus.proposed);
    expect(stored.single.params['runFile'], 'workspaces/ws/runs/x.run.yaml');
    expect(fx.provider.requests[1].input, contains('proposed action #${stored.single.id}'));
    final answer = (await fx.store.listTurns(kGeneralRoomId)).last;
    expect(answer.content, contains(kRoomActionSummaryPrefix));
    expect(answer.content, contains('#${stored.single.id} validate'));
    expect(answer.content, contains(': proposed'));
    expect(fx.shell.calls, isEmpty);
  });

  test('[failed-turns] [tool-trace] a failed turn is stored failed, retry reuses it and the trace is returned', () async {
    final notes = '${fx.root}/notes.txt';
    File(notes).writeAsStringSync('hello notes\n');
    fx.build([
      StateError('provider down'),
      _answer('', tools: [
        {'tool': 'read', 'arg': notes},
      ]),
      _answer('final answer'),
    ]);
    final h = fx.router.handler;
    final first = await _call(h, 'POST', '/room/rooms/general/turns', body: {'prompt': 'read my notes'});
    final names = _events(await first.readAsString());
    expect(names, contains('error'));
    expect(names.last, 'done');

    var turns = await _turns(h);
    expect(turns, hasLength(1));
    final user = turns.single;
    expect(user['role'], TurnRole.user);
    expect(user['state'], TurnState.failed);
    expect('${user['error']}', isNotEmpty);
    expect(user['toolTrace'], isEmpty);
    final userId = (user['id'] as num).toInt();

    final retry = await _call(h, 'POST', '/room/turns/$userId/retry');
    expect(retry.statusCode, 200);
    expect(retry.headers['content-type'], contains('text/event-stream'));
    final retryNames = _events(await retry.readAsString());
    expect(retryNames, contains('answer'));
    expect(retryNames, isNot(contains('error')));
    expect(retryNames.last, 'done');

    turns = await _turns(h);
    final users = turns.where((t) => t['role'] == TurnRole.user).toList();
    expect(users, hasLength(1));
    expect(users.single['id'], userId);
    expect(users.single['state'], TurnState.ok);
    final assistant = turns.lastWhere((t) => t['role'] == TurnRole.assistant);
    expect(assistant['content'], 'final answer');
    final trace = assistant['toolTrace'] as List;
    expect(trace, isNotEmpty);
    final entry = Map<String, dynamic>.from(trace.first as Map);
    expect(entry['tool'], 'read');
    expect(entry['arguments'], notes);
    expect('${entry['result']}', contains('hello notes'));
    expect('${entry['ref']}', isNotEmpty);

    final single = await _call(h, 'GET', '/room/turns/${assistant['id']}');
    expect(((await _json(single))['turn'] as Map)['toolTrace'], isNotEmpty);

    final again = await _call(h, 'POST', '/room/turns/$userId/retry');
    expect(again.statusCode, 409);
    expect(await again.readAsString(), contains('not a failed user turn'));
    expect((await _call(h, 'POST', '/room/turns/9999/retry')).statusCode, 404);
    expect((await _call(h, 'POST', '/room/turns/abc/retry')).statusCode, 400);
    expect((await _call(h, 'POST', '/room/turns/$userId/retry', token: null)).statusCode, 401);
    expect(fx.provider.requests, hasLength(3));
  });

  test('[debug-log] GET /room/debug/log returns voice-call lines behind auth', () async {
    fx.build([_answer('hi')]);
    final h = fx.router.handler;
    final turn = await _call(h, 'POST', '/room/rooms/general/turns', body: {'prompt': 'hello'});
    expect(_events(await turn.readAsString()).last, 'done');

    final res = await _call(h, 'GET', '/room/debug/log');
    expect(res.statusCode, 200);
    final lines = (await _json(res))['lines'] as List;
    expect(lines.any((l) => '$l'.contains('lead')), isTrue, reason: '$lines');

    final one = await _call(h, 'GET', '/room/debug/log?limit=1');
    expect((await _json(one))['lines'] as List, hasLength(1));
    expect((await _call(h, 'GET', '/room/debug/log?limit=abc')).statusCode, 400);
    expect((await _call(h, 'GET', '/room/debug/log', token: null)).statusCode, 401);

    final log = RoomDebugLog(sink: (_) {})..add('standalone line');
    final bare = RoomRouter(auth: ServerAuth(_token), queue: RunQueue(home: fx.home), debugLog: log);
    final bareRes = await _call(bare.handler, 'GET', '/room/debug/log');
    expect(bareRes.statusCode, 200);
    expect(((await _json(bareRes))['lines'] as List).single, contains('standalone line'));
    final none = RoomRouter(auth: ServerAuth(_token), queue: RunQueue(home: fx.home));
    expect((await _json(await _call(none.handler, 'GET', '/room/debug/log')))['lines'], isEmpty);
  });

  test('[artefact-api] GET /room/artefact reads inside the roots and refuses outside', () async {
    fx.build(const []);
    final h = fx.router.handler;
    final inside = '${fx.root}/notes.txt';
    File(inside).writeAsStringSync('artefact content line\n');
    final outsideDir = Directory(Directory.systemTemp.createTempSync('gantry_room_outside_').resolveSymbolicLinksSync());
    addTearDown(() => outsideDir.deleteSync(recursive: true));
    final outside = '${outsideDir.path}/secret.txt';
    File(outside).writeAsStringSync('top secret\n');

    final ok = await _call(h, 'GET', '/room/artefact?ref=${Uri.encodeQueryComponent(inside)}');
    expect(ok.statusCode, 200);
    final body = await _json(ok);
    expect(body['ref'], inside);
    expect(body['content'], contains('artefact content line'));
    expect('${body['label']}', isNotEmpty);

    final denied = await _call(h, 'GET', '/room/artefact?ref=${Uri.encodeQueryComponent(outside)}');
    expect(denied.statusCode, 403);
    expect(await denied.readAsString(), isNot(contains('top secret')));

    final missing = await _call(h, 'GET', '/room/artefact?ref=${Uri.encodeQueryComponent('${fx.root}/missing.txt')}');
    expect(missing.statusCode, 404);
    expect((await _call(h, 'GET', '/room/artefact')).statusCode, 400);
    expect((await _call(h, 'GET', '/room/artefact?ref=%20')).statusCode, 400);
    expect((await _call(h, 'GET', '/room/artefact?ref=${Uri.encodeQueryComponent(inside)}', token: null)).statusCode, 401);
  });

  test('[artefact-api] GET /room/journal returns the day journal with clear errors', () async {
    fx.build(const []);
    final h = fx.router.handler;
    await fx.store.upsertJournal(roomId: kGeneralRoomId, day: '2026-01-02', content: 'the journal of the day');

    final ok = await _call(h, 'GET', '/room/journal?room=general&day=2026-01-02');
    expect(ok.statusCode, 200);
    final body = await _json(ok);
    expect(body['roomId'], kGeneralRoomId);
    expect(body['day'], '2026-01-02');
    expect(body['content'], 'the journal of the day');

    final bad = await _call(h, 'GET', '/room/journal?room=general&day=yesterday');
    expect(bad.statusCode, 400);
    expect(await bad.readAsString(), contains('day must be yyyy-mm-dd'));
    expect((await _call(h, 'GET', '/room/journal?room=general')).statusCode, 400);
    expect((await _call(h, 'GET', '/room/journal?day=2026-01-02')).statusCode, 400);
    final none = await _call(h, 'GET', '/room/journal?room=general&day=2026-01-03');
    expect(none.statusCode, 404);
    expect(await none.readAsString(), contains('no journal for general on 2026-01-03'));
    expect((await _call(h, 'GET', '/room/journal?room=ws-nope&day=2026-01-02')).statusCode, 404);
    expect((await _call(h, 'GET', '/room/journal?room=general&day=2026-01-02', token: null)).statusCode, 401);
  });

  test('new store routes answer 503 without a store', () async {
    final router = RoomRouter(auth: ServerAuth(_token), queue: RunQueue(home: fx.home));
    expect((await _call(router.handler, 'GET', '/room/artefact?ref=x')).statusCode, 503);
    expect((await _call(router.handler, 'GET', '/room/journal?room=general&day=2026-01-02')).statusCode, 503);
    expect((await _call(router.handler, 'POST', '/room/turns/1/retry')).statusCode, 503);
    expect((await _call(router.handler, 'GET', '/room/attachments/1')).statusCode, 503);
    expect((await _call(router.handler, 'GET', '/room/calls')).statusCode, 503);
    expect((await _call(router.handler, 'GET', '/room/calls/1')).statusCode, 503);
    expect((await _call(router.handler, 'GET', '/room/usage')).statusCode, 503);
  });

  test('unknown voice, empty prompt and unknown room are rejected before streaming', () async {
    fx.build(const []);
    final h = fx.router.handler;
    expect((await _call(h, 'POST', '/room/rooms/general/turns', body: {'prompt': 'x', 'voice': 'nobody'})).statusCode, 400);
    expect((await _call(h, 'POST', '/room/rooms/general/turns', body: {'prompt': '  '})).statusCode, 400);
    expect((await _call(h, 'POST', '/room/rooms/ws-missing/turns', body: {'prompt': 'x'})).statusCode, 404);
    expect(fx.provider.requests, isEmpty);
  });

  test('actions approve and reject via HTTP; nothing executes without approve', () async {
    fx.build(const []);
    final h = fx.router.handler;
    final a = await fx.actions.propose(kind: ActionKind.cancel, params: {'runId': runId});
    expect(fx.shell.calls, isEmpty);
    final ok = await _call(h, 'POST', '/room/actions/${a.id}/approve');
    expect(ok.statusCode, 200);
    expect((await fx.store.action(a.id))!.status, ActionStatus.executed);
    expect(fx.shell.calls, hasLength(1));

    final b = await fx.actions.propose(kind: ActionKind.cancel, params: {'runId': runId});
    expect((await _call(h, 'POST', '/room/actions/${b.id}/reject')).statusCode, 200);
    expect((await _call(h, 'POST', '/room/actions/${b.id}/approve')).statusCode, 409);
    expect(fx.shell.calls, hasLength(1));

    final c = await fx.actions.propose(kind: ActionKind.cancel, params: {'runId': runId});
    expect((await _call(h, 'GET', '/room/actions')).statusCode, 200);
    expect((await fx.store.action(c.id))!.status, ActionStatus.proposed);
    expect(fx.shell.calls, hasLength(1));
  });

  group('approve confirm', () {
    test('a dangerous command needs {"confirm":true}; a plain approve answers 4xx and runs nothing', () async {
      fx.build(const []);
      final h = fx.router.handler;
      final a = await fx.actions.propose(
        kind: ActionKind.command,
        params: {'command': 'git push origin main', 'cwd': fx.root},
      );
      expect(a.params['dangerous'], isTrue);

      final plain = await _call(h, 'POST', '/room/actions/${a.id}/approve');
      expect(plain.statusCode, inInclusiveRange(400, 499));
      expect(await plain.readAsString(), contains('confirm'));
      expect(fx.shell.calls, isEmpty);
      expect((await fx.store.action(a.id))!.status, ActionStatus.proposed);

      final unconfirmed = await _call(h, 'POST', '/room/actions/${a.id}/approve', body: {'confirm': false});
      expect(unconfirmed.statusCode, inInclusiveRange(400, 499));
      expect(fx.shell.calls, isEmpty);

      final confirmed = await _call(h, 'POST', '/room/actions/${a.id}/approve', body: {'confirm': true});
      expect(confirmed.statusCode, 200);
      expect(fx.shell.calls, hasLength(1));
      expect(fx.shell.calls.single.last, 'git push origin main');
      final stored = (await fx.store.action(a.id))!;
      expect(stored.status, ActionStatus.executed);
      expect(((await _json(confirmed))['action'] as Map)['status'], ActionStatus.executed);
    });

    test('a body-less approve of a validate action still works', () async {
      fx.build(const []);
      final a = await fx.actions.propose(kind: ActionKind.validate, params: {'runFile': 'workspaces/ws/runs/x.run.yaml'});
      final res = await _call(fx.router.handler, 'POST', '/room/actions/${a.id}/approve');
      expect(res.statusCode, 200);
      expect(fx.shell.calls, hasLength(1));
      expect((await fx.store.action(a.id))!.status, ActionStatus.executed);
    });

    test('a non-object approve body is refused with 400 and runs nothing', () async {
      fx.build(const []);
      final a = await fx.actions.propose(kind: ActionKind.validate, params: {'runFile': 'workspaces/ws/runs/x.run.yaml'});
      final res = await _call(fx.router.handler, 'POST', '/room/actions/${a.id}/approve', body: [1]);
      expect(res.statusCode, 400);
      expect(fx.shell.calls, isEmpty);
      expect((await fx.store.action(a.id))!.status, ActionStatus.proposed);
    });
  });

  group('turn images', () {
    test('7 images are refused with 400 before any voice call', () async {
      fx.build(const []);
      final res = await _call(
        fx.router.handler,
        'POST',
        '/room/rooms/general/turns',
        body: {
          'prompt': 'look',
          'images': [for (var i = 0; i < 7; i++) _png()],
        },
      );
      expect(res.statusCode, 400);
      expect(fx.provider.requests, isEmpty);
      expect(await fx.store.listTurns(kGeneralRoomId), isEmpty);
    });

    test('an image over 5 MB is refused with 400', () async {
      fx.build(const []);
      final res = await _call(
        fx.router.handler,
        'POST',
        '/room/rooms/general/turns',
        body: {
          'prompt': 'look',
          'images': [_png(padding: 5 * 1024 * 1024 + 1)],
        },
      );
      expect(res.statusCode, 400);
      expect(fx.provider.requests, isEmpty);
    });

    test('a GIF is refused with 400', () async {
      fx.build(const []);
      final res = await _call(
        fx.router.handler,
        'POST',
        '/room/rooms/general/turns',
        body: {
          'prompt': 'look',
          'images': [
            {'mimeType': 'image/gif', 'data': base64.encode([...ascii.encode('GIF89a'), 0, 0, 0, 0])},
          ],
        },
      );
      expect(res.statusCode, 400);
      expect(fx.provider.requests, isEmpty);
    });

    test('bytes that do not match the declared type are refused', () {
      expect(
        () => parseTurnImages([
          {'mimeType': 'image/jpeg', 'data': base64.encode([..._pngSignature, 0])},
        ]),
        throwsFormatException,
      );
      expect(() => parseTurnImages('nope'), throwsFormatException);
      expect(
        () => parseTurnImages([
          {'mimeType': 'image/png', 'data': '!!!not base64'},
        ]),
        throwsFormatException,
      );
      expect(parseTurnImages(null), isEmpty);
    });

    test('a valid PNG with a data URL prefix is stored and the non-capable route gets the text note', () async {
      fx.build([_answer('seen')]);
      final png = _png();
      final res = await _call(
        fx.router.handler,
        'POST',
        '/room/rooms/general/turns',
        body: {
          'prompt': 'look at this',
          'images': [
            {'mimeType': 'image/png', 'data': 'data:image/png;base64,${png['data']}'},
          ],
        },
      );
      expect(res.statusCode, 200);
      expect(_events(await res.readAsString()).last, 'done');
      expect(fx.provider.requests, hasLength(1));
      expect(fx.provider.requests.first.input, contains(kRoomImagesUnreadableNote));
      final user = (await fx.store.listTurns(kGeneralRoomId)).first;
      expect(user.attachments, hasLength(1));
      expect(user.attachments.single.mimeType, 'image/png');
    });

    test('a stored image is served by GET /room/attachments/<id> with its content type', () async {
      fx.build([_answer('seen')]);
      final bytes = [..._pngSignature, 1, 2, 3, 4];
      final h = fx.router.handler;
      final res = await _call(
        h,
        'POST',
        '/room/rooms/general/turns',
        body: {
          'prompt': 'look',
          'images': [
            {'mimeType': 'image/png', 'data': base64.encode(bytes)},
          ],
        },
      );
      expect(_events(await res.readAsString()).last, 'done');

      final turnsRes = await _call(h, 'GET', '/room/rooms/general/turns');
      final turnsText = await turnsRes.readAsString();
      expect(turnsText, isNot(contains(base64.encode(bytes))));
      final turns = [for (final t in (jsonDecode(turnsText) as Map)['turns'] as List) Map<String, dynamic>.from(t as Map)];
      final user = turns.firstWhere((t) => t['role'] == TurnRole.user);
      final attachments = user['attachments'] as List;
      expect(attachments, hasLength(1));
      final meta = Map<String, dynamic>.from(attachments.single as Map);
      expect(meta.keys.toSet(), {'id', 'mimeType'});
      expect(meta['mimeType'], 'image/png');
      final id = (meta['id'] as num).toInt();
      expect(id, greaterThan(0));

      final got = await _call(h, 'GET', '/room/attachments/$id');
      expect(got.statusCode, 200);
      expect(got.headers['content-type'], 'image/png');
      expect(await got.read().expand((c) => c).toList(), bytes);

      final unknown = await _call(h, 'GET', '/room/attachments/9999');
      expect(unknown.statusCode, 404);
      expect((await _json(unknown))['error'], isNotNull);
      expect((await _call(h, 'GET', '/room/attachments/abc')).statusCode, 404);
      expect((await _call(h, 'GET', '/room/attachments/$id', token: null)).statusCode, 401);
    });
  });

  test('GET /room/actions redacts secret env values in the output tail', () async {
    fx.build(const [], env: const {'PATH': '/usr/bin:/bin', 'TEST_API_KEY': 'abcdefgh12345'});
    await fx.store.saveAction(
      RoomAction(
        roomId: kGeneralRoomId,
        kind: ActionKind.validate,
        status: ActionStatus.executed,
        outputTail: 'key=abcdefgh12345 done',
        exitCode: 0,
        proposedAt: DateTime.utc(2025, 1, 1),
      ),
    );
    final res = await _call(fx.router.handler, 'GET', '/room/actions');
    expect(res.statusCode, 200);
    final text = await res.readAsString();
    expect(text, contains('[redacted]'));
    expect(text, isNot(contains('abcdefgh12345')));
  });

  test('the status board lists the fixture runs', () async {
    fx.build(const []);
    final res = await _call(fx.router.handler, 'GET', '/room/status');
    expect(res.statusCode, 200);
    final runs = (jsonDecode(await res.readAsString()) as Map)['runs'] as List;
    expect([for (final r in runs) (r as Map)['runId']], contains(runId));
  });

  test('without a store: 503 on store routes, status and health still 200', () async {
    final router = RoomRouter(auth: ServerAuth(_token), queue: RunQueue(home: fx.home));
    final rooms = await _call(router.handler, 'GET', '/room/rooms');
    expect(rooms.statusCode, 503);
    expect(await rooms.readAsString(), contains('room store unavailable'));
    expect((await _call(router.handler, 'GET', '/room/status')).statusCode, 200);
    final health = await _call(router.handler, 'GET', '/room/health');
    expect(health.statusCode, 200);
    expect(await health.readAsString(), contains('unavailable'));
  });

  test('GantryApi mounts the room handler additively', () async {
    fx.build(const []);
    final api = GantryApi(
      queue: RunQueue(home: fx.home),
      auth: ServerAuth(_token),
      configRoot: fx.cfg,
      roomHandler: fx.router.handler,
    );
    expect((await _call(api.handler, 'GET', '/runs')).statusCode, 200);
    expect((await _call(api.handler, 'GET', '/room/health')).statusCode, 200);
    expect((await _call(api.handler, 'GET', '/room/nope')).statusCode, 404);
  });

  test('GET /room/search is scoped to one room or spans all rooms', () async {
    fx.build(const []);
    final alpha = await fx.store.ensureRoom(workspace: 'alpha');
    await fx.store.appendTurn(roomId: kGeneralRoomId, role: TurnRole.user, content: 'deploy to hetzner next week');
    await fx.store.appendTurn(roomId: alpha.id, role: TurnRole.user, content: 'hetzner server sizing');
    await fx.store.appendTurn(roomId: alpha.id, role: TurnRole.user, content: 'unrelated colours');
    final h = fx.router.handler;

    final scoped = await _call(h, 'GET', '/room/search?q=hetzner&room=general');
    expect(scoped.statusCode, 200);
    final scopedHits = (await _json(scoped))['hits'] as List;
    expect(scopedHits, hasLength(1));
    expect({for (final x in scopedHits) (x as Map)['roomId']}, {kGeneralRoomId});
    expect((scopedHits.single as Map)['text'], contains('hetzner'));

    final all = await _call(h, 'GET', '/room/search?q=hetzner');
    expect(all.statusCode, 200);
    final allHits = (await _json(all))['hits'] as List;
    expect(allHits, hasLength(2));
    expect({for (final x in allHits) (x as Map)['roomId']}, {kGeneralRoomId, alpha.id});

    final blank = await _call(h, 'GET', '/room/search?q=');
    expect(blank.statusCode, 200);
    expect((await _json(blank))['hits'], isEmpty);
  });

  test('GET /room/voices reports turns since last spoken and the nudge flag at threshold 10', () async {
    fx.build(const []);
    await fx.store.appendTurn(roomId: kGeneralRoomId, role: TurnRole.assistant, voice: 'lead', content: 'plan');
    for (var i = 0; i < 10; i++) {
      await fx.store.appendTurn(roomId: kGeneralRoomId, role: TurnRole.user, content: 'note $i');
    }
    final h = fx.router.handler;

    Future<Map<String, Map<String, dynamic>>> state() async {
      final res = await _call(h, 'GET', '/room/voices?room=general');
      expect(res.statusCode, 200);
      final body = await _json(res);
      expect(body['room'], kGeneralRoomId);
      return {
        for (final v in body['voices'] as List) '${(v as Map)['voiceId']}': Map<String, dynamic>.from(v),
      };
    }

    final first = await state();
    expect(first.keys, containsAll(VoiceConfig.defaultVoiceIds));
    expect(first['lead']!['turnsSinceLastSpoke'], 10);
    expect(first['lead']!['everSpoke'], isTrue);
    expect(first['lead']!['nudge'], isFalse);
    expect(first['lead']!['available'], isTrue);
    expect(first['critic']!['everSpoke'], isFalse);
    expect(first['critic']!['turnsSinceLastSpoke'], 11);
    expect(first['critic']!['nudge'], isTrue);

    await fx.store.appendTurn(roomId: kGeneralRoomId, role: TurnRole.user, content: 'one more');
    final second = await state();
    expect(second['lead']!['turnsSinceLastSpoke'], 11);
    expect(second['lead']!['nudge'], isTrue);
  });

  test('[doc-errors] GET /room/voices lists the missing doc of a voice and an empty list otherwise', () async {
    Directory('${fx.cfg}/room').createSync(recursive: true);
    File('${fx.cfg}/room/voices.yaml').writeAsStringSync('''
voices:
  - id: lead
    route: fake:m
    docs:
      - room/missing-doc.md
''');
    fx.build(const [], loadVoices: true);
    final res = await _call(fx.router.handler, 'GET', '/room/voices?room=general');
    expect(res.statusCode, 200);
    final voices = (await _json(res))['voices'] as List;
    final lead = _byKey(voices, 'voiceId', 'lead');
    final leadErrors = lead['docErrors'] as List;
    expect(leadErrors, hasLength(1));
    expect((leadErrors.single as Map)['path'], 'room/missing-doc.md');
    final critic = _byKey(voices, 'voiceId', 'critic');
    expect(critic['docErrors'], isEmpty);
  });

  group('[call-records]', () {
    test('GET /room/calls lists without the request body; GET /room/calls/<id> returns it', () async {
      fx.build(const []);
      final t = DateTime.utc(2026, 1, 2, 10);
      final a5 = await fx.store.saveCallRecord(_record(room: 'A', turn: 5, created: t, request: 'REQ-BODY'));
      await fx.store.saveCallRecord(_record(room: 'A', turn: 6, created: t, request: 'REQ-BODY'));
      await fx.store.saveCallRecord(_record(room: 'B', created: t, request: 'REQ-BODY'));
      final h = fx.router.handler;

      final list = await _call(h, 'GET', '/room/calls?room=A&turn=5');
      expect(list.statusCode, 200);
      final text = await list.readAsString();
      expect(text, isNot(contains('REQ-BODY')));
      expect(text, isNot(contains('"request"')));
      final calls = (jsonDecode(text) as Map)['calls'] as List;
      expect(calls, hasLength(1));
      expect((calls.single as Map)['id'], a5.id);
      expect((calls.single as Map)['turnId'], 5);

      final roomA = await _json(await _call(h, 'GET', '/room/calls?room=A'));
      expect(roomA['calls'] as List, hasLength(2));
      final all = await _json(await _call(h, 'GET', '/room/calls'));
      expect(all['calls'] as List, hasLength(3));

      final one = await _call(h, 'GET', '/room/calls/${a5.id}');
      expect(one.statusCode, 200);
      final oneText = await one.readAsString();
      expect(oneText, contains('REQ-BODY'));
      expect(((jsonDecode(oneText) as Map)['call'] as Map)['request'], 'REQ-BODY');

      final unknown = await _call(h, 'GET', '/room/calls/999999');
      expect(unknown.statusCode, 404);
      expect((await _json(unknown))['error'], isNotNull);
      expect((await _call(h, 'GET', '/room/calls/abc')).statusCode, 400);
      expect((await _call(h, 'GET', '/room/calls?turn=x')).statusCode, 400);
      expect((await _call(h, 'GET', '/room/calls', token: null)).statusCode, 401);
    });

    test('GET /room/usage returns per-call, per-room, per-day and overall totals', () async {
      fx.build(const []);
      final r1 = await fx.store.saveCallRecord(
        _record(room: 'A', turn: 1, inTokens: 100, outTokens: 10, cost: 0.5, created: DateTime.utc(2026, 1, 1, 10)),
      );
      final r2 = await fx.store.saveCallRecord(
        _record(room: 'A', turn: 2, inTokens: 200, outTokens: 20, cost: 0.25, created: DateTime.utc(2026, 1, 2, 10)),
      );
      await fx.store.saveCallRecord(
        _record(room: 'B', inTokens: 50, outTokens: 5, created: DateTime.utc(2026, 1, 2, 11), request: 'REQ-BODY'),
      );
      final h = fx.router.handler;

      final res = await _call(h, 'GET', '/room/usage');
      expect(res.statusCode, 200);
      final text = await res.readAsString();
      expect(text, isNot(contains('REQ-BODY')));
      final body = jsonDecode(text) as Map<String, dynamic>;
      final calls = body['calls'] as List;
      expect(calls, hasLength(3));
      expect(_byKey(calls, 'id', r1.id)['costUsd'], closeTo(0.5, 1e-9));

      final rooms = body['rooms'] as List;
      final a = _byKey(rooms, 'roomId', 'A');
      expect(a['calls'], 2);
      expect(a['inputTokens'], 300);
      expect(a['outputTokens'], 30);
      expect((a['costUsd'] as num).toDouble(), closeTo(0.75, 1e-9));
      expect(a['unknownCostCalls'], 0);
      final b = _byKey(rooms, 'roomId', 'B');
      expect(b['calls'], 1);
      expect(b['unknownCostCalls'], 1);
      expect((b['costUsd'] as num).toDouble(), closeTo(0, 1e-9));

      final days = body['days'] as List;
      final d1 = _byKey(days, 'day', '2026-01-01');
      expect(d1['calls'], 1);
      expect((d1['costUsd'] as num).toDouble(), closeTo(0.5, 1e-9));
      final d2 = _byKey(days, 'day', '2026-01-02');
      expect(d2['calls'], 2);
      expect(d2['inputTokens'], 250);
      expect(d2['unknownCostCalls'], 1);

      final total = Map<String, dynamic>.from(body['total'] as Map);
      expect(total['calls'], 3);
      expect(total['inputTokens'], 350);
      expect(total['outputTokens'], 35);
      expect((total['costUsd'] as num).toDouble(), closeTo(0.75, 1e-9));
      expect(total['unknownCostCalls'], 1);

      final filtered = await _json(await _call(h, 'GET', '/room/usage?room=A&day=2026-01-02'));
      final fCalls = filtered['calls'] as List;
      expect(fCalls, hasLength(1));
      expect((fCalls.single as Map)['id'], r2.id);
      expect(((filtered['total'] as Map)['costUsd'] as num).toDouble(), closeTo(0.25, 1e-9));

      expect((await _call(h, 'GET', '/room/usage?day=yesterday')).statusCode, 400);
      expect((await _call(h, 'GET', '/room/usage?day=2026-13-01')).statusCode, 400);
      expect((await _call(h, 'GET', '/room/usage', token: null)).statusCode, 401);
    });

    test('callUsageJson sums known costs and counts unknown ones', () {
      final out = callUsageJson([
        _record(room: 'x', turn: 1, inTokens: 10, outTokens: 1, cost: 0.5, created: DateTime.utc(2026, 2, 1, 23)),
        _record(room: 'y', inTokens: 20, outTokens: 2, created: DateTime.utc(2026, 2, 2, 1)),
      ]);
      expect(out['calls'] as List, hasLength(2));
      expect(((out['calls'] as List).first as Map).containsKey('request'), isFalse);
      final rooms = out['rooms'] as List;
      expect([for (final r in rooms) (r as Map)['roomId']], ['x', 'y']);
      final days = out['days'] as List;
      expect([for (final d in days) (d as Map)['day']], ['2026-02-01', '2026-02-02']);
      final total = out['total'] as Map;
      expect(total['calls'], 2);
      expect(total['inputTokens'], 30);
      expect(total['outputTokens'], 3);
      expect(total['costUsd'], closeTo(0.5, 1e-9));
      expect(total['unknownCostCalls'], 1);
      final empty = callUsageJson(const []);
      expect(empty['calls'], isEmpty);
      expect((empty['total'] as Map)['calls'], 0);
    });
  });

  test('GET /room/inbox lists the waiting escalation with its parsed content', () async {
    fx.build(const []);
    final escId = await _waitingEscalation(fx.home, runId);
    final res = await _call(fx.router.handler, 'GET', '/room/inbox');
    expect(res.statusCode, 200);
    final items = (await _json(res))['escalations'] as List;
    expect(items, hasLength(1));
    final item = items.single as Map;
    expect(item['id'], escId);
    expect(item['runId'], runId);
    expect(item['escalationClass'], EscalationClass.other);
    expect(item['question'], 'Continue with the postgres migration?');
    expect(item['recommendation'], 'continue');
  });

  test('POST /room/inbox/<escId>/draft returns the lead draft and stores it', () async {
    fx.build([_answer('Take continue: the migration is rehearsed.')]);
    final escId = await _waitingEscalation(fx.home, runId);
    final res = await _call(fx.router.handler, 'POST', '/room/inbox/$escId/draft', body: <String, Object?>{});
    expect(res.statusCode, 200);
    final body = await _json(res);
    expect(body['escalationId'], escId);
    expect(body['draft'], 'Take continue: the migration is rehearsed.');
    expect(fx.provider.requests, hasLength(1));
    final record = await fx.store.escalationDecision(escId);
    expect(record, isNotNull);
    expect(record!.draftAnswer, 'Take continue: the migration is rehearsed.');
    expect(record.category, EscalationClass.other);
    expect(record.recommendation, 'continue');

    final unknown = await _call(fx.router.handler, 'POST', '/room/inbox/$runId.e9/draft', body: <String, Object?>{});
    expect(unknown.statusCode, 404);
    expect(fx.provider.requests, hasLength(1));
  });

  test('POST /room/inbox/<escId>/answer only proposes an answer action and never executes it', () async {
    fx.build(const []);
    final escId = await _waitingEscalation(fx.home, runId);
    final h = fx.router.handler;
    final res = await _call(h, 'POST', '/room/inbox/$escId/answer', body: {'option': 'continue', 'text': 'go on'});
    expect(res.statusCode, 200);
    final action = (await _json(res))['action'] as Map;
    expect(action['kind'], ActionKind.answer);
    expect(action['status'], ActionStatus.proposed);
    expect((action['params'] as Map)['escalationId'], escId);
    expect((action['params'] as Map)['option'], 'continue');
    expect(fx.shell.calls, isEmpty);
    final stored = await fx.store.listActions();
    expect(stored, hasLength(1));
    expect(stored.single.status, ActionStatus.proposed);
    final folder = await RunFolder.open(fx.home, runId);
    expect(EscalationStore(folder).readAnswer(escId), isNull);
    await _expectNotHandled(fx.store, escId);

    expect((await _call(h, 'POST', '/room/inbox/$escId/answer', body: <String, Object?>{})).statusCode, 400);
    expect((await _call(h, 'POST', '/room/inbox/$runId.e9/answer', body: {'text': 'x'})).statusCode, 404);
    expect(fx.shell.calls, isEmpty);
  });

  group('handled-on-exec', () {
    Future<({String escId, int actionId})> propose() async {
      final escId = await _waitingEscalation(fx.home, runId);
      final res = await _call(
        fx.router.handler,
        'POST',
        '/room/inbox/$escId/answer',
        body: {'option': 'continue', 'text': 'go on'},
      );
      expect(res.statusCode, 200);
      final action = (await _json(res))['action'] as Map;
      return (escId: escId, actionId: (action['id'] as num).toInt());
    }

    test('propose leaves no handled row and runs nothing', () async {
      fx.build(const []);
      final p = await propose();
      await _expectNotHandled(fx.store, p.escId);
      expect(fx.shell.calls, isEmpty);
      expect((await fx.store.action(p.actionId))!.status, ActionStatus.proposed);
    });

    test('reject leaves no handled row', () async {
      fx.build(const []);
      final p = await propose();
      final res = await _call(fx.router.handler, 'POST', '/room/actions/${p.actionId}/reject');
      expect(res.statusCode, 200);
      expect((await fx.store.action(p.actionId))!.status, ActionStatus.rejected);
      await _expectNotHandled(fx.store, p.escId);
      expect(fx.shell.calls, isEmpty);
    });

    test('approve with exit 0 records finalText and finalOption', () async {
      fx.build(const []);
      fx.shell.exitCode = 0;
      final p = await propose();
      final res = await _call(fx.router.handler, 'POST', '/room/actions/${p.actionId}/approve');
      expect(res.statusCode, 200);
      final action = (await fx.store.action(p.actionId))!;
      expect(action.status, ActionStatus.executed);
      expect(action.exitCode, 0);
      expect(fx.shell.calls, hasLength(1));
      final record = await fx.store.escalationDecision(p.escId);
      expect(record, isNotNull);
      expect(record!.finalText, 'go on');
      expect(record.finalOption, 'continue');
    });

    test('approve with a non-zero exit leaves no handled row', () async {
      fx.build(const []);
      fx.shell.exitCode = 1;
      final p = await propose();
      final res = await _call(fx.router.handler, 'POST', '/room/actions/${p.actionId}/approve');
      expect(res.statusCode, 200);
      final action = (await fx.store.action(p.actionId))!;
      expect(action.status, ActionStatus.executed);
      expect(action.exitCode, 1);
      await _expectNotHandled(fx.store, p.escId);
    });
  });

  test('POST /room/rooms creates a workspace room idempotently', () async {
    fx.build(const []);
    final h = fx.router.handler;
    final first = await _call(h, 'POST', '/room/rooms', body: {'name': 'alpha'});
    expect(first.statusCode, 200);
    final room1 = (await _json(first))['room'] as Map;
    expect(room1['id'], 'ws-alpha');
    expect(room1['kind'], RoomKind.workspace);
    expect(room1['workspace'], 'alpha');

    final second = await _call(h, 'POST', '/room/rooms', body: {'name': 'alpha'});
    expect(second.statusCode, 200);
    final room2 = (await _json(second))['room'] as Map;
    expect(room2['id'], room1['id']);
    expect(room2['created'], room1['created']);

    final general = await _call(h, 'POST', '/room/rooms', body: {'name': 'general'});
    expect(((await _json(general))['room'] as Map)['id'], kGeneralRoomId);
    expect((await _call(h, 'POST', '/room/rooms', body: <String, Object?>{})).statusCode, 400);

    final list = await _call(h, 'GET', '/room/rooms');
    expect(list.statusCode, 200);
    final ids = [for (final r in (await _json(list))['rooms'] as List) (r as Map)['id']];
    expect(ids, unorderedEquals([kGeneralRoomId, 'ws-alpha']));
  });

  test('GET /room/rooms/<roomId>/turns returns the newest turns oldest first', () async {
    fx.build(const []);
    for (final c in ['one', 'two', 'three']) {
      await fx.store.appendTurn(roomId: kGeneralRoomId, role: TurnRole.user, content: c);
    }
    final h = fx.router.handler;
    final res = await _call(h, 'GET', '/room/rooms/general/turns?limit=2');
    expect(res.statusCode, 200);
    final turns = (await _json(res))['turns'] as List;
    expect([for (final t in turns) (t as Map)['content']], ['two', 'three']);
    expect((turns.first as Map)['role'], TurnRole.user);
    expect((turns.first as Map)['state'], TurnState.ok);
    expect((turns.first as Map)['error'], '');
    expect((turns.first as Map)['toolTrace'], isEmpty);

    final all = await _call(h, 'GET', '/room/rooms/general/turns');
    expect((await _json(all))['turns'] as List, hasLength(3));
    expect((await _call(h, 'GET', '/room/rooms/ws-missing/turns')).statusCode, 404);
  });

  test('GET /room/turns/<turnId> returns the verbatim turn or 404', () async {
    fx.build(const []);
    final t = await fx.store.appendTurn(
      roomId: kGeneralRoomId,
      role: TurnRole.assistant,
      voice: 'lead',
      model: 'm',
      content: 'exact words',
    );
    final h = fx.router.handler;
    final res = await _call(h, 'GET', '/room/turns/${t.id}');
    expect(res.statusCode, 200);
    final turn = (await _json(res))['turn'] as Map;
    expect(turn['id'], t.id);
    expect(turn['content'], 'exact words');
    expect(turn['voice'], 'lead');
    expect(turn['toolTrace'], isEmpty);
    expect((await _call(h, 'GET', '/room/turns/9999')).statusCode, 404);
    expect((await _call(h, 'GET', '/room/turns/abc')).statusCode, 404);
  });
}
