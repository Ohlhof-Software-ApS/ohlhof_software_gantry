import 'package:ohlhof_software_gantry/src/room/context_assembler.dart';
import 'package:ohlhof_software_gantry/src/room/memory_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/room_models.dart';
import 'package:ohlhof_software_gantry/src/room/voice_config.dart';
import 'package:test/test.dart';

DateTime _identity(DateTime d) => d;

Future<List<Turn>> _turns(MemoryRoomStore store, String roomId, int n, {String Function(int i)? content}) async {
  final out = <Turn>[];
  for (var i = 0; i < n; i++) {
    out.add(
      await store.appendTurn(
        roomId: roomId,
        role: i.isEven ? TurnRole.user : TurnRole.assistant,
        voice: i.isEven ? '' : 'lead',
        content: content == null ? 'turn content $i' : content(i),
        created: DateTime.utc(2026, 10, 21, 14, 41 + i),
      ),
    );
  }
  return out;
}

TurnSummary _summary(String roomId, int turnId) => TurnSummary.fromJson(<String, dynamic>{
  'id': 0,
  'roomId': roomId,
  'turnId': turnId,
  'consensus': 'summary of turn $turnId',
  'status': 'open',
  'openPoints': <String>['check later'],
  'tags': <String>['postgres'],
});

const VoiceSpec _lead = VoiceSpec(id: 'lead', memory: VoiceMemoryPolicy.full);

