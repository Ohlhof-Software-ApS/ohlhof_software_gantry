@TestOn('mac-os || linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:ohlhof_software_ai_core/usage.dart' show PriceTable, TokenPrice;
import 'package:ohlhof_software_ai_core/workspace.dart' show CancelSignal, ShellResult, ShellRunner;
import 'package:ohlhof_software_gantry/src/config/run_config.dart' show RouteSpec;
import 'package:ohlhof_software_gantry/src/room/context_assembler.dart';
import 'package:ohlhof_software_gantry/src/room/escalation_inbox.dart';
import 'package:ohlhof_software_gantry/src/room/memory_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/path_roots.dart';
import 'package:ohlhof_software_gantry/src/room/recall_tools.dart';
import 'package:ohlhof_software_gantry/src/room/room_actions.dart';
import 'package:ohlhof_software_gantry/src/room/room_debug_log.dart';
import 'package:ohlhof_software_gantry/src/room/room_models.dart';
import 'package:ohlhof_software_gantry/src/room/room_redactor.dart';
import 'package:ohlhof_software_gantry/src/room/room_service.dart';
import 'package:ohlhof_software_gantry/src/room/room_tools.dart';
import 'package:ohlhof_software_gantry/src/room/voice_caller.dart';
import 'package:ohlhof_software_gantry/src/room/voice_config.dart';
import 'package:test/test.dart';

import 'support/fake_provider.dart';

class _FakeShell extends ShellRunner {
  _FakeShell(this.output);

  final String output;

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
    return ShellResult(exitCode: 0, output: output, timedOut: false, cancelled: false, durationMs: 1);
  }
}

Map<String, dynamic> _reply(String answer) => {
  'answer': answer,
  'toolRequests': <Object>[],
  'proposedActions': <Object>[],
};

