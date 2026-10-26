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

  String output = 'ok';

  int exitCode = 0;

  final List<List<String>> calls = [];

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
    return ShellResult(exitCode: exitCode, output: output, timedOut: false, cancelled: false, durationMs: 1);
  }
}

const _runId = '2025-01-01_1200_ws_r1';

final RegExp _marker = RegExp(r'\[\.\.\. \d+ characters removed \.\.\.\]');

void main() {
  late Directory tmp;
  late String root;
  late String home;
  late String cfg;
  late String repo;
  late MemoryRoomStore store;
  late _Shell shell;
  late FakeProvider provider;
  late RoomActions actions;
  late RoomService service;

  Future<void> build({
    List<Object> responses = const [],
    int storedChars = 100000,
    int? actionChars,
    int? toolChars,
    int toolsMax = 1000000,
  }) async {
    store = MemoryRoomStore();
    shell = _Shell();
    provider = FakeProvider('fake', responses);
    final voices = VoiceConfig.defaults(
      cfg,
      defaultRoute: const RouteSpec(role: 'room', providerId: 'fake', model: 'fake-model'),
    );
    final roots = PathRoots([root]);
    actions = RoomActions(
      store: store,
      home: home,
      configRoot: cfg,
      gantryBin: '/opt/gantry/bin/gantry',
      shell: shell,
      environment: {'PATH': '/usr/bin:/bin', 'HOME': home},
      repoResolver: (runId, project) => repo,
      actionOutputChars: storedChars,
    );
    service = RoomService(
      store: store,
      voices: voices,
      caller: VoiceCaller(config: voices, providers: {'fake': provider}, roots: roots),
      assembler: ContextAssembler(store),
      recallTools: RecallTools(store, roots),
      tools: RoomTools(roots: roots, maxChars: toolsMax),
      inbox: EscalationInbox(home: home, store: store),
      actions: actions,
      debugLog: RoomDebugLog(sink: (_) {}),
      actionOutputChars: actionChars,
      toolResultChars: toolChars,
    );
    await store.ensureRoom();
  }

  Future<Turn> toolTurn() async {
    final turns = await store.listTurns(kGeneralRoomId);
    final tools = [for (final t in turns) if (t.role == TurnRole.tool) t];
    expect(tools, hasLength(1));
    return tools.single;
  }

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_room_action_results_');
    root = tmp.resolveSymbolicLinksSync();
    home = '$root/home';
    cfg = '$root/config';
    repo = '$root/repo';
    Directory(home).createSync(recursive: true);
    Directory('$cfg/tmp').createSync(recursive: true);
    Directory(repo).createSync(recursive: true);
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  group('a tool turn per kind', () {
    test('answer', () async {
      await build();
      shell.output = 'answered it';
      final a = await actions.propose(kind: ActionKind.answer, params: {'escalationId': '$_runId.e1', 'option': 'proceed'});
      await service.approveAction('${a.id}');
      final t = await toolTurn();
      expect(t.content, contains('tool result (answer #${a.id}, executed, exit 0):'));
      expect(t.content, contains('answered it'));
      expect(t.voice, 'lead');
    });

    test('validate', () async {
      await build();
      shell
        ..output = 'boom'
        ..exitCode = 3;
      final a = await actions.propose(kind: ActionKind.validate, params: const {'runFile': 'workspaces/ws/runs/r.run.yaml'});
      await service.approveAction('${a.id}');
      final t = await toolTurn();
      expect(t.content, contains('tool result (validate #${a.id}, executed, exit 3):'));
      expect(t.content, contains('boom'));
    });

    test('run', () async {
      await build();
      shell.output = 'run started';
      final a = await actions.propose(kind: ActionKind.run, params: const {'runFile': 'workspaces/ws/runs/r.run.yaml'});
      await service.approveAction('${a.id}');
      final t = await toolTurn();
      expect(t.content, contains('tool result (run #${a.id}, executed, exit 0):'));
      expect(t.content, contains('run started'));
    });

    test('cancel', () async {
      await build();
      shell.output = 'cancel requested';
      final a = await actions.propose(kind: ActionKind.cancel, params: const {'runId': _runId});
      await service.approveAction('${a.id}');
      final t = await toolTurn();
      expect(t.content, contains('tool result (cancel #${a.id}, executed, exit 0):'));
      expect(t.content, contains('cancel requested'));
    });

    test('merge', () async {
      await build();
      shell.output = ' M dirty.dart';
      final a = await actions.propose(kind: ActionKind.merge, params: const {'runId': _runId});
      await service.approveAction('${a.id}');
      final t = await toolTurn();
      expect(t.content, contains('tool result (merge #${a.id}, executed, exit 1):'));
      expect(t.content, contains('refused: working tree'));
    });

    test('write_file', () async {
      await build();
      final a = await actions.propose(
        kind: ActionKind.writeFile,
        params: {'path': '$cfg/tmp/a.txt', 'content': 'hello\n'},
      );
      await service.approveAction('${a.id}');
      final t = await toolTurn();
      expect(t.content, contains('tool result (write_file #${a.id}, executed,'));
      expect(t.content, contains('wrote '));
    });

    test('command', () async {
      await build();
      shell.output = 'hi there';
      final a = await actions.propose(kind: ActionKind.command, params: {'command': 'echo hi', 'cwd': root});
      await service.approveAction('${a.id}');
      final t = await toolTurn();
      expect(t.content, contains('tool result (command #${a.id}, exit 0):'));
      expect(t.content, contains('hi there'));
    });
  });

  test('the next voice call sees the approved action result', () async {
    await build(responses: [<String, Object?>{'answer': 'noted'}]);
    shell.output = 'validation ok';
    final a = await actions.propose(kind: ActionKind.validate, params: const {'runFile': 'workspaces/ws/runs/r.run.yaml'});
    await service.approveAction('${a.id}');
    await service.postTurn(roomId: kGeneralRoomId, prompt: 'what happened?').toList();
    final input = provider.requests.last.input;
    expect(input, contains('Tool results of approved actions'));
    expect(input, contains('tool result (validate #${a.id}, executed, exit 0):'));
    expect(input, contains('validation ok'));
  });

  group('caps', () {
    String bodyOf(Turn t) => t.content.substring(t.content.indexOf('\n') + 1);

    test('the default keeps 30000 characters uncut', () async {
      await build();
      shell.output = 'H${'x' * 29998}T';
      final a = await actions.propose(kind: ActionKind.validate, params: const {'runFile': 'r.run.yaml'});
      await service.approveAction('${a.id}');
      final t = await toolTurn();
      expect(bodyOf(t), shell.output);
      expect(_marker.hasMatch(t.content), isFalse);
    });

    test('the default cuts 50000 characters to head plus tail with the removed count', () async {
      await build();
      shell.output = 'HEAD${'x' * 49992}TAIL';
      final a = await actions.propose(kind: ActionKind.validate, params: const {'runFile': 'r.run.yaml'});
      await service.approveAction('${a.id}');
      final t = await toolTurn();
      final body = bodyOf(t);
      expect(_marker.hasMatch(body), isTrue);
      expect(body, startsWith('HEAD'));
      expect(body, endsWith('TAIL'));
      expect(body.length, lessThanOrEqualTo(kDefaultActionOutputChars));
    });

    test('a configured actionOutputChars cuts at that value', () async {
      await build(actionChars: 1000);
      shell.output = 'HEAD${'x' * 4992}TAIL';
      final a = await actions.propose(kind: ActionKind.validate, params: const {'runFile': 'r.run.yaml'});
      await service.approveAction('${a.id}');
      final body = bodyOf(await toolTurn());
      expect(_marker.hasMatch(body), isTrue);
      expect(body, startsWith('HEAD'));
      expect(body, endsWith('TAIL'));
      expect(body.length, lessThanOrEqualTo(1000));
    });

    test('a read-tool result over toolResultChars reaches the voice as head plus tail', () async {
      final sb = StringBuffer('FIRSTLINE\n');
      for (var i = 0; i < 1000; i++) {
        sb.writeln('y' * 50);
      }
      sb.writeln('LASTLINE');
      File('$root/big.txt').writeAsStringSync(sb.toString());
      await build(
        toolChars: 2000,
        responses: [
          <String, Object?>{
            'answer': '',
            'toolRequests': [
              {'tool': 'read', 'arg': '$root/big.txt'},
            ],
          },
          <String, Object?>{'answer': 'done'},
        ],
      );
      await service.postTurn(roomId: kGeneralRoomId, prompt: 'read it').toList();
      expect(provider.requests, hasLength(2));
      final input = provider.requests.last.input;
      expect(input, contains('FIRSTLINE'));
      expect(input, contains('LASTLINE'));
      expect(_marker.hasMatch(input), isTrue);
      expect(input.length, lessThan(30000));
    });
  });
}
