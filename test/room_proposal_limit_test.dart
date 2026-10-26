import 'dart:io';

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

void main() {
  late Directory tmp;
  late String root;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_proposal_limit_');
    root = tmp.resolveSymbolicLinksSync();
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  Future<({List<RoomTurnEvent> events, List<RoomAction> actions})> runTurn(
    List<Map<String, String>> proposals, {
    String roomYaml = '',
  }) async {
    Directory('$root/room').createSync(recursive: true);
    File('$root/room/voices.yaml').writeAsStringSync('defaultRoute: claude:claude-test\n');
    if (roomYaml.isNotEmpty) File('$root/room/room.yaml').writeAsStringSync(roomYaml);
    final store = MemoryRoomStore();
    await store.ensureRoom();
    final voices = VoiceConfig.load(root);
    final provider = FakeProvider('claude', [
      {'answer': '', 'toolRequests': <Object>[], 'proposedActions': proposals},
      {'answer': 'done', 'toolRequests': <Object>[], 'proposedActions': <Object>[]},
    ]);
    final roots = PathRoots([root]);
    final home = '$root/home';
    final service = RoomService(
      store: store,
      voices: voices,
      caller: VoiceCaller(config: voices, providers: {'claude': provider}),
      assembler: ContextAssembler(store),
      recallTools: RecallTools(store, roots),
      tools: RoomTools(roots: roots),
      inbox: EscalationInbox(home: home, store: store),
      actions: RoomActions(
        store: store,
        home: home,
        configRoot: root,
        gantryBin: 'gantry',
        environment: const {'PATH': '/usr/bin:/bin'},
        readRoots: roots,
      ),
      debugLog: RoomDebugLog(sink: (_) {}),
    );
    final events = await service.postTurn(roomId: kGeneralRoomId, prompt: 'go').toList();
    return (events: events, actions: await store.listActions());
  }

  List<String> warnings(List<RoomTurnEvent> events) => [
    for (final e in events)
      if (e.name == 'warning') '${e.data['message']}',
  ];

  test('an answer with five command proposals gets all five proposed', () async {
    final r = await runTurn([
      for (var i = 1; i <= 5; i++) {'kind': 'command', 'command': 'echo $i', 'cwd': root},
    ]);
    expect(r.actions, hasLength(5));
    expect(r.actions.every((a) => a.status == ActionStatus.proposed), isTrue);
    expect(r.actions.every((a) => a.kind == ActionKind.command), isTrue);
    expect(warnings(r.events).where((w) => w.contains('refused')), isEmpty);
  });

  test('two refused commands never block a new valid command of the same kind', () async {
    final r = await runTurn([
      {'kind': 'command', 'command': 'echo a', 'cwd': 'relative/a'},
      {'kind': 'command', 'command': 'echo b', 'cwd': 'relative/b'},
      {'kind': 'command', 'command': 'echo c', 'cwd': root},
      {'kind': 'command', 'command': 'echo d', 'cwd': root},
    ]);
    expect(r.actions, hasLength(2));
    expect(r.actions.map((a) => a.params['command']).toSet(), {'echo c', 'echo d'});
    final refused = warnings(r.events).where((w) => w.contains('refused')).toList();
    expect(refused, hasLength(2));
    expect(refused.any((w) => w.contains('no further correction allowed')), isFalse);
  });

  test('re-proposing a refused command beyond the correction limit is still refused', () async {
    final r = await runTurn([
      {'kind': 'command', 'command': 'echo a', 'cwd': 'relative/a'},
      {'kind': 'command', 'command': 'echo a', 'cwd': 'relative/b'},
      {'kind': 'command', 'command': 'echo a', 'cwd': root},
    ]);
    expect(r.actions, isEmpty);
    final refused = warnings(r.events).where((w) => w.contains('refused')).toList();
    expect(refused, hasLength(3));
    expect(refused.first, isNot(contains('no further correction allowed')));
    expect(refused[1], contains('no further correction allowed'));
    expect(refused.last, contains('repeats a refused command proposal'));
  });

  test('maxProposalsPerKind from room.yaml caps new proposals of one kind', () async {
    final r = await runTurn([
      for (var i = 1; i <= 4; i++) {'kind': 'command', 'command': 'echo $i', 'cwd': root},
    ], roomYaml: 'maxProposalsPerKind: 3\n');
    expect(r.actions, hasLength(3));
    expect(warnings(r.events).any((w) => w.contains('at most 3 proposals of kind command')), isTrue);
  });
}
