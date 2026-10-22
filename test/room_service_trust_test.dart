@TestOn('mac-os || linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:ohlhof_software_ai_core/failures.dart' show AiApiException;
import 'package:ohlhof_software_ai_core/usage.dart' show CallUsage, PriceTable, TokenPrice;
import 'package:ohlhof_software_gantry/src/config/run_config.dart' show RouteSpec;
import 'package:ohlhof_software_gantry/src/room/context_assembler.dart';
import 'package:ohlhof_software_gantry/src/room/escalation_inbox.dart';
import 'package:ohlhof_software_gantry/src/room/memory_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/path_roots.dart';
import 'package:ohlhof_software_gantry/src/room/recall_tools.dart';
import 'package:ohlhof_software_gantry/src/room/room_actions.dart';
import 'package:ohlhof_software_gantry/src/room/room_debug_log.dart';
import 'package:ohlhof_software_gantry/src/room/room_redactor.dart';
import 'package:ohlhof_software_gantry/src/room/room_service.dart';
import 'package:ohlhof_software_gantry/src/room/room_tools.dart';
import 'package:ohlhof_software_gantry/src/room/voice_caller.dart';
import 'package:ohlhof_software_gantry/src/room/voice_config.dart';
import 'package:test/test.dart';

import 'support/fake_provider.dart';

final DateTime _fixedNow = DateTime.utc(2026, 10, 21, 12, 41);

final PriceTable _prices = PriceTable({'m': const TokenPrice(1000, 1000)});

Map<String, dynamic> _reply(
  String answer, {
  List<Map<String, String>> proposals = const [],
  List<Map<String, String>> tools = const [],
}) => {'answer': answer, 'toolRequests': tools, 'proposedActions': proposals};

int _answerId(List<RoomTurnEvent> events) => events.firstWhere((e) => e.name == 'answer').data['turnId'] as int;

RoomService _service(
  MemoryRoomStore store,
  String root,
  FakeProvider provider, {
  List<String>? logLines,
  RoomRedactor? redactor,
  Map<String, String> env = const {'PATH': '/usr/bin:/bin'},
  VoiceConfig? voices,
}) {
  final cfg = '$root/config';
  final home = '$root/home';
  Directory(cfg).createSync(recursive: true);
  Directory(home).createSync(recursive: true);
  final v =
      voices ??
      VoiceConfig.defaults(cfg, defaultRoute: const RouteSpec(role: 'default', providerId: 'fake', model: 'm'));
  final roots = PathRoots([root]);
  return RoomService(
    store: store,
    voices: v,
    caller: VoiceCaller(config: v, providers: {'fake': provider}),
    assembler: ContextAssembler(store),
    recallTools: RecallTools(store, roots),
    tools: RoomTools(roots: roots),
    inbox: EscalationInbox(home: home, store: store),
    actions: RoomActions(
      store: store,
      home: home,
      configRoot: cfg,
      gantryBin: '/opt/gantry/bin/gantry',
      environment: env,
      readRoots: roots,
      redactor: redactor,
      now: () => _fixedNow,
    ),
    now: () => _fixedNow,
    debugLog: RoomDebugLog(sink: (logLines ?? <String>[]).add),
    prices: _prices,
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
    final dir = Directory.systemTemp.createTempSync('gantry_room_trust_');
    temps.add(dir);
    return dir.resolveSymbolicLinksSync();
  }

  test('an action rejected after its turn shows as rejected in the next call; the answer ends with one summary line', () async {
    final root = tempRoot();
    final provider = FakeProvider('fake', [
      _reply('', proposals: [{'kind': 'write_file', 'path': '$root/config/tmp/a.md', 'content': 'hello\n'}]),
      _reply('I proposed the file'),
      _reply('noted'),
    ]);
    final svc = _service(store, root, provider);
    final events = await svc.postTurn(roomId: roomId, prompt: 'write a.md').toList();
    expect(events.map((e) => e.name), isNot(contains('error')));
    final userId = events.first.data['turnId'] as int;
    final actions = await store.listActions(roomId: roomId);
    expect(actions, hasLength(1));
    final id = actions.single.id;

    final content = (await store.turn(_answerId(events)))!.content;
    final lines = content.split('\n');
    expect(lines.where((l) => l.startsWith('[server] actions:')), hasLength(1));
    expect(lines.last, startsWith(kRoomActionSummaryPrefix));
    expect(lines.last, contains('#$id write_file'));
    expect(lines.last, contains(': proposed ('));

    await svc.rejectAction('$id');
    final second = await svc.postTurn(roomId: roomId, prompt: 'and now?').toList();
    expect(second.map((e) => e.name), isNot(contains('error')));
    final request = provider.requests.last;
    expect(request.contextSections.first, serverClockSection(_fixedNow));
    final joined = request.contextSections.join('\n');
    expect(joined, contains(kActionStateLabel));
    expect(joined, contains('#$id write_file'));
    expect(joined, contains('— rejected'));
    expect(joined, isNot(contains('— proposed')));
    expect(joined, contains(turnPrefix((await store.turn(userId))!)));
  });

  test('every voice call stores a record with the redacted request, the clock first', () async {
    final provider = FakeProvider('fake', [_reply('hi')]);
    final svc = _service(store, tempRoot(), provider);
    final events = await svc.postTurn(roomId: roomId, prompt: 'hello').toList();
    final answerId = _answerId(events);
    final list = await store.listCallRecords(roomId: roomId);
    expect(list, hasLength(1));
    final r = list.single;
    expect(r.request, isEmpty);
    expect(r.turnId, answerId);
    expect(r.voice, 'lead');
    expect(r.route, 'fake:m');
    expect(r.model, 'm');
    expect(r.inputTokens, 1000);
    expect(r.outputTokens, 100);
    expect(
      r.costUsd,
      _prices.costUsd(const CallUsage(provider: 'fake', model: 'm', inputTokens: 1000, outputTokens: 100, durationMs: 1)),
    );
    expect(r.durationMs, greaterThanOrEqualTo(0));
    expect(r.error, isEmpty);
    final full = (await store.callRecord(r.id))!;
    final decoded = jsonDecode(full.request) as Map<String, dynamic>;
    expect((decoded['contextSections'] as List).first, serverClockSection(_fixedNow));
    expect(decoded['model'], 'm');
  });

  test('a failing voice call is recorded with its error on the failed user turn', () async {
    final provider = FakeProvider('fake', [
      AiApiException(
        500,
        'boom from provider',
        usage: const CallUsage(provider: 'fake', model: 'm', inputTokens: 7, outputTokens: 0, durationMs: 1),
      ),
    ]);
    final svc = _service(store, tempRoot(), provider);
    final events = await svc.postTurn(roomId: roomId, prompt: 'hello').toList();
    final userId = events.first.data['turnId'] as int;
    expect(events.map((e) => e.name), contains('error'));
    final list = await store.listCallRecords(roomId: roomId);
    expect(list, hasLength(1));
    expect(list.single.turnId, userId);
    expect(list.single.error, contains('boom from provider'));
    expect(list.single.inputTokens, 7);
  });

  test('a secret value in the prompt is masked in the stored request', () async {
    const secret = 'supersecretvalue1';
    final env = {'PATH': '/usr/bin:/bin', 'FOO_TOKEN': secret};
    final provider = FakeProvider('fake', [_reply('ok')]);
    final svc = _service(store, tempRoot(), provider, env: env, redactor: RoomRedactor.fromEnvironment(env));
    await svc.postTurn(roomId: roomId, prompt: 'the token is $secret').toList();
    final r = (await store.listCallRecords(roomId: roomId)).single;
    final full = (await store.callRecord(r.id))!;
    expect(full.request, isNot(contains(secret)));
    expect(full.request, contains(kRoomRedactedMask));
  });

  test('read_call and read_log answer from the stored records and the debug log', () async {
    final logLines = <String>[];
    final stamp = formatServerTime(_fixedNow);
    final provider = FakeProvider('fake', [
      _reply('one'),
      _reply('two'),
      _reply(
        '',
        tools: [
          {'tool': 'read_call', 'arg': '4 $stamp'},
          {'tool': 'read_call', 'arg': '4'},
          {'tool': 'read_call', 'arg': '99999'},
          {'tool': 'read_log', 'arg': 'voice=lead'},
        ],
      ),
      _reply('checked'),
    ]);
    final svc = _service(store, tempRoot(), provider, logLines: logLines);
    final first = await svc.postTurn(roomId: roomId, prompt: 'hello').toList();
    final userId = first.first.data['turnId'] as int;
    final second = await svc.postTurn(roomId: roomId, prompt: 'again').toList();
    expect(_answerId(second), 4);
    final third = await svc.postTurn(roomId: roomId, prompt: 'did you see the timestamp?').toList();
    expect(third.map((e) => e.name), isNot(contains('error')));
    final input = provider.requests.last.input;
    expect(input, contains('call #'));
    expect(input, contains('route fake:m'));
    expect(input, contains('request lines containing "$stamp"'));
    expect(input, contains(turnPrefix((await store.turn(userId))!)));
    expect(input, contains('Current server time'));
    expect(input, contains('no call record for t99999'));
    expect(input, contains('voice=lead'));
  });

  test('RoomDebugLog.matching filters case-insensitively and the log line carries room, turn and model', () {
    final log = RoomDebugLog(sink: (_) {});
    log.add('voice=lead a');
    log.add('http GET /room/rooms');
    log.add('VOICE=critic b');
    expect(log.matching('voice'), hasLength(2));
    expect(log.matching(''), hasLength(3));
    expect(log.matching('voice', limit: 1).single, endsWith('VOICE=critic b'));
    expect(log.matching('nothing'), isEmpty);
    expect(
      voiceCallLogLine(voice: 'lead', route: 'p:m', room: 'general', turnId: 4, model: 'm'),
      endsWith('error=- room=general turn=4 model=m'),
    );
    expect(voiceCallLogLine(voice: 'lead', route: 'p:m'), endsWith('error=-'));
  });

  test('a missing voice doc is reported in voiceState and inside the voice context', () async {
    final root = tempRoot();
    final cfg = '$root/config';
    Directory('$cfg/room').createSync(recursive: true);
    File('$cfg/room/voices.yaml').writeAsStringSync(
      'defaultRoute: fake:m\nvoices:\n  - id: lead\n    docs:\n      - room/missing.md\n',
    );
    final voices = VoiceConfig.load(cfg);
    expect(voices.issues.where((i) => i.isError), isEmpty);
    final provider = FakeProvider('fake', [_reply('ok')]);
    final svc = _service(store, root, provider, voices: voices);
    final state = await svc.voiceState(roomId);
    final lead = state.firstWhere((s) => s['voiceId'] == 'lead');
    final errors = (lead['docErrors'] as List).cast<Map<dynamic, dynamic>>();
    expect(errors.map((e) => e['path']), contains('room/missing.md'));
    await svc.postTurn(roomId: roomId, prompt: 'hello').toList();
    expect(provider.requests.last.contextSections.join('\n'), contains('[doc missing: room/missing.md]'));
  });
}