void main() {
  late MemoryRoomStore store;
  late String roomId;
  late ContextAssembler assembler;

  setUp(() async {
    store = MemoryRoomStore();
    roomId = (await store.ensureRoom()).id;
    assembler = ContextAssembler(store, toServerTime: _identity);
  });

  test('below the budget every turn is verbatim, oldest first, and no summary is used', () async {
    final turns = await _turns(store, roomId, 15);
    for (final t in turns.take(5)) {
      await store.addSummary(_summary(roomId, t.id));
    }
    final ctx = await assembler.assemble(roomId: roomId, policy: _lead.memory, prompt: 'what next?');
    expect(ctx.verbatim.map((i) => i.label).toList(), [for (final t in turns) verbatimLabel(t.id)]);
    expect(ctx.memory, isEmpty);
    expect(ctx.summarisedTurnIds, isEmpty);
    expect(ctx.toContextSections().any((s) => s.contains('[condensed t')), isFalse);
  });

  test('above the budget the oldest turns are summarised first and the newest stay verbatim', () async {
    final turns = await _turns(store, roomId, 6, content: (i) => 'x' * 2000);
    for (final t in turns) {
      await store.addSummary(_summary(roomId, t.id));
    }
    final ctx = await assembler.assemble(
      roomId: roomId,
      policy: _lead.memory,
      prompt: 'status?',
      fullContextBudget: 1800,
    );
    final oldest = turns.take(3).toList();
    final newest = turns.skip(3).toList();
    expect(ctx.verbatim.map((i) => i.label).toList(), [for (final t in newest) verbatimLabel(t.id)]);
    expect(ctx.summarisedTurnIds, [for (final t in oldest) t.id]);
    expect(ctx.memory.map((i) => i.label).toList(), [for (final t in oldest) condensedLabel(t.id)]);
    for (var i = 0; i < oldest.length; i++) {
      expect(ctx.memory[i].kind, ContextKind.condensed);
      expect(ctx.memory[i].text, startsWith(turnPrefix(oldest[i], toServerTime: _identity)));
      expect(ctx.memory[i].text, contains('summary of turn ${oldest[i].id}'));
    }
    final sections = ctx.toContextSections();
    final firstMemory = sections.indexWhere((s) => s.startsWith('[condensed t'));
    final firstVerbatim = sections.indexWhere((s) => s.startsWith('[verbatim t'));
    expect(firstMemory, greaterThanOrEqualTo(0));
    expect(firstMemory, lessThan(firstVerbatim));
  });

  test('turns without a summary over the budget are named in an omitted note', () async {
    final turns = await _turns(store, roomId, 5, content: (i) => 'x' * 2000);
    final ctx = await assembler.assemble(
      roomId: roomId,
      policy: _lead.memory,
      prompt: 'status?',
      fullContextBudget: 1100,
    );
    expect(ctx.verbatim, hasLength(2));
    expect(ctx.memory.single.label, kOmittedLabel);
    expect(ctx.memory.single.text, contains('3 older turns not included'));
    expect(ctx.memory.single.text, contains('t${turns[0].id}-t${turns[2].id}'));
  });

  test('each assembled turn carries its id, server-time timestamp and author', () async {
    await _turns(store, roomId, 5);
    final ctx = await assembler.assemble(roomId: roomId, policy: _lead.memory, prompt: 'hi');
    expect(ctx.verbatim, hasLength(5));
    final pattern = RegExp(r'^\[t\d+ · 2026-10-21 14:4\d UTC · (Frank|Lead)\]\n');
    for (final item in ctx.verbatim) {
      expect(item.text, matches(pattern));
    }
    expect(ctx.verbatim.first.text, startsWith('[t1 · 2026-10-21 14:41 UTC · Frank]'));
    expect(ctx.verbatim[1].text, startsWith('[t2 · 2026-10-21 14:42 UTC · Lead]'));
  });

  test('formatServerTime pads and names the zone; turnPrefix and turnAuthor', () {
    expect(formatServerTime(DateTime.utc(2026, 1, 2, 3, 4), toServerTime: _identity), '2026-01-02 03:04 UTC');
    final instant = DateTime.utc(2026, 10, 21, 14, 41);
    expect(formatServerTime(instant), endsWith(instant.toLocal().timeZoneName.trim()));
    final turn = Turn(
      id: 12,
      roomId: 'general',
      role: TurnRole.assistant,
      voice: 'lead',
      content: 'x',
      created: instant,
    );
    expect(turnPrefix(turn, toServerTime: _identity), '[t12 · 2026-10-21 14:41 UTC · Lead]');
    Turn t(String role, String voice) =>
        Turn(id: 1, roomId: 'general', role: role, voice: voice, content: '', created: instant);
    expect(turnAuthor(t(TurnRole.user, '')), 'Frank');
    expect(turnAuthor(t(TurnRole.assistant, '')), 'Assistant');
    expect(turnAuthor(t(TurnRole.assistant, 'critic')), 'Critic');
    expect(turnAuthor(t(TurnRole.tool, '')), 'Tool');
    expect(turnAuthor(t(TurnRole.tool, 'lead')), 'Tool · Lead');
  });

  test('action state is read from the records at assembly time; a later rejection shows as rejected', () async {
    await _turns(store, roomId, 3);
    final saved = await store.saveAction(
      RoomAction(
        roomId: roomId,
        kind: ActionKind.writeFile,
        params: const {'path': '/abs/path', 'content': 'x'},
        proposedAt: DateTime.utc(2026, 10, 21, 14, 41, 30),
      ),
    );
    final first = await assembler.assemble(roomId: roomId, policy: _lead.memory, prompt: 'next');
    expect(first.actions.single.label, kActionStateLabel);
    expect(first.actions.single.kind, ContextKind.actionState);
    expect(first.actions.single.text, '#${saved.id} write_file /abs/path — proposed since 2026-10-21 14:41 UTC');

    await store.saveAction(
      saved.copyWith(status: ActionStatus.rejected, rejectedAt: DateTime.utc(2026, 10, 21, 14, 50)),
    );
    final second = await assembler.assemble(roomId: roomId, policy: _lead.memory, prompt: 'next');
    expect(second.actions.single.text, '#${saved.id} write_file /abs/path — rejected since 2026-10-21 14:50 UTC');
    expect(second.toContextSections().any((s) => s.contains('rejected since')), isTrue);
  });

  test('actionShortTarget names command and cwd and caps long targets', () {
    final cmd = RoomAction(
      roomId: 'general',
      kind: ActionKind.command,
      params: const {'command': 'dart   test', 'cwd': '/srv/x'},
      proposedAt: DateTime.utc(2026),
    );
    expect(actionShortTarget(cmd), 'dart test in /srv/x');
    final long = RoomAction(
      roomId: 'general',
      kind: ActionKind.writeFile,
      params: {'path': '/${'a' * 200}'},
      proposedAt: DateTime.utc(2026),
    );
    final target = actionShortTarget(long);
    expect(target.length, kActionTargetMaxChars);
    expect(target, endsWith('…'));
  });

  test('policy none gets only the last lead answer with its prefix', () async {
    final turns = await _turns(store, roomId, 5, content: (i) => 'earlier turn $i');
    final lead = turns[3];
    final ctx = await assembler.assemble(
      roomId: roomId,
      policy: VoiceMemoryPolicy.none,
      prompt: 'Critique',
      lastLeadAnswer: lead.content,
      lastLeadTurnId: lead.id,
    );
    final prefix = turnPrefix(lead, toServerTime: _identity);
    expect(ctx.verbatim, hasLength(1));
    expect(ctx.verbatim.single.label, kLastLeadAnswerLabel);
    expect(ctx.verbatim.single.text, lead.content);
    expect(ctx.verbatim.single.prefix, prefix);
    expect(ctx.verbatim.single.render(), '$prefix\n$kLastLeadAnswerLabel\n${lead.content}');
    final sections = ctx.toContextSections().join('\n');
    expect(sections, contains('$kLastLeadAnswerLabel\n${lead.content}'));
    expect(sections, isNot(contains('earlier turn 0')));
    expect(sections, isNot(contains('earlier turn 2')));
    expect(sections, isNot(contains('[verbatim t')));
    expect(ctx.memory, isEmpty);
  });

  test('section order: memory, verbatim, action state, docs', () async {
    final turns = await _turns(store, roomId, 6, content: (i) => 'x' * 2000);
    for (final t in turns) {
      await store.addSummary(_summary(roomId, t.id));
    }
    await store.saveAction(
      RoomAction(
        roomId: roomId,
        kind: ActionKind.command,
        params: const {'command': 'ls', 'cwd': '/tmp'},
        proposedAt: DateTime.utc(2026, 10, 21, 14, 45),
      ),
    );
    final ctx = await ContextAssembler(store, toServerTime: _identity, fullContextBudgetTokens: 1800).assemble(
      roomId: roomId,
      policy: _lead.memory,
      prompt: 'order',
      docs: ['doc text'],
      docLabels: ['[doc room/x.md]'],
    );
    final sections = ctx.toContextSections();
    final memory = sections.indexWhere((s) => s.startsWith('[condensed t'));
    final verbatim = sections.indexWhere((s) => s.startsWith('[verbatim t'));
    final actions = sections.indexWhere((s) => s.startsWith(kActionStateLabel));
    final doc = sections.indexWhere((s) => s.startsWith('[doc room/x.md]'));
    expect(memory, 0);
    expect(memory, lessThan(verbatim));
    expect(verbatim, lessThan(actions));
    expect(actions, lessThan(doc));
    expect(doc, sections.length - 1);
  });
}
