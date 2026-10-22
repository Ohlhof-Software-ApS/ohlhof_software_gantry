@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:ohlhof_software_ai_core/call.dart';
import 'package:ohlhof_software_gantry/src/config/run_config.dart' show RouteSpec;
import 'package:ohlhof_software_gantry/src/room/condenser.dart';
import 'package:ohlhof_software_gantry/src/room/context_assembler.dart';
import 'package:ohlhof_software_gantry/src/room/escalation_inbox.dart';
import 'package:ohlhof_software_gantry/src/room/memory_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/path_roots.dart';
import 'package:ohlhof_software_gantry/src/room/recall_tools.dart';
import 'package:ohlhof_software_gantry/src/room/room_actions.dart';
import 'package:ohlhof_software_gantry/src/room/room_debug_log.dart';
import 'package:ohlhof_software_gantry/src/room/room_models.dart';
import 'package:ohlhof_software_gantry/src/room/room_service.dart';
import 'package:ohlhof_software_gantry/src/room/room_tools.dart';
import 'package:ohlhof_software_gantry/src/room/voice_caller.dart';
import 'package:ohlhof_software_gantry/src/room/voice_config.dart';
import 'package:test/test.dart';

import 'support/fake_provider.dart';

VoiceInvoke _invoke(FakeProvider fake) => (part, input, sections) => fake
    .execute(StructuredRequest(part: part, input: input, model: 'fake', contextSections: sections))
    .then((r) => r.json);

Future<List<Turn>> _turns(MemoryRoomStore store, String roomId, int n, {String Function(int i)? content}) async {
  final out = <Turn>[];
  for (var i = 1; i <= n; i++) {
    out.add(
      await store.appendTurn(
        roomId: roomId,
        role: i.isOdd ? TurnRole.user : TurnRole.assistant,
        voice: i.isOdd ? '' : 'lead',
        content: content == null ? 'turn number $i' : content(i),
      ),
    );
  }
  return out;
}

TurnSummary _summary(String roomId, int turnId, String consensus, {DateTime? created}) => TurnSummary.fromJson(
  <String, dynamic>{
    'id': 0,
    'roomId': roomId,
    'turnId': turnId,
    'consensus': consensus,
    'decisions': 'none',
    'status': 'open',
    'openPoints': <String>['check later'],
    'tags': <String>['postgres'],
    if (created != null) 'created': created.toUtc().toIso8601String(),
  },
);

class _ThrowingStore extends MemoryRoomStore {
  @override
  Future<List<SearchHit>> search(
    String query, {
    String? roomId,
    Set<String> kinds = const {SearchKind.turn, SearchKind.summary, SearchKind.journal},
    int limit = 20,
  }) async => throw StateError('boom');
}

Map<String, dynamic> _reply(String answer, {List<Map<String, String>> proposals = const []}) => {
  'answer': answer,
  'toolRequests': <Object>[],
  'proposedActions': proposals,
};

RoomService _service(MemoryRoomStore store, String root, FakeProvider provider, List<String> logLines) {
  final cfg = '$root/config';
  final home = '$root/home';
  Directory(cfg).createSync(recursive: true);
  Directory(home).createSync(recursive: true);
  final voices = VoiceConfig.defaults(
    cfg,
    defaultRoute: const RouteSpec(role: 'default', providerId: 'fake', model: 'm'),
  );
  final roots = PathRoots([root]);
  return RoomService(
    store: store,
    voices: voices,
    caller: VoiceCaller(config: voices, providers: {'fake': provider}),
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
    debugLog: RoomDebugLog(sink: logLines.add),
  );
}

