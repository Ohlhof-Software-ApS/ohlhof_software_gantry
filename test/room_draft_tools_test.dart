import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:ohlhof_software_gantry/src/room/context_assembler.dart';
import 'package:ohlhof_software_gantry/src/room/escalation_inbox.dart';
import 'package:ohlhof_software_gantry/src/room/memory_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/path_roots.dart';
import 'package:ohlhof_software_gantry/src/room/recall_tools.dart';
import 'package:ohlhof_software_gantry/src/room/room_actions.dart';
import 'package:ohlhof_software_gantry/src/room/room_debug_log.dart';
import 'package:ohlhof_software_gantry/src/room/room_models.dart';
import 'package:ohlhof_software_gantry/src/room/room_rules.dart';
import 'package:ohlhof_software_gantry/src/room/room_service.dart';
import 'package:ohlhof_software_gantry/src/room/room_tools.dart';
import 'package:ohlhof_software_gantry/src/room/run_readers.dart';
import 'package:ohlhof_software_gantry/src/room/voice_caller.dart';
import 'package:ohlhof_software_gantry/src/room/voice_config.dart';
import 'package:test/test.dart';

import 'support/fake_provider.dart';

class _Fx {
  _Fx(this.store, this.provider, this.service, this.log, this.runId, this.escId);

  final MemoryRoomStore store;
  final FakeProvider provider;
  final RoomService service;
  final RoomDebugLog log;
  final String runId;
  final String escId;
}

// Builds the service; [responses] gets the run id and escalation id so queued answers can reference them
// (FakeProvider copies its queue at construction, so the responses must exist before it is created).
Future<_Fx> _setup(Directory tmp, List<Object> Function(String runId, String escId) responses) async {
  final root = tmp.resolveSymbolicLinksSync();
  final home = '$root/home';
  final cfg = '$root/config';
  Directory(home).createSync(recursive: true);
  Directory(cfg).createSync(recursive: true);

  final folder = await RunFolder.create(home: home, workspace: 'ws', run: 'r');
  final escalation = EscalationStore(folder).write(
    const Escalation(
      escalationClass: EscalationClass.costFuse,
      question: 'The cost fuse tripped. Continue?',
      options: [
        EscalationOption(id: 'continue', label: 'Continue'),
        EscalationOption(id: 'stop', label: 'Stop'),
      ],
      recommendation: 'continue',
    ),
  );
  final state = RunState.fresh(runId: folder.runId, estimateUsd: 5)
    ..status = RunStatus.waitingHuman
    ..spentUsd = 12.34
    ..waitingEscalationId = escalation.id;
  folder.writeState(state);

  final store = MemoryRoomStore();
  await store.ensureRoom();
  final provider = FakeProvider('fake', responses(folder.runId, escalation.id));
  final voices = VoiceConfig.defaults(
    cfg,
    defaultRoute: const RouteSpec(role: 'room', providerId: 'fake', model: 'fake-model'),
  );
  final roots = PathRoots([root]);
  final caller = VoiceCaller(config: voices, providers: {'fake': provider}, roots: roots);
  final log = RoomDebugLog(sink: (_) {});
  final service = RoomService(
    store: store,
    voices: voices,
    caller: caller,
    assembler: ContextAssembler(store),
    recallTools: RecallTools(store, roots),
    tools: RoomTools(roots: roots, runs: RunReaders(home: home)),
    inbox: EscalationInbox(home: home, store: store),
    actions: RoomActions(
      store: store,
      home: home,
      configRoot: cfg,
      environment: const {'PATH': '/usr/bin:/bin'},
    ),
    debugLog: log,
    rules: const RoomRules.none(),
  );
  return _Fx(store, provider, service, log, folder.runId, escalation.id);
}

void main() {
  late Directory tmp;

  setUp(() => tmp = Directory.systemTemp.createTempSync('gantry_draft_tools_'));
  tearDown(() => tmp.deleteSync(recursive: true));

  test('the draft loop runs run_status, feeds its result back and drops proposals', () async {
    final fx = await _setup(tmp, (runId, escId) => [
      {
        'answer': '',
        'answerText': '',
        'option': '',
        'reasoning': '',
        'toolRequests': [
          {'tool': 'run_status', 'arg': runId},
        ],
        'proposedActions': <Object?>[],
      },
      {
        'answer': 'continue - spent 12.34 USD so far',
        'answerText': 'continue - spent 12.34 USD so far',
        'option': 'continue',
        'reasoning': 'The live status shows 12.34 USD spent.',
        'proposedActions': [
          {'kind': 'answer', 'escalationId': escId, 'text': 'continue'},
        ],
      },
    ]);

    final draft = await fx.service.draftEscalationParts(fx.escId);

    expect(fx.provider.requests, hasLength(2));
    expect(fx.provider.requests.first.part.properties.map((p) => p.name), contains('toolRequests'));
    final second = fx.provider.requests[1].input;
    expect(second, contains('## Tool results'));
    expect(second, contains('run_status'));
    expect(second, contains(fx.runId));
    expect(second, contains('12.34'));
    expect(fx.provider.requests.first.input, isNot(contains('12.34')));

    expect(draft, isNotNull);
    expect(draft!.answerText, 'continue - spent 12.34 USD so far');
    expect(draft.option, 'continue');

    expect(await fx.store.listCallRecords(roomId: kGeneralRoomId), hasLength(2));
    expect(fx.log.lines().any((l) => l.contains('run_status') && l.contains(fx.escId)), isTrue);
    expect(await fx.store.listActions(), isEmpty);
  });

  test('a draft without tool requests makes exactly one call', () async {
    final fx = await _setup(tmp, (runId, escId) => [
      {'answer': 'X', 'answerText': 'X', 'option': 'stop', 'reasoning': '', 'proposedActions': <Object?>[]},
    ]);
    final draft = await fx.service.draftEscalationParts(fx.escId);
    expect(fx.provider.requests, hasLength(1));
    expect(draft!.answerText, 'X');
    expect(draft.option, 'stop');
    expect(await fx.store.listCallRecords(roomId: kGeneralRoomId), hasLength(1));
    expect(await fx.store.listActions(), isEmpty);
  });
}
