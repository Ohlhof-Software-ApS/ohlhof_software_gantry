import 'dart:io';

import 'package:ohlhof_software_gantry/src/config/run_config.dart';
import 'package:ohlhof_software_gantry/src/room/path_roots.dart';
import 'package:ohlhof_software_gantry/src/room/room_docs.dart';
import 'package:ohlhof_software_gantry/src/room/voice_caller.dart';
import 'package:ohlhof_software_gantry/src/room/voice_config.dart';
import 'package:test/test.dart';

import 'support/fake_provider.dart';

void main() {
  late Directory tmp;
  late String root;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_room_voices_');
    root = tmp.resolveSymbolicLinksSync();
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  void write(String rel, String content) {
    final f = File('$root/$rel');
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(content);
  }

  test('missing voices.yaml gives the five defaults', () {
    final c = VoiceConfig.load(root);
    expect(c.ids, VoiceConfig.defaultVoiceIds);
    expect(c.voice('lead').memory, VoiceMemoryPolicy.full);
    expect(c.voice('critic').memory, VoiceMemoryPolicy.none);
    expect(c.voice('ux').memory, VoiceMemoryPolicy.summary);
    expect(c.voice('marketing').memory, VoiceMemoryPolicy.summary);
    expect(c.voice('condenser').memory, VoiceMemoryPolicy.none);
    expect(c.nudgeThreshold, 10);
    expect(c.issues, isEmpty);
    expect(c.voice('lead').route, isNull);
  });

  test('yaml overrides, adds voices, threshold and default route', () {
    write('room/voices.yaml', '''
nudgeThreshold: 5
defaultRoute: "claude:opus"
voices:
  - id: ux
    memory: full
    route: "gemini:pro"
  - id: legal
''');
    final c = VoiceConfig.load(root);
    expect(c.issues, isEmpty);
    expect(c.nudgeThreshold, 5);
    expect(c.voice('ux').memory, VoiceMemoryPolicy.full);
    expect(c.voice('ux').route!.providerId, 'gemini');
    expect(c.voice('ux').route!.model, 'pro');
    expect(c.has('legal'), isTrue);
    expect(c.voice('legal').memory, VoiceMemoryPolicy.summary);
    expect(c.voice('legal').routeLabel, 'claude:opus');
    expect(c.voice('lead').route!.providerId, 'claude');
    expect(c.voice('lead').route!.model, 'opus');
  });

  test('invalid memory and duplicate ids produce issues and keep the built-in', () {
    write('room/voices.yaml', '''
voices:
  - id: lead
    memory: bogus
  - id: ux
    memory: full
  - id: ux
    memory: none
''');
    final c = VoiceConfig.load(root);
    expect(c.issues.where((i) => i.isError).length, 2);
    expect(c.voice('lead').memory, VoiceMemoryPolicy.full);
    expect(c.voice('ux').memory, VoiceMemoryPolicy.full);
  });

  test('unknown voice ids are rejected with the known ids', () async {
    final c = VoiceConfig.load(root);
    expect(() => c.voice('nope'), throwsA(isA<UnknownVoiceException>()));
    try {
      c.voice('nope');
    } on UnknownVoiceException catch (e) {
      expect(e.toString(), contains("unknown voice 'nope'"));
      expect(e.toString(), contains('lead'));
      expect(e.toString(), contains('critic'));
    }
    final caller = VoiceCaller(config: c, providers: const {});
    expect(caller.call('nope', prompt: 'x'), throwsA(isA<UnknownVoiceException>()));
  });

  test('a missing provider is reported unavailable instead of crashing', () async {
    write('room/voices.yaml', 'defaultRoute: "ghost:m"\n');
    final caller = VoiceCaller(config: VoiceConfig.load(root), providers: const {});
    final a = caller.availability('lead');
    expect(a.available, isFalse);
    expect(a.reason, contains('ghost'));
    expect(caller.call('lead', prompt: 'hi'), throwsA(isA<VoiceUnavailableException>()));
    expect(caller.availabilityAll().every((v) => !v.available), isTrue);

    final noRoute = VoiceCaller(config: VoiceConfig.defaults(root), providers: const {});
    expect(noRoute.availability('lead').reason, contains('no route configured'));
  });

  test('the critic context contains no earlier turns', () async {
    write('docs/critic.md', 'CRITIC DOC CONTENT');
    write('room/voices.yaml', '''
defaultRoute: "fake:m"
voices:
  - id: critic
    docs: [docs/critic.md]
''');
    final fake = FakeProvider('fake', [
      {'answer': 'ok'},
      {'answer': 'ok'},
    ]);
    final caller = VoiceCaller(config: VoiceConfig.load(root), providers: {'fake': fake});
    await caller.call(
      'critic',
      prompt: 'CURRENT PROMPT',
      lastLeadAnswer: 'LAST LEAD ANSWER',
      memorySections: const ['[verbatim t1]\nEARLIER TURN t1'],
    );
    final critic = fake.requests.first;
    final criticText = '${critic.contextSections.join('\n')}\n${critic.input}';
    expect(criticText, isNot(contains('EARLIER TURN')));
    expect(critic.input, contains('CURRENT PROMPT'));
    expect(criticText, contains('LAST LEAD ANSWER'));
    expect(criticText, contains('CRITIC DOC CONTENT'));
    expect(criticText, contains('[doc docs/critic.md]'));

    await caller.call('lead', prompt: 'CURRENT PROMPT', memorySections: const ['[verbatim t1]\nEARLIER TURN t1']);
    expect(fake.requests.last.contextSections.join('\n'), contains('EARLIER TURN'));
  });

  test('reply parsing, route model and prompt file', () async {
    write('room/prompts/lead.md', 'CUSTOM LEAD PROMPT');
    write('room/voices.yaml', '''
voices:
  - id: lead
    route: "fake:model-x"
    systemPrompt: prompts/lead.md
''');
    final fake = FakeProvider('fake', [
      {'answer': 'hello frank'},
    ]);
    final caller = VoiceCaller(config: VoiceConfig.load(root), providers: {'fake': fake});
    final reply = await caller.call('lead', prompt: 'hi', extraInstructions: 'EXTRA');
    expect(reply.answer, 'hello frank');
    expect(reply.routeLabel, 'fake:model-x');
    expect(reply.providerId, 'fake');
    final req = fake.requests.single;
    expect(req.model, 'model-x');
    expect(req.part.systemInstructions, contains('CUSTOM LEAD PROMPT'));
    expect(req.part.systemInstructions, contains('EXTRA'));
    expect(req.part.properties.first.name, 'answer');
  });

  test('voice state counts turns since a voice spoke and flags the nudge', () {
    final caller = VoiceCaller(config: VoiceConfig.defaults(root), providers: const {});
    VoiceState stateOf(List<VoiceState> s, String id) => s.firstWhere((v) => v.voiceId == id);

    final eleven = caller.voiceStates(['lead', ...List<String?>.filled(11, null)]);
    expect(stateOf(eleven, 'lead').turnsSinceLastSpoke, 11);
    expect(stateOf(eleven, 'lead').nudge, isTrue);
    expect(stateOf(eleven, 'lead').everSpoke, isTrue);
    expect(stateOf(eleven, 'ux').turnsSinceLastSpoke, 12);
    expect(stateOf(eleven, 'ux').everSpoke, isFalse);
    expect(eleven.length, 5);

    final ten = caller.voiceStates(['lead', ...List<String?>.filled(10, '')]);
    expect(stateOf(ten, 'lead').turnsSinceLastSpoke, 10);
    expect(stateOf(ten, 'lead').nudge, isFalse);
    expect(stateOf(ten, 'lead').toJson()['available'], isFalse);

    write('room/voices.yaml', 'nudgeThreshold: 3\n');
    final custom = VoiceCaller(config: VoiceConfig.load(root), providers: const {});
    final s = custom.voiceStates(['lead', null, null, null, null]);
    expect(stateOf(s, 'lead').nudge, isTrue);
  });

  group('room settings', () {
    test('defaults without room.yaml', () {
      final c = VoiceConfig.load(root);
      expect(c.settings.writeRoots, [
        PathRoots.normalize('$root/workspaces'),
        PathRoots.normalize('$root/room'),
        PathRoots.normalize('$root/stacks'),
        PathRoots.normalize('$root/tmp'),
      ]);
      expect(c.settings.docsBudgetTokens, 30000);
      expect(c.settings.docsBudgetTokens, kDefaultDocsBudgetTokens);
      expect(c.settings.commandTimeout, const Duration(seconds: 300));
      expect(c.settings.denyPatterns, kDefaultDenyPatterns);
      expect(c.issues, isEmpty);
      expect(VoiceConfig.defaults(root).settings.writeRoots, c.settings.writeRoots);
    });

    test('room.yaml overrides are parsed and a .. write root is skipped with an issue', () {
      write('room/room.yaml', '''
writeRoots: ["ws", "/abs/x", "../escape"]
docsBudgetTokens: 500
commandTimeoutSeconds: 60
imageInput:
  "lyceum:y": true
  claude: false
''');
      final c = VoiceConfig.load(root);
      expect(c.settings.writeRoots, [PathRoots.normalize('$root/ws'), '/abs/x']);
      expect(c.settings.docsBudgetTokens, 500);
      expect(c.settings.commandTimeout, const Duration(seconds: 60));
      expect(c.settings.imageInput, {'lyceum:y': true, 'claude': false});
      expect(c.issues.where((i) => i.keyPath.startsWith('writeRoots')), hasLength(1));
    });

    test('imageCapable defaults per provider and honours overrides', () {
      const claude = RouteSpec(role: 'room', providerId: 'claude', model: 'x');
      const lyceum = RouteSpec(role: 'room', providerId: 'lyceum', model: 'y');
      final defaults = VoiceConfig.load(root).settings;
      expect(defaults.imageCapable(claude), isTrue);
      expect(defaults.imageCapable(lyceum), isFalse);
      expect(defaults.imageCapable(const RouteSpec(role: 'r', providerId: 'anth', model: 'm'), providerKind: 'anthropic'), isTrue);

      write('room/room.yaml', '''
imageInput:
  "lyceum:y": true
  claude: false
''');
      final overridden = VoiceConfig.load(root).settings;
      expect(overridden.imageCapable(claude), isFalse);
      expect(overridden.imageCapable(lyceum), isTrue);
    });

    test('an absolute docs entry is accepted', () {
      write('room/voices.yaml', '''
voices:
  - id: critic
    docs: ["/abs/project/README.md"]
''');
      final c = VoiceConfig.load(root);
      expect(c.issues, isEmpty);
      expect(c.voice('critic').docs, ['/abs/project/README.md']);
    });

    test('a docs entry with .. is still refused', () {
      write('room/voices.yaml', '''
voices:
  - id: critic
    docs: ["../outside.md"]
''');
      final c = VoiceConfig.load(root);
      expect(c.issues.where((i) => i.isError), hasLength(1));
    });

    test('fullContextBudget defaults to 300000 without room.yaml', () {
      final c = VoiceConfig.load(root);
      expect(c.settings.fullContextBudget, 300000);
      expect(c.settings.fullContextBudget, kDefaultFullContextBudgetTokens);
      expect(VoiceConfig.defaults(root).settings.fullContextBudget, 300000);
    });

    test('fullContextBudget is read from room.yaml', () {
      write('room/room.yaml', 'fullContextBudget: 123456\n');
      final c = VoiceConfig.load(root);
      expect(c.settings.fullContextBudget, 123456);
      expect(c.issues, isEmpty);
    });

    test('an invalid fullContextBudget falls back to the default with an issue', () {
      write('room/room.yaml', 'fullContextBudget: -1\n');
      final c = VoiceConfig.load(root);
      expect(c.settings.fullContextBudget, 300000);
      expect(c.issues.where((i) => i.keyPath == 'fullContextBudget'), hasLength(1));
    });
  });

  group('voice doc errors', () {
    test('VoiceState JSON carries the doc errors and defaults to an empty list', () {
      const withErrors = VoiceState(
        voiceId: 'critic',
        turnsSinceLastSpoke: 0,
        everSpoke: false,
        nudge: false,
        available: true,
        docErrors: [RoomDocError(path: 'x.md', reason: 'r')],
      );
      expect(withErrors.toJson()['docErrors'], [
        {'path': 'x.md', 'reason': 'r'},
      ]);
      const plain = VoiceState(voiceId: 'lead', turnsSinceLastSpoke: 0, everSpoke: false, nudge: false, available: true);
      expect(plain.toJson()['docErrors'], isEmpty);
      expect(plain.toJson().containsKey('docErrors'), isTrue);
    });

    test('the start-up check reports one line per missing doc', () async {
      write('docs/real.md', 'REAL DOC');
      write('room/voices.yaml', '''
defaultRoute: "fake:m"
voices:
  - id: critic
    docs: [docs/missing1.md, docs/real.md, docs/missing2.md]
''');
      final fake = FakeProvider('fake', [
        {'answer': 'ok'},
      ]);
      final caller = VoiceCaller(config: VoiceConfig.load(root), providers: {'fake': fake});
      final lines = voiceDocCheckLines(caller);
      expect(lines, hasLength(2));
      expect(lines[0], contains('critic'));
      expect(lines[0], contains('docs/missing1.md'));
      expect(lines[1], contains('critic'));
      expect(lines[1], contains('docs/missing2.md'));
      expect(lines.any((l) => l.contains('docs/real.md')), isFalse);

      final states = caller.voiceStates(const []);
      final critic = states.firstWhere((s) => s.voiceId == 'critic');
      expect([for (final e in critic.docErrors) e.path], ['docs/missing1.md', 'docs/missing2.md']);

      await caller.call('critic', prompt: 'P');
      final sections = fake.requests.single.contextSections.join('\n');
      expect(sections, contains('[doc docs/real.md]'));
      expect(sections, contains('[doc missing: docs/missing1.md]'));
      expect(sections, contains('[doc missing: docs/missing2.md]'));
    });
  });
}