void main() {
  late MemoryRoomStore store;
  late String roomId;
  final temps = <Directory>[];

  setUp(() async {
    store = MemoryRoomStore();
    roomId = (await store.ensureRoom()).id;
  });

  tearDown(() {
    for (final d in temps) {
      if (d.existsSync()) d.deleteSync(recursive: true);
    }
    temps.clear();
  });

  String tempRoot() {
    final dir = Directory.systemTemp.createTempSync('gantry_room_service_');
    temps.add(dir);
    return dir.resolveSymbolicLinksSync();
  }

  test('full context below the budget: every turn is verbatim, oldest first, without FTS memory', () async {
    final turns = await _turns(store, roomId, 11);
    await store.addSummary(_summary(roomId, turns.first.id, 'postgres migration agreed'));
    final ctx = await ContextAssembler(
      store,
    ).assemble(roomId: roomId, policy: VoiceMemoryPolicy.full, prompt: 'postgres migration');
    final sections = ctx.toContextSections().join('\n');
    for (final t in turns) {
      expect(ctx.containsTurn(t.id), isTrue);
      expect(sections, contains('[verbatim t${t.id}]'));
    }
    expect(ctx.verbatim.first.label, verbatimLabel(turns.first.id));
    expect(ctx.memory, isEmpty);
    expect(sections, isNot(contains('[condensed t')));
  });

  test('condensation trigger fires only for turns that left the window', () async {
    await _turns(store, roomId, 10);
    final idle = FakeProvider('fake', const []);
    final none = await Condenser(store, _invoke(idle)).condenseAfterAnswer(roomId);
    expect(idle.requests, isEmpty);
    expect(none.condensedTurnIds, isEmpty);

    final more = await _turns(store, roomId, 2);
    final all = await store.listTurns(roomId);
    expect(more, hasLength(2));
    final first = all[0].id;
    final second = all[1].id;
    final fake = FakeProvider('fake', [
      {
        'summaries': [
          {'turnId': first, 'consensus': 'agreed A', 'decisions': 'd', 'status': 's', 'openPoints': ['x'], 'tags': ['a']},
          {'turnId': second, 'consensus': 'agreed B', 'decisions': 'd', 'status': 's', 'openPoints': <String>[], 'tags': <String>[]},
          {'turnId': 99999, 'consensus': 'ghost'},
        ],
      },
    ]);
    final condenser = Condenser(store, _invoke(fake));
    final result = await condenser.condenseAfterAnswer(roomId, now: DateTime.now().toUtc());
    expect(fake.requests, hasLength(1));
    expect(fake.requests.single.input, contains('[verbatim t$first]'));
    expect(result.condensedTurnIds, unorderedEquals([first, second]));
    expect(await store.summaryForTurn(first), isNotNull);
    expect(await store.summaryForTurn(second), isNotNull);
    expect(await store.summaryForTurn(all[2].id), isNull);
    expect(await store.summaryForTurn(99999), isNull);

    final again = await condenser.condenseAfterAnswer(roomId, now: DateTime.now().toUtc());
    expect(fake.requests, hasLength(1));
    expect(again.condensedTurnIds, isEmpty);
  });

  test('day roll-up writes a journal for a finished day', () async {
    final now = DateTime.now().toUtc();
    final clocked = MemoryRoomStore(clock: () => now);
    final room = (await clocked.ensureRoom()).id;
    final turns = await _turns(clocked, room, 3);
    final yesterday = now.subtract(const Duration(days: 1));
    for (final t in turns) {
      await clocked.addSummary(_summary(room, t.id, 'consensus of ${t.id}', created: yesterday));
    }
    final fake = FakeProvider('fake', [
      {'journal': 'yesterday we agreed on everything'},
    ]);
    final result = await Condenser(clocked, _invoke(fake)).condenseAfterAnswer(room, now: now);
    expect(fake.requests, hasLength(1));
    expect(fake.requests.single.part, isA<JournalPart>());
    expect(result.journalDays, [DateTime.utc(yesterday.year, yesterday.month, yesterday.day)]);
    final entry = await clocked.journalFor(room, dayKey(yesterday));
    expect(entry, isNotNull);
    expect(entry!.content, contains('agreed on everything'));
  });

  test('provenance labels: verbatim, condensed and journal items are labelled', () async {
    final turns = await _turns(store, roomId, 12);
    await store.addSummary(_summary(roomId, turns.first.id, 'postgres migration agreed'));
    await store.upsertJournal(roomId: roomId, day: '2026-10-19', content: 'postgres migration discussed');
    const prompt = 'How far is the postgres migration?';
    final full = await ContextAssembler(store).assemble(roomId: roomId, policy: VoiceMemoryPolicy.full, prompt: prompt);
    final summary = await ContextAssembler(
      store,
    ).assemble(roomId: roomId, policy: VoiceMemoryPolicy.summary, prompt: prompt);
    final sections = [...full.toContextSections(), ...summary.toContextSections()].join('\n');
    expect(sections, matches(RegExp(r'\[verbatim t\d+\]')));
    expect(sections, matches(RegExp(r'\[condensed t\d+\]')));
    expect(sections, matches(RegExp(r'\[journal \d{4}-\d{2}-\d{2}\]')));
    expect(sections, contains('[journal 2026-10-19]'));
    expect(sections, contains(condensedLabel(turns.first.id)));
  });

  test('a multi-word prompt sharing one term with a stored summary selects it via search', () async {
    final turns = await _turns(store, roomId, 3);
    await store.addSummary(_summary(roomId, turns.first.id, 'database choice postgres agreed'));
    final ctx = await ContextAssembler(store).assemble(
      roomId: roomId,
      policy: VoiceMemoryPolicy.summary,
      prompt: 'What is the status of the postgres migration rollout?',
    );
    expect(
      ctx.memory.any((i) => i.label == condensedLabel(turns.first.id) && i.kind == ContextKind.condensed),
      isTrue,
    );
    expect(ctx.memoryTokens, greaterThan(0));
  });

  test('a failing search yields an empty memory section and one logged warning', () async {
    final failing = _ThrowingStore();
    final room = (await failing.ensureRoom()).id;
    final turns = await _turns(failing, room, 3);
    await failing.addSummary(_summary(room, turns.first.id, 'database choice postgres agreed'));
    final logs = <String>[];
    final ctx = await ContextAssembler(failing, log: logs.add).assemble(
      roomId: room,
      policy: VoiceMemoryPolicy.summary,
      prompt: 'What is the status of the postgres migration rollout?',
    );
    expect(ctx.memory, isEmpty);
    expect(ctx.memoryTokens, 0);
    expect(logs, hasLength(1));
    expect(logs.single, contains('memory search failed'));
    expect(ctx.verbatim, isEmpty);
  });

  test('budget cap: selected memory never exceeds the token budget', () async {
    final turns = await _turns(store, roomId, 60);
    for (final t in turns.take(50)) {
      await store.addSummary(
        _summary(roomId, t.id, 'postgres migration item ${t.id} with some longer padding text to make it heavier'),
      );
    }
    final ctx = await ContextAssembler(
      store,
      budgetTokens: 200,
    ).assemble(roomId: roomId, policy: VoiceMemoryPolicy.summary, prompt: 'postgres migration status');
    expect(ctx.memory, isNotEmpty);
    expect(ctx.memory.length, lessThan(50));
    expect(ctx.memoryTokens, lessThanOrEqualTo(200));
    final sum = ctx.memory.fold<int>(0, (a, i) => a + estimateTokens(i.render()));
    expect(sum, lessThanOrEqualTo(200));
    expect(ctx.verbatim, isEmpty);
  });

  test('critic (policy none) gets only the prompt, the last lead answer and docs', () async {
    await _turns(store, roomId, 15, content: (i) => 'secret earlier turn $i');
    final ctx = await ContextAssembler(store).assemble(
      roomId: roomId,
      policy: VoiceMemoryPolicy.none,
      prompt: 'Critique the plan',
      docs: ['doc content here'],
      lastLeadAnswer: 'the last lead answer',
    );
    final sections = ctx.toContextSections().join('\n');
    expect(sections, isNot(contains('secret earlier turn')));
    expect(sections, contains('the last lead answer'));
    expect(sections, contains(kLastLeadAnswerLabel));
    expect(sections, contains('doc content here'));
    expect(sections, contains('[doc 1]'));
    expect(ctx.prompt, 'Critique the plan');
    expect(ctx.memory, isEmpty);
  });

  test('recall returns the verbatim turn; open is bounded and stays inside the roots', () async {
    final turns = await _turns(store, roomId, 2, content: (i) => 'exact content $i');
    final rootDir = Directory.systemTemp.createTempSync('gantry_room_memory_');
    final outsideDir = Directory.systemTemp.createTempSync('gantry_room_outside_');
    temps.addAll([rootDir, outsideDir]);
    final root = rootDir.resolveSymbolicLinksSync();
    final outside = outsideDir.resolveSymbolicLinksSync();
    File('$root/small.txt').writeAsStringSync('line one\nline two\nline three\n');
    File('$root/big.txt').writeAsStringSync(List.generate(500, (i) => 'x' * 100).join('\n'));
    File('$outside/secret.txt').writeAsStringSync('top secret');
    Link('$root/escape.txt').createSync('$outside/secret.txt');

    final tools = RecallTools(store, PathRoots([root]));
    final recalled = await tools.recall(turns.last.id);
    expect(recalled.ok, isTrue);
    expect(recalled.label, verbatimLabel(turns.last.id));
    expect(recalled.text, contains('exact content 2'));
    final unknown = await tools.recall(424242);
    expect(unknown.ok, isFalse);
    expect(unknown.error, isNotEmpty);

    final small = await tools.open('$root/small.txt:2-3');
    expect(small.ok, isTrue, reason: small.error);
    expect(small.text, 'line two\nline three');
    expect(small.label, endsWith(':2]'));

    final big = await tools.open('$root/big.txt:1');
    expect(big.ok, isTrue, reason: big.error);
    expect(big.text, contains(kRoomTruncationMarker));
    expect(big.text.length, lessThanOrEqualTo(kToolOutputCap));

    final denied = await tools.open('$outside/secret.txt');
    expect(denied.ok, isFalse);
    expect(denied.text, isEmpty);
    final escaped = await tools.open('$root/escape.txt');
    expect(escaped.ok, isFalse);
    expect(escaped.text, isNot(contains('top secret')));
    final missing = await tools.open('$root/missing.txt');
    expect(missing.ok, isFalse);
  });

  test('lead system prompt instructs condensed/journal phrasing and fetching', () {
    final lower = kLeadMemoryInstructions.toLowerCase();
    expect(lower, contains('condensed'));
    expect(lower, contains('journal'));
    expect(lower, contains('recall('));
    expect(lower, contains('open('));
    expect(leadSystemPrompt('Base prompt.'), startsWith('Base prompt.'));
    expect(leadSystemPrompt('Base prompt.'), contains(kLeadMemoryInstructions));
    expect(buildFtsQuery('The Postgres migration and the postgres plan'), 'postgres migration plan');
    expect(buildFtsQuery('a an the'), isEmpty);
  });

  test('lead system prompt states that run ids and run-folder timestamps are UTC, once', () {
    final prompt = leadSystemPrompt('Base prompt.');
    expect(prompt, contains(kRunFolderUtcNote));
    expect(prompt.indexOf(kRunFolderUtcNote), greaterThan(prompt.indexOf(kLeadMemoryInstructions)));
    expect(leadSystemPrompt(prompt), prompt);
  });

  test('(a) a failed user turn is not in the assembled verbatim context', () async {
    final turns = await _turns(store, roomId, 5, content: (i) => 'content of turn $i');
    final failed = turns[2];
    await store.updateTurnState(failed.id, state: TurnState.failed, error: 'provider down');
    final ctx = await ContextAssembler(store).assemble(roomId: roomId, policy: VoiceMemoryPolicy.full, prompt: 'hello');
    final sections = ctx.toContextSections().join('\n');
    expect(ctx.containsTurn(failed.id), isFalse);
    expect(sections, isNot(contains(verbatimLabel(failed.id))));
    expect(sections, isNot(contains('content of turn 3')));
    for (final t in turns.where((t) => t.id != failed.id)) {
      expect(ctx.containsTurn(t.id), isTrue, reason: 'turn ${t.id}');
    }
  });

  test('(b) a failed user turn is never condensed and does not count toward the window', () async {
    final turns = await _turns(store, roomId, 5, content: (i) => 'content of turn $i');
    final failed = turns[1];
    await store.updateTurnState(failed.id, state: TurnState.failed, error: 'boom');
    final fake = FakeProvider('fake', [
      {
        'summaries': [
          {'turnId': turns[0].id, 'consensus': 'a'},
          {'turnId': failed.id, 'consensus': 'should not be stored'},
          {'turnId': turns[2].id, 'consensus': 'c'},
        ],
      },
    ]);
    final result = await Condenser(store, _invoke(fake), windowTurns: 2).condenseAfterAnswer(roomId);
    expect(fake.requests, hasLength(1));
    final input = fake.requests.single.input;
    expect(input, isNot(contains(verbatimLabel(failed.id))));
    expect(input, isNot(contains('content of turn 2')));
    expect(input, contains(verbatimLabel(turns[0].id)));
    expect(input, contains(verbatimLabel(turns[2].id)));
    expect(result.condensedTurnIds, unorderedEquals([turns[0].id, turns[2].id]));
    expect(await store.summaryForTurn(failed.id), isNull);
  });

  test('(c) RoomDebugLog keeps only the newest lines and writes each line to the sink once', () {
    final sink = <String>[];
    final log = RoomDebugLog(capacity: 3, sink: sink.add);
    for (var i = 1; i <= 5; i++) {
      log.add('line $i');
    }
    expect(sink, hasLength(5));
    expect(log.capacity, 3);
    expect(log.length, 3);
    final lines = log.lines();
    expect(lines, hasLength(3));
    expect(lines.first, endsWith('line 3'));
    expect(lines.last, endsWith('line 5'));
    expect(log.lines(limit: 1).single, endsWith('line 5'));
    expect(
      voiceCallLogLine(voice: 'lead', route: 'p:m', inputTokens: 123, outputTokens: 45, costUsd: 0.0123, ms: 900),
      'voice=lead route=p:m in=123 out=45 cost=\$0.0123 ms=900 error=-',
    );
    expect(voiceCallLogLine(voice: 'lead', route: 'p:m', error: 'a\nb'), contains('cost=unknown'));
    expect(voiceCallLogLine(voice: 'lead', route: 'p:m', error: 'a\nb'), endsWith('error=a b'));
    expect(requestLogLine('GET', '/room/rooms', 200, 12), 'http GET /room/rooms 200 12ms');
  });

  test('(d) serverClockSection names date, time and the UTC offset of a fixed instant', () {
    final instant = DateTime.utc(2026, 5, 4, 12, 3, 22);
    final section = serverClockSection(instant);
    final local = instant.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    expect(section, contains('${local.year}-${two(local.month)}-${two(local.day)}'));
    expect(section, contains('${two(local.hour)}:${two(local.minute)}:${two(local.second)}'));
    expect(section, contains('2026-05-04T12:03:22Z'));
    expect(section, matches(RegExp(r'UTC[+-]\d{2}:\d{2}')));
  });

  test('a validate proposal without runFile is refused, the refusal reaches the voice, the corrected one is proposed', () async {
    final logLines = <String>[];
    final provider = FakeProvider('fake', [
      _reply('', proposals: [{'kind': 'validate'}]),
      _reply('', proposals: [{'kind': 'validate', 'runFile': 'workspaces/ws/runs/x.run.yaml'}]),
      _reply('validate is proposed'),
    ]);
    final svc = _service(store, tempRoot(), provider, logLines);
    final events = await svc.postTurn(roomId: roomId, prompt: 'validate the run').toList();
    expect(events.last.name, 'done');
    expect(events.map((e) => e.name), isNot(contains('error')));
    expect(provider.requests, hasLength(3));
    expect(provider.requests[1].input, contains('refused (validate)'));
    expect(provider.requests[1].input, contains('runFile'));
    expect(provider.requests[2].input, contains('proposed action #'));
    expect(provider.requests.first.contextSections.any((s) => s.contains('Current server time')), isTrue);

    final actions = await store.listActions();
    expect(actions, hasLength(1));
    expect(actions.single.status, ActionStatus.proposed);
    expect(actions.single.params['runFile'], 'workspaces/ws/runs/x.run.yaml');

    final answer = events.firstWhere((e) => e.name == 'answer');
    expect(answer.data['proposedActionIds'], [actions.single.id]);
    final content = '${answer.data['content']}';
    expect(content, startsWith('validate is proposed'));
    final summaryLine = content.split('\n').last;
    expect(summaryLine, startsWith('[server] actions: '));
    expect(summaryLine, contains('validate: refused ('));
    expect(summaryLine, contains('#${actions.single.id} validate'));
    expect(summaryLine, contains(': proposed ('));

    final trace = await svc.toolTrace(answer.data['turnId'] as int);
    expect(trace, hasLength(2));
    expect(trace.every((r) => r.tool == 'propose'), isTrue);
    expect(trace.first.arguments, contains('validate'));
    expect(trace.last.content, contains('proposed action #'));
    expect(logLines.where((l) => l.contains('voice=lead')), hasLength(3));
  });

  test('a failed voice call marks the user turn failed and retry reuses it', () async {
    final logLines = <String>[];
    final provider = FakeProvider('fake', [StateError('provider down'), _reply('ok now')]);
    final svc = _service(store, tempRoot(), provider, logLines);
    final events = await svc.postTurn(roomId: roomId, prompt: 'hello').toList();
    expect(events.last.name, 'done');
    final error = events.firstWhere((e) => e.name == 'error');
    expect(error.data['retryable'], isTrue);
    final userId = error.data['turnId'] as int;
    expect('${error.data['message']}', contains('/room/turns/$userId/retry'));
    final stored = (await store.turn(userId))!;
    expect(stored.state, TurnState.failed);
    expect(stored.error, contains('provider down'));
    expect(await store.listTurns(roomId), hasLength(1));
    expect(logLines.any((l) => l.contains('voice=lead') && l.contains('provider down')), isTrue);

    final retried = await (await svc.retryTurn(userId)).toList();
    expect(retried.map((e) => e.name), contains('answer'));
    expect(retried.last.name, 'done');
    final turns = await store.listTurns(roomId);
    expect(turns, hasLength(2));
    expect(turns.first.id, userId);
    expect(turns.first.state, TurnState.ok);
    expect(turns.first.error, '');
    expect(turns.last.content, 'ok now');

    await expectLater(svc.retryTurn(userId), throwsStateError);
    await expectLater(svc.retryTurn(424242), throwsArgumentError);
  });

  test('artefact and journal reads validate their input', () async {
    final svc = _service(store, tempRoot(), FakeProvider('fake', const []), <String>[]);
    await expectLater(svc.artefact('  '), throwsArgumentError);
    await expectLater(svc.journal(roomId, '2026-13-01'), throwsArgumentError);
    await expectLater(svc.journal(roomId, 'yesterday'), throwsArgumentError);
    await expectLater(svc.journal('ws-missing', '2026-10-19'), throwsArgumentError);
    expect(await svc.journal(roomId, '2026-10-19'), isNull);
    await store.upsertJournal(roomId: roomId, day: '2026-10-19', content: 'the day');
    expect((await svc.journal(roomId, '2026-10-19'))!.content, 'the day');
  });
}