RoomService _service(
  MemoryRoomStore store,
  String root, {
  required String providerId,
  required FakeProvider provider,
  String model = 'm',
  List<String>? logLines,
  PriceTable? prices,
  Map<String, String> env = const {'PATH': '/usr/bin:/bin'},
  ShellRunner shell = const ShellRunner(),
  RoomRedactor? redactor,
}) {
  final cfg = '$root/config';
  final home = '$root/home';
  Directory(cfg).createSync(recursive: true);
  Directory(home).createSync(recursive: true);
  final voices = VoiceConfig.defaults(
    cfg,
    defaultRoute: RouteSpec(role: 'default', providerId: providerId, model: model),
  );
  final roots = PathRoots([root]);
  return RoomService(
    store: store,
    voices: voices,
    caller: VoiceCaller(config: voices, providers: {providerId: provider}),
    assembler: ContextAssembler(store),
    recallTools: RecallTools(store, roots),
    tools: RoomTools(roots: roots),
    inbox: EscalationInbox(home: home, store: store),
    actions: RoomActions(
      store: store,
      home: home,
      configRoot: cfg,
      gantryBin: '/opt/gantry/bin/gantry',
      shell: shell,
      environment: env,
      readRoots: roots,
    ),
    debugLog: RoomDebugLog(sink: (logLines ?? <String>[]).add),
    prices: prices,
    redactor: redactor,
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
    final dir = Directory.systemTemp.createTempSync('gantry_room_features_');
    temps.add(dir);
    return dir.resolveSymbolicLinksSync();
  }

  final png = base64Encode([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4]);

  test('an image turn sends images on a claude route and a note on a gemini route', () async {
    final attachment = TurnAttachment(mimeType: 'image/png', sizeBytes: 12, base64Data: png);
    final claude = FakeProvider('claude', [_reply('I see it')]);
    final svc = _service(store, tempRoot(), providerId: 'claude', provider: claude);
    final events = await svc.postTurn(roomId: roomId, prompt: 'look at this', attachments: [attachment]).toList();
    expect(events.map((e) => e.name), isNot(contains('error')));
    expect(claude.requests.last.images, hasLength(1));
    expect(claude.requests.last.images.single.mimeType, 'image/png');
    expect(claude.requests.last.input, isNot(contains('images attached but cannot be read')));
    final user = (await store.listTurns(roomId)).first;
    expect(user.attachments, hasLength(1));

    final gemini = FakeProvider('gemini', [_reply('cannot see it')]);
    final svc2 = _service(store, tempRoot(), providerId: 'gemini', provider: gemini);
    final events2 = await svc2.postTurn(roomId: roomId, prompt: 'look again', attachments: [attachment]).toList();
    expect(events2.map((e) => e.name), isNot(contains('error')));
    expect(gemini.requests.last.images, isEmpty);
    expect(gemini.requests.last.input, contains('images attached but cannot be read'));
  });

  test('invalid attachments are refused before streaming', () {
    final svc = _service(store, tempRoot(), providerId: 'claude', provider: FakeProvider('claude', const []));
    final ok = TurnAttachment(mimeType: 'image/png', sizeBytes: 12, base64Data: png);
    expect(() => svc.postTurn(roomId: roomId, prompt: 'x', attachments: List.filled(7, ok)), throwsArgumentError);
    expect(
      () => svc.postTurn(
        roomId: roomId,
        prompt: 'x',
        attachments: [TurnAttachment(mimeType: 'image/gif', sizeBytes: 12, base64Data: png)],
      ),
      throwsArgumentError,
    );
    expect(
      () => svc.postTurn(
        roomId: roomId,
        prompt: 'x',
        attachments: [TurnAttachment(mimeType: 'image/png', sizeBytes: kRoomMaxImageBytes + 1, base64Data: png)],
      ),
      throwsArgumentError,
    );
  });

  test('an approved command returns its redacted tail to the proposing voice once', () async {
    final root = tempRoot();
    const secret = 'supersecretvalue1';
    final shell = _FakeShell('token=$secret');
    final provider = FakeProvider('fake', [_reply('noted'), _reply('again')]);
    final env = {'PATH': '/usr/bin:/bin', 'HOME': '$root/home', 'FOO_TOKEN': secret};
    final svc = _service(
      store,
      root,
      providerId: 'fake',
      provider: provider,
      env: env,
      shell: shell,
      redactor: RoomRedactor.fromEnvironment(env),
    );
    final a = await svc.actions.propose(
      kind: ActionKind.command,
      params: {'command': r'echo $FOO_TOKEN', 'cwd': root},
      proposedBy: 'lead',
      roomId: roomId,
    );
    final done = await svc.approveAction('${a.id}');
    expect(done.status, ActionStatus.executed);
    expect(shell.calls, hasLength(1));

    final events = await svc.postTurn(roomId: roomId, prompt: 'what happened?').toList();
    expect(events.map((e) => e.name), isNot(contains('error')));
    final input = provider.requests.last.input;
    expect(input, contains('tool result (command #${a.id}, exit 0)'));
    expect(input, contains('[redacted]'));
    expect(input, isNot(contains(secret)));

    final toolTurns = (await store.listTurns(roomId)).where((t) => t.role == TurnRole.tool).toList();
    expect(toolTurns, hasLength(1));
    expect(toolTurns.single.voice, 'lead');
    expect(toolTurns.single.content, isNot(contains(secret)));

    await svc.postTurn(roomId: roomId, prompt: 'and now?').toList();
    expect(provider.requests.last.input, isNot(contains('tool result (command')));
    for (final r in provider.requests) {
      expect(r.contextSections.join('\n'), isNot(contains(secret)));
    }
  });

  test('the debug-log cost uses the injected price table', () async {
    final logLines = <String>[];
    final provider = FakeProvider('fake', [_reply('cheap')]);
    final svc = _service(
      store,
      tempRoot(),
      providerId: 'fake',
      provider: provider,
      model: 'fake-model',
      logLines: logLines,
      prices: PriceTable({'fake-model': const TokenPrice(1000, 1000)}),
    );
    await svc.postTurn(roomId: roomId, prompt: 'hello').toList();
    final lines = logLines.where((l) => l.contains('voice=lead')).toList();
    expect(lines, hasLength(1));
    expect(lines.single, contains(r'cost=$1.1000'));
    expect(lines.single, isNot(contains('cost=unknown')));
  });
}
