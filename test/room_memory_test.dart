@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:ohlhof_software_ai_core/call.dart';
import 'package:ohlhof_software_gantry/src/room/condenser.dart';
import 'package:ohlhof_software_gantry/src/room/context_assembler.dart';
import 'package:ohlhof_software_gantry/src/room/memory_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/path_roots.dart';
import 'package:ohlhof_software_gantry/src/room/recall_tools.dart';
import 'package:ohlhof_software_gantry/src/room/room_models.dart';
import 'package:ohlhof_software_gantry/src/room/room_tools.dart';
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

  test('window boundary: the last 10 turns are verbatim, turn 11 back is not', () async {
    final turns = await _turns(store, roomId, 11);
    final ctx = await ContextAssembler(store).assemble(roomId: roomId, policy: VoiceMemoryPolicy.full, prompt: 'hello');
    final sections = ctx.toContextSections().join('\n');
    for (final t in turns.skip(1)) {
      expect(ctx.containsTurn(t.id), isTrue);
      expect(sections, contains('[verbatim t${t.id}]'));
    }
    expect(ctx.containsTurn(turns.first.id), isFalse);
    expect(sections, isNot(contains('[verbatim t${turns.first.id}]')));
    expect(ctx.verbatim.first.label, verbatimLabel(turns[1].id));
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
    final ctx = await ContextAssembler(
      store,
    ).assemble(roomId: roomId, policy: VoiceMemoryPolicy.full, prompt: 'How far is the postgres migration?');
    final sections = ctx.toContextSections().join('\n');
    expect(sections, matches(RegExp(r'\[verbatim t\d+\]')));
    expect(sections, matches(RegExp(r'\[condensed t\d+\]')));
    expect(sections, matches(RegExp(r'\[journal \d{4}-\d{2}-\d{2}\]')));
    expect(sections, contains('[journal 2026-10-19]'));
    expect(sections, contains(condensedLabel(turns.first.id)));
  });

  test('a multi-word prompt sharing one term with a stored summary selects it via search', () async {
    final turns = await _turns(store, roomId, 3);
    await store.addSummary(_summary(roomId, turns.first.id, 'database choice postgres agreed'));
    final ctx = await ContextAssembler(store, windowTurns: 1).assemble(
      roomId: roomId,
      policy: VoiceMemoryPolicy.full,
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
    final ctx = await ContextAssembler(failing, windowTurns: 1, log: logs.add).assemble(
      roomId: room,
      policy: VoiceMemoryPolicy.full,
      prompt: 'What is the status of the postgres migration rollout?',
    );
    expect(ctx.memory, isEmpty);
    expect(ctx.memoryTokens, 0);
    expect(logs, hasLength(1));
    expect(logs.single, contains('memory search failed'));
    expect(ctx.verbatim, hasLength(1));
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
}
