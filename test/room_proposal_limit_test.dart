@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:ohlhof_software_ai_core/workspace.dart';
import 'package:ohlhof_software_gantry/src/config/run_config.dart';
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

class _Shell extends ShellRunner {
  _Shell() : super();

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
  }) async =>
      const ShellResult(exitCode: 0, output: 'ok', timedOut: false, cancelled: false, durationMs: 1);
}

void main() {
  late Directory tmp;
  late String root;
  late String home;
  late String cfg;
  late MemoryRoomStore store;
  late FakeProvider provider;
  late RoomService service;

  Future<void> build(List<Map<String, Object?>> proposals, {int? maxProposals}) async {
    store = MemoryRoomStore();
    provider = FakeProvider('fake', [
      <String, Object?>{'answer': 'proposing', 'proposedActions': proposals},
      <String, Object?>{'answer': 'done'},
    ]);
    final voices = VoiceConfig.defaults(
      cfg,
      defaultRoute: const RouteSpec(role: 'room', providerId: 'fake', model: 'fake-model'),
    );
    final roots = PathRoots([root]);
    service = RoomService(
      store: store,
      voices: voices,
      caller: VoiceCaller(config: voices, providers: {'fake': provider}, roots: roots),
      assembler: ContextAssembler(store),
      recallTools: RecallTools(store, roots),
      tools: RoomTools(roots: roots),
      inbox: EscalationInbox(home: home, store: store),
      actions: RoomActions(
        store: store,
        home: home,
        configRoot: cfg,
        gantryBin: '/opt/gantry/bin/gantry',
        shell: _Shell(),
        environment: {'PATH': '/usr/bin:/bin', 'HOME': home},
      ),
      debugLog: RoomDebugLog(sink: (_) {}),
      maxProposalsPerKind: maxProposals,
    );
    await store.ensureRoom();
  }

  Map<String, Object?> command(String line) => {'kind': 'command', 'command': line, 'cwd': root};

  Future<List<RoomAction>> proposed(String kind) async => [
    for (final a in await store.listActions(status: ActionStatus.proposed))
      if (a.kind == kind) a,
  ];

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_room_proposal_limit_');
    root = tmp.resolveSymbolicLinksSync();
    home = '$root/home';
    cfg = '$root/config';
    Directory(home).createSync(recursive: true);
    Directory(cfg).createSync(recursive: true);
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  test('an answer with five command proposals gets all five proposed', () async {
    await build([for (var i = 1; i <= 5; i++) command('echo $i')]);
    await service.postTurn(roomId: kGeneralRoomId, prompt: 'run five checks').toList();
    expect(await proposed(ActionKind.command), hasLength(5));
    expect(provider.requests.last.input, isNot(contains('refused (command)')));
  });

  test('a configured maxProposalsPerKind refuses the proposal above the limit', () async {
    await build([command('echo 1'), command('echo 2'), command('echo 3')], maxProposals: 2);
    await service.postTurn(roomId: kGeneralRoomId, prompt: 'run three checks').toList();
    expect(await proposed(ActionKind.command), hasLength(2));
    expect(
      provider.requests.last.input,
      contains('refused (command): at most 2 proposals of kind command per answer'),
    );
  });

  test('the correction limit counts only refused proposals of a kind', () async {
    await build([
      {'kind': 'write_file', 'path': 'notes/a.md', 'content': 'x'},
      {'kind': 'write_file', 'path': 'notes/b.md', 'content': 'x'},
      {'kind': 'write_file', 'path': 'notes/c.md', 'content': 'x'},
      command('echo a'),
      command('echo b'),
      command('echo c'),
    ]);
    await service.postTurn(roomId: kGeneralRoomId, prompt: 'write notes').toList();
    final input = provider.requests.last.input;
    expect('refused (write_file):'.allMatches(input).length, 3);
    expect('refused (write_file): no further correction allowed in this turn'.allMatches(input).length, 1);
    expect(await proposed(ActionKind.writeFile), isEmpty);
    expect(await proposed(ActionKind.command), hasLength(3));
  });
}
