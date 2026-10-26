import 'dart:io';

import 'package:ohlhof_software_gantry/src/config/validation.dart';
import 'package:ohlhof_software_gantry/src/room/memory_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/path_roots.dart';
import 'package:ohlhof_software_gantry/src/room/recall_tools.dart';
import 'package:ohlhof_software_gantry/src/room/room_actions.dart';
import 'package:ohlhof_software_gantry/src/room/room_command_runner.dart';
import 'package:ohlhof_software_gantry/src/room/room_models.dart';
import 'package:ohlhof_software_gantry/src/room/room_tools.dart';
import 'package:ohlhof_software_gantry/src/room/run_readers.dart';
import 'package:ohlhof_software_gantry/src/room/voice_config.dart';
import 'package:test/test.dart';

int _removedOf(String text) {
  final m = RegExp(r'\[\.\.\. (\d+) characters removed \.\.\.\]').firstMatch(text);
  if (m == null) throw StateError('no marker in text');
  return int.parse(m.group(1)!);
}

void main() {
  late Directory tmp;
  late String root;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_caps_');
    root = tmp.resolveSymbolicLinksSync();
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  void writeRoomYaml(String content) {
    final f = File(RoomSettings.filePath(root));
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(content);
  }

  test('defaults are 40000, 40000 and 8', () {
    final s = RoomSettings.defaults(root);
    expect(s.actionOutputChars, 40000);
    expect(s.toolResultChars, 40000);
    expect(s.maxProposalsPerKind, 8);
    expect(kRoomToolResultCap, 40000);
  });

  test('a missing room.yaml gives the defaults', () {
    final issues = <ValidationIssue>[];
    final s = RoomSettings.load(root, issues);
    expect(s.actionOutputChars, 40000);
    expect(s.toolResultChars, 40000);
    expect(s.maxProposalsPerKind, 8);
    expect(issues, isEmpty);
  });

  test('configured values in room.yaml override the defaults', () {
    writeRoomYaml('actionOutputChars: 1234\ntoolResultChars: 567\nmaxProposalsPerKind: 3\n');
    final issues = <ValidationIssue>[];
    final s = RoomSettings.load(root, issues);
    expect(s.actionOutputChars, 1234);
    expect(s.toolResultChars, 567);
    expect(s.maxProposalsPerKind, 3);
    expect(issues, isEmpty);
  });

  test('an invalid value keeps the default and adds a warning', () {
    writeRoomYaml('toolResultChars: -5\nactionOutputChars: abc\nmaxProposalsPerKind: 0\n');
    final issues = <ValidationIssue>[];
    final s = RoomSettings.load(root, issues);
    expect(s.toolResultChars, 40000);
    expect(s.actionOutputChars, 40000);
    expect(s.maxProposalsPerKind, 8);
    expect(issues.map((i) => i.keyPath), containsAll(['toolResultChars', 'actionOutputChars', 'maxProposalsPerKind']));
    expect(issues.every((i) => !i.isError), isTrue);
  });

  test('capHeadTail keeps short text and cuts long text to head, marker and tail', () {
    expect(capHeadTail('short', maxChars: 100), 'short');
    final text = 'HEAD${'x' * 1000}TAIL';
    final result = capHeadTail(text, maxChars: 200);
    expect(result.startsWith('HEAD'), isTrue);
    expect(result.endsWith('TAIL'), isTrue);
    expect(result.length, lessThanOrEqualTo(200));
    final removed = _removedOf(result);
    final marker = headTailMarker(removed);
    expect(result, contains(marker));
    expect(removed, text.length - (result.length - marker.length));
  });

  test('capOutput stays head-only for router responses', () {
    final text = 'HEAD${'x' * 1000}TAIL';
    final cut = capOutput(text, maxChars: 200);
    expect(cut.endsWith(kRoomTruncationMarker), isTrue);
    expect(cut, isNot(contains('TAIL')));
  });

  test('RoomToolResult.capped keeps head and tail', () {
    final text = 'HEAD${'x' * 1000}TAIL';
    final r = RoomToolResult.capped('read', text, maxChars: 200);
    expect(r.truncated, isTrue);
    expect(r.text.length, lessThanOrEqualTo(200));
    expect(r.text.startsWith('HEAD'), isTrue);
    expect(r.text, contains('TAIL'));
    expect(r.text, contains('characters removed'));
    expect(r.text.endsWith(kRoomTruncationMarker), isTrue);
  });

  test('read tools take the configured cap and read cuts with head and tail', () {
    expect(RoomTools(roots: PathRoots([root])).maxChars, kRoomToolOutputCap);
    expect(RecallTools(MemoryRoomStore(), PathRoots([root])).maxChars, kRoomToolOutputCap);
    expect(RoomTools(roots: PathRoots([root]), maxChars: kDefaultToolResultChars).maxChars, 40000);
    final sb = StringBuffer();
    var i = 0;
    while (sb.length < 50000) {
      sb.writeln('line $i ${'y' * 40}');
      i++;
    }
    sb.writeln('LASTLINE');
    final path = '$root/big.txt';
    File(path).writeAsStringSync(sb.toString());
    final r = RoomTools(roots: PathRoots([root]), maxChars: 1000).read(path);
    expect(r.denied, isFalse);
    expect(r.text.length, lessThanOrEqualTo(1000));
    expect(r.text, contains('characters removed'));
    expect(r.text, contains('LASTLINE'));
    expect(r.truncated, isTrue);
  });

  test('the command runner with keepHead cuts to head plus tail, the default keeps the tail', () async {
    final text = 'HEADMARK${'x' * 5000}TAILMARK';
    File('$root/out.txt').writeAsStringSync(text);
    final env = {'PATH': '/usr/bin:/bin'};
    final headTail = await RoomCommandRunner(
      readRoots: PathRoots([root]),
      environment: env,
      tailChars: 1000,
      keepHead: true,
    ).run('cat $root/out.txt', workingDirectory: root);
    expect(headTail.exitCode, 0);
    expect(headTail.outputTail, contains('HEADMARK'));
    expect(headTail.outputTail, contains('TAILMARK'));
    expect(headTail.outputTail.length, lessThanOrEqualTo(1000));
    expect(_removedOf(headTail.outputTail), greaterThan(0));
    final tailOnly = await RoomCommandRunner(
      readRoots: PathRoots([root]),
      environment: env,
      tailChars: 1000,
    ).run('cat $root/out.txt', workingDirectory: root);
    expect(tailOnly.outputTail, startsWith(kRoomCommandTruncatedMarker));
    expect(tailOnly.outputTail, isNot(contains('HEADMARK')));
  });

  test('an approved command above room.yaml actionOutputChars keeps head and tail with the removed count', () async {
    final cfg = '$root/cfg';
    Directory(cfg).createSync(recursive: true);
    final roomYaml = File(RoomSettings.filePath(cfg));
    roomYaml.parent.createSync(recursive: true);
    roomYaml.writeAsStringSync('actionOutputChars: 2000\n');
    final issues = <ValidationIssue>[];
    final cap = RoomSettings.load(cfg, issues).actionOutputChars;
    expect(cap, 2000);
    final text = 'HEADMARK${'z' * 20000}TAILMARK';
    File('$root/big_out.txt').writeAsStringSync(text);
    final actions = RoomActions(
      store: MemoryRoomStore(),
      home: '$root/home',
      configRoot: cfg,
      gantryBin: 'gantry',
      environment: const {'PATH': '/usr/bin:/bin'},
      readRoots: PathRoots([root]),
      actionOutputChars: cap,
    );
    final proposed = await actions.propose(
      kind: ActionKind.command,
      params: {'command': 'cat $root/big_out.txt', 'cwd': root},
    );
    final done = await actions.approve('${proposed.id}');
    expect(done.status, ActionStatus.executed);
    final out = done.outputTail;
    expect(out.length, lessThanOrEqualTo(2000));
    expect(out, startsWith('HEADMARK'));
    expect(out, contains('TAILMARK'));
    final removed = _removedOf(out);
    expect(removed, greaterThan(18000));
    expect(removed, lessThan(text.length));
  });

  group('run_report and run_review', () {
    late String home;
    const runId = '2026-01-01_0000_ws_run';

    setUp(() {
      home = '$root/home';
      final dir = Directory('$home/runs/$runId')..createSync(recursive: true);
      File('${dir.path}/state.json').writeAsStringSync('{}');
    });

    String longText() => 'REPORTHEAD${'r' * 20000}REPORTTAIL';

    test('a REPORT.md longer than 8000 but shorter than toolResultChars comes back uncut', () async {
      final text = longText();
      File('$home/runs/$runId/REPORT.md').writeAsStringSync(text);
      final readers = RunReaders(home: home);
      final r = await readers.report(runId, maxChars: kDefaultToolResultChars);
      expect(r.denied, isFalse);
      expect(r.truncated, isFalse);
      expect(r.text, text);
    });

    test('a REPORT.md longer than toolResultChars is cut to head plus tail', () async {
      File('$home/runs/$runId/REPORT.md').writeAsStringSync(longText());
      final r = await RunReaders(home: home).report(runId, maxChars: 5000);
      expect(r.truncated, isTrue);
      expect(r.text.length, lessThanOrEqualTo(5000));
      expect(r.text, startsWith('REPORTHEAD'));
      expect(r.text, contains('REPORTTAIL'));
      expect(_removedOf(r.text), greaterThan(0));
    });

    test('a review longer than 8000 but shorter than toolResultChars comes back uncut', () async {
      final text = 'REVIEWHEAD${'v' * 20000}REVIEWTAIL';
      File('$home/runs/$runId/review.md').writeAsStringSync(text);
      final r = await RunReaders(home: home).review(runId, maxChars: kDefaultToolResultChars);
      expect(r.truncated, isFalse);
      expect(r.text, contains(text));
    });

    test('a review longer than toolResultChars is cut to head plus tail', () async {
      File('$home/runs/$runId/review.md').writeAsStringSync('REVIEWHEAD${'v' * 20000}REVIEWTAIL');
      final r = await RunReaders(home: home).review(runId, maxChars: 3000);
      expect(r.truncated, isTrue);
      expect(r.text.length, lessThanOrEqualTo(3000));
      expect(r.text, contains('REVIEWHEAD'));
      expect(r.text, contains('REVIEWTAIL'));
      expect(_removedOf(r.text), greaterThan(0));
    });
  });
}
