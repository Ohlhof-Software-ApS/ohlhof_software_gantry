import 'dart:convert';
import 'dart:io';

import 'package:ohlhof_software_gantry/src/engine/run_state.dart';
import 'package:ohlhof_software_gantry/src/room/context_assembler.dart';
import 'package:ohlhof_software_gantry/src/room/escalation_inbox.dart';
import 'package:ohlhof_software_gantry/src/room/memory_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/path_roots.dart';
import 'package:ohlhof_software_gantry/src/room/recall_tools.dart';
import 'package:ohlhof_software_gantry/src/room/room_actions.dart';
import 'package:ohlhof_software_gantry/src/room/room_debug_log.dart';
import 'package:ohlhof_software_gantry/src/room/room_models.dart';
import 'package:ohlhof_software_gantry/src/room/room_router.dart';
import 'package:ohlhof_software_gantry/src/room/room_service.dart';
import 'package:ohlhof_software_gantry/src/room/room_tools.dart';
import 'package:ohlhof_software_gantry/src/room/voice_caller.dart';
import 'package:ohlhof_software_gantry/src/room/voice_config.dart';
import 'package:ohlhof_software_gantry/src/server/auth.dart';
import 'package:ohlhof_software_gantry/src/server/run_queue.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

const String _token = 'route-test-token-0123456789abcdefghij';

const Map<String, String> _env = {'PATH': '/usr/bin:/bin', 'FAKE_API_KEY': 'fake-key-value-for-tests'};

void main() {
  late Directory root;
  late String home;
  late String cfg;
  late MemoryRoomStore store;
  late RunQueue queue;
  late RoomActions actions;
  late RoomRouter router;
  late String roomId;

  void write(String rel, String content) {
    final f = File('$cfg/$rel');
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(content);
  }

  setUp(() async {
    root = Directory.systemTemp.createTempSync('room_run_queue_route_');
    home = '${root.path}/home';
    cfg = '${root.path}/cfg';
    Directory(home).createSync(recursive: true);
    final repo = '${root.path}/repo_app';
    Directory(repo).createSync(recursive: true);
    try {
      Process.runSync('git', ['init', '-q', repo]);
    } catch (_) {
      // A plain directory is enough when git is unavailable.
    }
    write('machine/machine.yaml', '''
gantry: 0
name: test-machine
home: "$home"
providers:
  fake:
    kind: anthropic
    keyEnv: FAKE_API_KEY
toolchains:
  dart: dart
''');
    write('workspaces/ws/workspace.yaml', '''
gantry: 0
workspace: ws
projects:
  - name: app
    repo: "$repo"
    stack: dart
    scopes:
      write: [lib, test]
''');
    write('workspaces/ws/runs/smoke.run.yaml', '''
gantry: 0
run: smoke
workspace: ws
intent: Queue test run.
routing:
  default: "fake:claude-test"
steps:
  - report
''');
    write('workspaces/ws/runs/broken.run.yaml', '''
gantry: 0
name: broken
''');

    store = MemoryRoomStore();
    roomId = (await store.ensureRoom()).id;
    queue = RunQueue(home: home, environment: _env);
    actions = RoomActions(
      store: store,
      home: home,
      configRoot: cfg,
      machineFile: '$cfg/machine/machine.yaml',
      environment: _env,
      queue: queue,
    );
    final roots = PathRoots([root.path]);
    final voices = VoiceConfig.load(cfg);
    final service = RoomService(
      store: store,
      voices: voices,
      caller: VoiceCaller(config: voices, providers: const {}),
      assembler: ContextAssembler(store),
      recallTools: RecallTools(store, roots),
      tools: RoomTools(roots: roots),
      actions: actions,
      inbox: EscalationInbox(home: home, store: store),
      debugLog: RoomDebugLog(sink: (_) {}),
    );
    router = RoomRouter(auth: ServerAuth(_token), queue: queue, service: service);
  });

  tearDown(() {
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  Future<Response> approve(int id) {
    return Future.value(router.handler(Request(
      'POST',
      Uri.parse('http://localhost/room/actions/$id/approve'),
      headers: {'authorization': 'Bearer $_token', 'content-type': 'application/json'},
      body: '{}',
    )));
  }

  List<Directory> runFolders() {
    final dir = Directory('$home/runs');
    if (!dir.existsSync()) return const [];
    return dir.listSync().whereType<Directory>().toList();
  }

  test('approving a run action through the route queues exactly one run and feeds back its id', () async {
    final proposed = await actions.propose(
      roomId: roomId,
      kind: ActionKind.run,
      params: {'runFile': 'workspaces/ws/runs/smoke.run.yaml'},
      proposedBy: 'lead',
    );

    final watch = Stopwatch()..start();
    final res = await approve(proposed.id);
    watch.stop();
    final body = await res.readAsString();
    expect(res.statusCode, 200, reason: body);
    expect(watch.elapsed, lessThan(const Duration(seconds: 30)));
    expect(jsonDecode(body), isA<Map<String, dynamic>>());

    final stored = await store.action(proposed.id);
    expect(stored, isNotNull);
    expect(stored!.status, ActionStatus.executed, reason: 'error: ${stored.error}\noutput: ${stored.outputTail}');

    final folders = runFolders();
    expect(folders, hasLength(1));
    final runId = folders.single.path.split('/').last;
    expect(queue.readState(runId)?.status, RunStatus.queued);
    expect(queue.queued(), [runId]);
    expect(stored.outputTail, contains(runId));

    final turns = await store.listTurns(roomId);
    final toolTurns = turns.where((t) => t.role == TurnRole.tool).toList();
    expect(toolTurns, isNotEmpty);
    final content = toolTurns.last.content;
    expect(content, contains('#${proposed.id}'));
    expect(content, contains('run'));
    expect(content, contains(runId));
  });

  test('a run file with validation errors yields a failed action listing the issues', () async {
    final proposed = await actions.propose(
      roomId: roomId,
      kind: ActionKind.run,
      params: {'runFile': 'workspaces/ws/runs/broken.run.yaml'},
      proposedBy: 'lead',
    );

    final res = await approve(proposed.id);
    expect(res.statusCode, lessThan(500), reason: await res.readAsString());

    expect(runFolders(), isEmpty);

    final stored = await store.action(proposed.id);
    expect(stored, isNotNull);
    expect(stored!.status, ActionStatus.failed);
    final text = '${stored.outputTail}\n${stored.error}';
    expect(text, contains('[error]'));

    final turns = await store.listTurns(roomId);
    final toolTurns = turns.where((t) => t.role == TurnRole.tool).toList();
    expect(toolTurns, isNotEmpty);
    expect(toolTurns.last.content, contains('#${proposed.id}'));
  });
}
