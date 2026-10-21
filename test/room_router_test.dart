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
import 'package:ohlhof_software_gantry/src/room/room_models.dart';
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
  late FakeProvider provider;
  late RoomActions actions;
  late RoomService service;
  late RoomRouter router;

  String get home => '$root/home';

  String get cfg => '$root/config';

  void build(List<Object> responses) {
    Directory(cfg).createSync(recursive: true);
    provider = FakeProvider('fake', responses);
    final voices = VoiceConfig.defaults(
      cfg,
      defaultRoute: const RouteSpec(role: 'default', providerId: 'fake', model: 'm'),
    );
    final roots = PathRoots([root]);
    actions = RoomActions(
      store: store,
      home: home,
      configRoot: cfg,
      gantryBin: '/opt/gantry/bin/gantry',
      shell: shell,
      environment: const {'PATH': '/usr/bin:/bin'},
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
    );
    router = RoomRouter(auth: ServerAuth(_token), queue: RunQueue(home: home), service: service);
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

Map<String, dynamic> _answer(String text, {List<Map<String, String>> tools = const []}) => {
  'answer': text,
  'toolRequests': tools,
  'proposedActions': <Object>[],
};

Future<Map<String, dynamic>> _json(Response res) async =>
    jsonDecode(await res.readAsString()) as Map<String, dynamic>;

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

  test('lead context carries FTS-selected condensed and journal items matching the prompt', () async {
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
      body: {'prompt': 'what about the postgres migration plan'},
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
    expect(sections.where((s) => s.startsWith('[verbatim')).toList(), ['${verbatimLabel(lead.id)}\nlead proposes a plan']);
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
    expect((await _call(h, 'GET', '/room/turns/9999')).statusCode, 404);
    expect((await _call(h, 'GET', '/room/turns/abc')).statusCode, 404);
  });
}
