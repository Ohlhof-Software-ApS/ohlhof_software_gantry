import 'dart:convert';
import 'dart:io';

import 'package:ohlhof_software_gantry/src/config/run_config.dart';
import 'package:ohlhof_software_gantry/src/engine/escalation.dart';
import 'package:ohlhof_software_gantry/src/engine/run_state.dart';
import 'package:ohlhof_software_gantry/src/events/run_folder.dart';
import 'package:ohlhof_software_gantry/src/room/context_assembler.dart';
import 'package:ohlhof_software_gantry/src/room/escalation_inbox.dart';
import 'package:ohlhof_software_gantry/src/room/memory_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/path_roots.dart';
import 'package:ohlhof_software_gantry/src/room/recall_tools.dart';
import 'package:ohlhof_software_gantry/src/room/room_actions.dart';
import 'package:ohlhof_software_gantry/src/room/room_manual_tasks.dart';
import 'package:ohlhof_software_gantry/src/room/room_models.dart';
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

const _token = 'draft-split-test-token-0123456789abcdef';

class _Fx {
  _Fx(this.root, this.store, this.provider, this.service, this.router, this.escId);

  final String root;
  final MemoryRoomStore store;
  final FakeProvider provider;
  final RoomService service;
  final RoomRouter router;
  final String escId;
}

Future<_Fx> _setup(Directory tmp, List<Object> responses) async {
  final root = tmp.resolveSymbolicLinksSync();
  final home = '$root/home';
  final cfg = '$root/config';
  Directory(home).createSync(recursive: true);
  Directory(cfg).createSync(recursive: true);

  final folder = await RunFolder.create(home: home, workspace: 'ws', run: 'r');
  final escalation = EscalationStore(folder).write(
    const Escalation(
      escalationClass: EscalationClass.other,
      question: 'Continue with the run?',
      options: [
        EscalationOption(id: 'continue', label: 'Continue'),
        EscalationOption(id: 'stop', label: 'Stop'),
      ],
      recommendation: 'continue',
    ),
  );
  final state = RunState.fresh(runId: folder.runId)
    ..status = RunStatus.waitingHuman
    ..waitingEscalationId = escalation.id;
  folder.writeState(state);

  final store = MemoryRoomStore();
  await store.ensureRoom();
  final provider = FakeProvider('fake', responses);
  final voices = VoiceConfig.defaults(
    cfg,
    defaultRoute: const RouteSpec(role: 'room', providerId: 'fake', model: 'fake-model'),
  );
  final roots = PathRoots([root]);
  final caller = VoiceCaller(config: voices, providers: {'fake': provider}, roots: roots);
  final service = RoomService(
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
      environment: const {'PATH': '/usr/bin:/bin'},
    ),
    rules: const RoomRules.none(),
  );
  final router = RoomRouter(auth: ServerAuth(_token), queue: RunQueue(home: home), service: service);
  return _Fx(root, store, provider, service, router, escalation.id);
}

