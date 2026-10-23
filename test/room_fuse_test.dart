import 'dart:io';

import 'package:ohlhof_software_ai_core/usage.dart';
import 'package:ohlhof_software_gantry/src/config/validation.dart';
import 'package:ohlhof_software_gantry/src/room/condenser.dart';
import 'package:ohlhof_software_gantry/src/room/context_assembler.dart';
import 'package:ohlhof_software_gantry/src/room/escalation_inbox.dart';
import 'package:ohlhof_software_gantry/src/room/memory_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/path_roots.dart';
import 'package:ohlhof_software_gantry/src/room/recall_tools.dart';
import 'package:ohlhof_software_gantry/src/room/room_actions.dart';
import 'package:ohlhof_software_gantry/src/room/room_call_record.dart';
import 'package:ohlhof_software_gantry/src/room/room_debug_log.dart';
import 'package:ohlhof_software_gantry/src/room/room_service.dart';
import 'package:ohlhof_software_gantry/src/room/room_tools.dart';
import 'package:ohlhof_software_gantry/src/room/voice_caller.dart';
import 'package:ohlhof_software_gantry/src/room/voice_config.dart';
import 'package:test/test.dart';

import 'support/fake_provider.dart';

const String _route = 'fake:fake-model';

final PriceTable _prices = PriceTable({'fake': const TokenPrice(1000, 1000)});

Map<String, Object?> _toolReply({String answer = ''}) => {
  'answer': answer,
  'toolRequests': [
    {'tool': 'recall', 'arg': '1'},
  ],
  'proposedActions': <Object?>[],
};

Map<String, Object?> _finalReply(String answer, {List<Map<String, Object?>> proposals = const []}) => {
  'answer': answer,
  'toolRequests': <Object?>[],
  'proposedActions': proposals,
};

RoomTurnEvent _event(List<RoomTurnEvent> events, String name) => events.firstWhere(
  (e) => e.name == name,
  orElse: () => throw StateError('no $name event in ${[for (final e in events) e.name]}'),
);

class _Fixture {
  _Fixture(List<Object> responses, {String roomYaml = ''})
    : root = Directory.systemTemp.createTempSync('room_fuse_').resolveSymbolicLinksSync() {
    Directory('$root/room').createSync(recursive: true);
    Directory(home).createSync(recursive: true);
    File('$root/room/voices.yaml').writeAsStringSync('defaultRoute: $_route\n');
    if (roomYaml.isNotEmpty) File('$root/room/room.yaml').writeAsStringSync(roomYaml);
    provider = FakeProvider('fake', responses);
    final voices = VoiceConfig.load(root);
    final roots = PathRoots([root]);
    caller = VoiceCaller(config: voices, providers: {'fake': provider}, roots: roots);
    service = RoomService(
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
        configRoot: root,
        environment: const {'PATH': '/usr/bin:/bin'},
      ),
      now: () => now,
      debugLog: RoomDebugLog(sink: (_) {}),
      prices: _prices,
    );
  }

  final String root;
  final MemoryRoomStore store = MemoryRoomStore();
  DateTime now = DateTime.utc(2026, 3, 10, 12);
  late final FakeProvider provider;
  late final VoiceCaller caller;
  late final RoomService service;

  String get home => '$root/home';

  Future<List<RoomTurnEvent>> post(String prompt) async {
    final room = await store.ensureRoom();
    return service.postTurn(roomId: room.id, prompt: prompt).toList();
  }

  void dispose() {
    try {
      Directory(root).deleteSync(recursive: true);
    } catch (_) {
      // Best effort cleanup.
    }
  }
}

