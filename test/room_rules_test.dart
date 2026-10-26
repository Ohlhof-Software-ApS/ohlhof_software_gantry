@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:ohlhof_software_gantry/src/config/run_config.dart';
import 'package:ohlhof_software_gantry/src/room/context_assembler.dart';
import 'package:ohlhof_software_gantry/src/room/escalation_inbox.dart';
import 'package:ohlhof_software_gantry/src/room/memory_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/path_roots.dart';
import 'package:ohlhof_software_gantry/src/room/recall_tools.dart';
import 'package:ohlhof_software_gantry/src/room/room_actions.dart';
import 'package:ohlhof_software_gantry/src/room/room_debug_log.dart';
import 'package:ohlhof_software_gantry/src/room/room_rules.dart';
import 'package:ohlhof_software_gantry/src/room/room_service.dart';
import 'package:ohlhof_software_gantry/src/room/room_tools.dart';
import 'package:ohlhof_software_gantry/src/room/voice_caller.dart';
import 'package:ohlhof_software_gantry/src/room/voice_config.dart';
import 'package:test/test.dart';

import 'support/fake_provider.dart';

void main() {
  late Directory tmp;
  late String root;
  late String cfg;
  late String home;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_room_rules_');
    root = tmp.resolveSymbolicLinksSync();
    cfg = '$root/config';
    home = '$root/home';
    Directory(cfg).createSync(recursive: true);
    Directory(home).createSync(recursive: true);
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  void writeRule(String name, String content) {
    File('${RoomRules.dirPath(cfg)}/$name')
      ..createSync(recursive: true)
      ..writeAsStringSync(content);
  }

  group('loader', () {
    test('without a rules dir every field is null', () {
      final r = RoomRules.load(cfg);
      expect(r.provenance, isNull);
      expect(r.memory, isNull);
      expect(r.tools, isNull);
    });

    test('dirPath strips trailing slashes', () {
      expect(RoomRules.dirPath('$cfg//'), '$cfg/room/rules');
    });

    test('a provenance file loads trimmed at the end', () {
      writeRule(kRoomRulesProvenanceFile, 'P-RULE\n');
      expect(RoomRules.load(cfg).provenance, 'P-RULE');
    });

    test('a whitespace-only file gives null', () {
      writeRule(kRoomRulesProvenanceFile, '  \n\t\n');
      expect(RoomRules.load(cfg).provenance, isNull);
    });

    test('memory and tools files load into their own fields', () {
      writeRule(kRoomRulesMemoryFile, 'M-RULE\n');
      writeRule(kRoomRulesToolsFile, 'T-RULE');
      final r = RoomRules.load(cfg);
      expect(r.memory, 'M-RULE');
      expect(r.tools, 'T-RULE');
      expect(r.provenance, isNull);
    });
  });

  group('byte identity without rules', () {
    test('provenance block equals the built-in rule', () {
      expect(roomProvenanceBlock(const RoomRules.none()), kRoomProvenanceRule);
    });

    test('open tools block equals the old expression', () {
      expect(roomToolsBlock(forced: false), '## Tools\n$kRoomToolHelp');
    });

    test('forced tools block equals the old expression', () {
      expect(roomToolsBlock(forced: true), '## Tools\n$kRoomForcedFinalLine\n${roomActionHelpText()}');
    });

    test('lead system prompt is unchanged without a memory override', () {
      final a = leadSystemPrompt('BASE');
      expect(a, leadSystemPrompt('BASE', memoryInstructions: null));
      expect(a, 'BASE\n\n$kLeadMemoryInstructions\n\n$kRunFolderUtcNote');
    });
  });

  group('replacement', () {
    test('the tools file replaces both variants', () {
      const rules = RoomRules(tools: 'T-RULE');
      final open = roomToolsBlock(forced: false, rules: rules);
      expect(open, contains('T-RULE'));
      expect(open, startsWith('## Tools'));
      expect(open, isNot(contains(kRoomToolHelp)));
      final forced = roomToolsBlock(forced: true, rules: rules);
      expect(forced, contains(kRoomForcedFinalLine));
      expect(forced, contains('T-RULE'));
      expect(forced, isNot(contains(roomActionHelpText())));
    });

    test('the provenance file replaces the provenance block', () {
      expect(roomProvenanceBlock(const RoomRules(provenance: 'P-RULE')), 'P-RULE');
    });

    test('the memory override replaces the memory block', () {
      final p = leadSystemPrompt('BASE', memoryInstructions: 'M-RULE');
      expect(p, contains('M-RULE'));
      expect(p, contains(kRunFolderUtcNote));
      expect(p, isNot(contains(kLeadMemoryInstructions)));
    });
  });

  test('RoomService loads the rules files per call from the config root', () async {
    final store = MemoryRoomStore();
    await store.ensureRoom();
    final provider = FakeProvider('claude', [
      {'answer': 'first'},
      {'answer': 'second'},
    ]);
    final voices = VoiceConfig.defaults(
      cfg,
      defaultRoute: const RouteSpec(role: 'room', providerId: 'claude', model: 'm'),
    );
    final roots = PathRoots([root]);
    final caller = VoiceCaller(config: voices, providers: {'claude': provider}, roots: roots);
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
        gantryBin: '/opt/gantry/bin/gantry',
        environment: const {'PATH': '/usr/bin:/bin'},
      ),
      debugLog: RoomDebugLog(sink: (_) {}),
    );

    await service.postTurn(roomId: 'general', prompt: 'hello').toList();
    final first = provider.requests.last;
    expect(first.input, contains(kRoomProvenanceRule));
    expect(first.input, contains('## Tools\n$kRoomToolHelp'));
    expect(first.part.systemInstructions, contains(kLeadMemoryInstructions));

    writeRule(kRoomRulesProvenanceFile, 'P-MARKER rules\n');
    writeRule(kRoomRulesMemoryFile, 'M-MARKER rules\n');
    await service.postTurn(roomId: 'general', prompt: 'again').toList();
    final second = provider.requests.last;
    expect(second.input, contains('P-MARKER rules'));
    expect(second.input, isNot(contains(kRoomProvenanceRule)));
    expect(second.part.systemInstructions, contains('M-MARKER rules'));
    expect(second.part.systemInstructions, isNot(contains(kLeadMemoryInstructions)));
  });
}