void main() {
  late Directory tmp;

  setUp(() => tmp = Directory.systemTemp.createTempSync('gantry_draft_split_'));
  tearDown(() => tmp.deleteSync(recursive: true));

  test('EscalationDraft.fromModel prefers answerText, falls back to answer and filters options', () {
    final a = EscalationDraft.fromModel({'answer': 'OLD', 'answerText': ' NEW ', 'option': 'stop', 'reasoning': ' why '});
    expect(a.answerText, 'NEW');
    expect(a.option, 'stop');
    expect(a.reasoning, 'why');

    final b = EscalationDraft.fromModel({'answer': ' fallback ', 'answerText': '  '});
    expect(b.answerText, 'fallback');
    expect(b.reasoning, '');

    final c = EscalationDraft.fromModel({'answerText': 'x', 'option': 'bogus'}, optionIds: ['continue', 'stop']);
    expect(c.option, isNull);

    final d = EscalationDraft.fromModel({'answerText': 'x', 'option': ''});
    expect(d.option, isNull);

    final e = EscalationDraft.fromModel({'answerText': 42, 'answer': 7, 'option': 3});
    expect(e.answerText, '');
    expect(e.option, isNull);
    expect(e.toJson(), {'answerText': '', 'option': null, 'reasoning': ''});
  });

  test('the draft route stores answerText and reasoning separately and returns all parts', () async {
    final fx = await _setup(tmp, [
      {
        'answer': 'ANS',
        'answerText': 'ANS',
        'option': 'continue',
        'reasoning': '## Why\nbecause',
        'proposedActions': <Object?>[],
      },
    ]);
    final res = await fx.router.handler(
      Request(
        'POST',
        Uri.parse('http://localhost/room/inbox/${fx.escId}/draft'),
        headers: {'authorization': 'Bearer $_token', 'content-type': 'application/json'},
        body: jsonEncode(<String, Object?>{}),
      ),
    );
    expect(res.statusCode, 200);
    final json = jsonDecode(await res.readAsString()) as Map<String, dynamic>;
    expect(json['escalationId'], fx.escId);
    expect(json['answerText'], 'ANS');
    expect(json['draft'], 'ANS');
    expect(json['option'], 'continue');
    expect('${json['reasoning']}', contains('because'));

    final decision = await fx.store.escalationDecision(fx.escId);
    expect(decision, isNotNull);
    expect(decision!.draftAnswer, 'ANS');
    expect(decision.draftAnswer, isNot(contains('because')));

    final turns = await fx.store.listTurns(kGeneralRoomId);
    expect(
      turns.any((t) => t.role == TurnRole.assistant && t.voice == 'lead' && t.content.contains('because')),
      isTrue,
    );

    final request = fx.provider.requests.single;
    expect(request.part.properties.map((p) => p.name), containsAll(['answerText', 'option', 'reasoning']));
    expect(request.input, contains('answerText'));
  });

  test('an empty reasoning appends no turn and an empty option stays null', () async {
    final fx = await _setup(tmp, [
      {'answer': 'X', 'answerText': 'X', 'option': '', 'reasoning': '', 'proposedActions': <Object?>[]},
    ]);
    final d = await fx.service.draftEscalationParts(fx.escId);
    expect(d, isNotNull);
    expect(d!.answerText, 'X');
    expect(d.option, isNull);
    expect(await fx.store.listTurns(kGeneralRoomId), isEmpty);
    expect((await fx.store.escalationDecision(fx.escId))!.draftAnswer, 'X');
    expect(await fx.service.draftEscalationParts('nope.e1'), isNull);
  });

  test('the draft request carries the open manual tasks block when tasks are open', () async {
    final fx = await _setup(tmp, [
      {'answer': 'X', 'answerText': 'X', 'option': '', 'reasoning': '', 'proposedActions': <Object?>[]},
    ]);
    final at = DateTime.utc(2026, 1, 2);
    await fx.store.upsertManualTask(
      RoomManualTask(runId: 'run-7', text: 'Set ROOM_DB_URL on the Hetzner server', created: at, updated: at),
    );
    await fx.service.draftEscalationParts(fx.escId);
    final sections = fx.provider.requests.single.contextSections.join('\n');
    expect(sections, contains(kRoomManualTasksHeading));
    expect(sections, contains(kRoomManualTasksInstruction));
    expect(sections, contains('Set ROOM_DB_URL on the Hetzner server'));
  });

  test('the draft request has no manual tasks block when no task is open', () async {
    final fx = await _setup(tmp, [
      {'answer': 'X', 'answerText': 'X', 'option': '', 'reasoning': '', 'proposedActions': <Object?>[]},
    ]);
    await fx.service.draftEscalationParts(fx.escId);
    final sections = fx.provider.requests.single.contextSections.join('\n');
    expect(sections, isNot(contains(kRoomManualTasksHeading)));
  });
}