void main() {
  group('RoomSettings caps', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('room_fuse_cfg_'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('a missing file gives the defaults', () {
      final issues = <ValidationIssue>[];
      final s = RoomSettings.load(dir.path, issues);
      expect(s.answerCostCapUsd, kDefaultAnswerCostCapUsd);
      expect(s.answerCostCapUsd, 10);
      expect(s.dailyCostCapUsd, isNull);
      expect(issues, isEmpty);
    });

    test('valid caps parse', () {
      Directory('${dir.path}/room').createSync(recursive: true);
      File('${dir.path}/room/room.yaml').writeAsStringSync('answerCostCap: 0.5\ndailyCostCap: 3\n');
      final issues = <ValidationIssue>[];
      final s = RoomSettings.load(dir.path, issues);
      expect(s.answerCostCapUsd, 0.5);
      expect(s.dailyCostCapUsd, 3.0);
      expect(issues, isEmpty);
    });

    test('invalid caps give the defaults plus warnings', () {
      Directory('${dir.path}/room').createSync(recursive: true);
      File('${dir.path}/room/room.yaml').writeAsStringSync('answerCostCap: -1\ndailyCostCap: abc\n');
      final issues = <ValidationIssue>[];
      final s = RoomSettings.load(dir.path, issues);
      expect(s.answerCostCapUsd, kDefaultAnswerCostCapUsd);
      expect(s.dailyCostCapUsd, isNull);
      expect(issues.where((i) => !i.isError).map((i) => i.keyPath), containsAll(['answerCostCap', 'dailyCostCap']));
    });
  });

  group('answer cost cap', () {
    test('a tiny cap stops the tool rounds and notes it on the answer', () async {
      final f = _Fixture(
        [_toolReply(), _toolReply(answer: 'partial'), _toolReply(), _finalReply('done')],
        roomYaml: 'answerCostCap: 0.000001\n',
      );
      addTearDown(f.dispose);
      final events = await f.post('hello');
      expect(f.provider.requests, hasLength(2));
      expect(f.provider.remaining, 2);
      expect(f.provider.requests.last.input, contains(kRoomForcedFinalLine));
      final answer = _event(events, 'answer');
      final content = '${answer.data['content']}';
      expect(content, contains('partial'));
      expect(content, contains(roomAnswerCapNote(0.000001)));
      final stored = await f.store.turn(answer.data['turnId']! as int);
      expect(stored!.content, contains(roomAnswerCapNote(0.000001)));
    });

    test('the default cap keeps two tool rounds: three calls on the answer id, no note', () async {
      final f = _Fixture([_toolReply(), _toolReply(), _finalReply('done')]);
      addTearDown(f.dispose);
      final events = await f.post('hello');
      expect(f.provider.requests, hasLength(3));
      final answer = _event(events, 'answer');
      final answerId = answer.data['turnId']! as int;
      expect('${answer.data['content']}', isNot(contains('answer cost cap')));
      final records = await f.store.listCallRecords(turnId: answerId);
      expect(records, hasLength(3));
      expect(records.every((r) => r.turnId == answerId), isTrue);
      final sum = records.fold<double>(0, (s, r) => s + (r.costUsd ?? 0));
      expect(sum, closeTo(3.3, 1e-6));
      expect(await f.store.listCallRecords(), hasLength(3));
    });
  });

  group('daily cost cap', () {
    test('a reached cap refuses new turns until the next local day', () async {
      final f = _Fixture([_finalReply('ok')], roomYaml: 'dailyCostCap: 2\n');
      addTearDown(f.dispose);
      final room = await f.store.ensureRoom();
      await f.store.saveCallRecord(RoomCallRecord(roomId: room.id, voice: 'lead', costUsd: 2.5, created: f.now));
      final events = await f.post('hello');
      final error = _event(events, 'error');
      expect('${error.data['message']}', contains('Daily room cost cap'));
      expect(f.provider.requests, isEmpty);
      final userId = _event(events, 'started').data['turnId']! as int;
      final user = await f.store.turn(userId);
      expect(user!.isFailed, isTrue);
      expect(user.error, contains('Daily room cost cap'));
      expect(await f.store.listCallRecords(), hasLength(1));

      f.now = f.now.add(const Duration(days: 1, hours: 1));
      final retried = await (await f.service.retryTurn(userId)).toList();
      expect(_event(retried, 'answer').data['content'], 'ok');
      expect(f.provider.requests, hasLength(1));
    });

    test('without a daily cap the same records change nothing', () async {
      final f = _Fixture([_finalReply('ok')]);
      addTearDown(f.dispose);
      final room = await f.store.ensureRoom();
      await f.store.saveCallRecord(RoomCallRecord(roomId: room.id, voice: 'lead', costUsd: 2.5, created: f.now));
      final events = await f.post('hello');
      expect(_event(events, 'answer').data['content'], 'ok');
      expect(events.where((e) => e.name == 'error'), isEmpty);
      expect(f.provider.requests, hasLength(1));
    });
  });

  group('turn ids', () {
    test('a correction round keeps every call on the answer id', () async {
      final f = _Fixture([
        _finalReply(
          '',
          proposals: [
            {'kind': 'validate', 'runFile': '/abs/x.run.yaml'},
          ],
        ),
        _finalReply(
          '',
          proposals: [
            {'kind': 'validate', 'runFile': 'workspaces/ws/runs/x.run.yaml'},
          ],
        ),
        _finalReply('ok'),
      ]);
      addTearDown(f.dispose);
      final events = await f.post('validate it');
      final answerId = _event(events, 'answer').data['turnId']! as int;
      final records = await f.store.listCallRecords(turnId: answerId);
      expect(records, hasLength(3));
      expect(await f.store.listCallRecords(), hasLength(3));
      expect(await f.store.listActions(), hasLength(1));
    });

    test('a failed attempt is on the user id, the successful retry on the answer id', () async {
      final f = _Fixture([Exception('provider down'), _finalReply('ok')]);
      addTearDown(f.dispose);
      final events = await f.post('hello');
      final userId = _event(events, 'started').data['turnId']! as int;
      final failed = await f.store.listCallRecords(turnId: userId);
      expect(failed, hasLength(1));
      expect(failed.single.error, isNotEmpty);
      final retried = await (await f.service.retryTurn(userId)).toList();
      final answerId = _event(retried, 'answer').data['turnId']! as int;
      final ok = await f.store.listCallRecords(turnId: answerId);
      expect(ok, hasLength(1));
      expect(ok.single.error, isEmpty);
      expect(await f.store.listCallRecords(), hasLength(2));
    });

    test('a condenser call keeps turn id null', () async {
      final f = _Fixture([
        {'journal': 'the day'},
      ]);
      addTearDown(f.dispose);
      final room = await f.store.ensureRoom();
      final invoke = roomVoiceInvoke(f.caller, store: f.store, roomId: room.id, prices: _prices, now: () => f.now);
      await invoke(const JournalPart(), 'input', const []);
      final records = await f.store.listCallRecords(roomId: room.id);
      expect(records, hasLength(1));
      expect(records.single.turnId, isNull);
    });
  });
}
