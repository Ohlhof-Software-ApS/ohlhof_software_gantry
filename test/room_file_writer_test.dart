@TestOn('mac-os || linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:ohlhof_software_gantry/src/room/path_roots.dart';
import 'package:ohlhof_software_gantry/src/room/room_file_writer.dart';
import 'package:test/test.dart';

Matcher _denied([String? needle]) => throwsA(
  needle == null
      ? isA<RoomToolDenied>()
      : isA<RoomToolDenied>().having((e) => e.reason, 'reason', contains(needle)),
);

void main() {
  late Directory tmp;
  late Directory outside;
  late String cfg;
  late RoomFileWriter writer;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_room_writer_');
    outside = Directory.systemTemp.createTempSync('gantry_room_writer_out_');
    cfg = tmp.resolveSymbolicLinksSync();
    for (final d in ['workspaces', 'room', 'tmp']) {
      Directory('$cfg/$d').createSync(recursive: true);
    }
    writer = RoomFileWriter(configRoot: cfg);
  });

  tearDown(() {
    tmp.deleteSync(recursive: true);
    outside.deleteSync(recursive: true);
  });

  test('defaultRoomWriteRoots yields the four roots', () {
    expect(defaultRoomWriteRoots('/cfg/'), ['/cfg/workspaces', '/cfg/room', '/cfg/stacks', '/cfg/tmp']);
    expect(writer.writeRoots, hasLength(4));
  });

  test('isAbsoluteRoomPath accepts only paths starting with a slash', () {
    expect(isAbsoluteRoomPath('/a/b'), isTrue);
    expect(isAbsoluteRoomPath('  /a  '), isTrue);
    expect(isAbsoluteRoomPath('~/x'), isFalse);
    expect(isAbsoluteRoomPath('./x'), isFalse);
    expect(isAbsoluteRoomPath('x/y'), isFalse);
    expect(isAbsoluteRoomPath(''), isFalse);
    expect(isAbsoluteRoomPath('   '), isFalse);
  });

  test('a relative path is refused as ambiguous', () {
    expect(() => writer.resolveTarget('a.txt'), _denied('location is ambiguous'));
    expect(() => writer.resolveTarget('room/a.txt'), _denied('location is ambiguous'));
    expect(() => writer.prepare('room/a.txt', 'x'), _denied('location is ambiguous'));
  });

  test('an absolute path inside a write root resolves', () {
    expect(writer.resolveTarget('$cfg/room/a.txt'), '$cfg/room/a.txt');
  });

  test("paths with '..' are refused explicitly", () {
    expect(() => writer.prepare('$cfg/room/../machine/x.yaml', 'x'), _denied('..'));
    expect(() => writer.prepare('$cfg/room/../room/x.md', 'x'), _denied('..'));
  });

  test('paths outside the roots, ~, empty, dot segments and the root itself are refused', () {
    expect(() => writer.prepare('$cfg/machine/machine.yaml', 'x'), _denied('outside the write roots'));
    expect(() => writer.prepare('/etc/passwd', 'x'), _denied('outside the write roots'));
    expect(() => writer.prepare('~/x', 'x'), _denied());
    expect(() => writer.prepare('  ', 'x'), _denied());
    expect(() => writer.prepare('$cfg/room/.env', 'x'), _denied());
    expect(() => writer.prepare('$cfg/room', 'x'), _denied());
  });

  test('a symlink inside a root pointing outside is refused', () async {
    Link('$cfg/room/out').createSync(outside.resolveSymbolicLinksSync());
    expect(() => writer.prepare('$cfg/room/out/x.txt', 'x'), _denied());
    await expectLater(writer.write('$cfg/room/out/x.txt', 'x'), _denied());
    expect(File('${outside.path}/x.txt').existsSync(), isFalse);
  });

  test('a new file is marked new with a /dev/null diff and the utf8 byte count', () {
    const content = 'hello\nwörld\n';
    final plan = writer.prepare('$cfg/room/new.md', content);
    expect(plan.isNewFile, isTrue);
    expect(plan.unchanged, isFalse);
    expect(plan.path, '$cfg/room/new.md');
    expect(plan.diff, startsWith('--- /dev/null'));
    expect(plan.diff, contains('+hello'));
    expect(plan.diff, contains('+wörld'));
    expect(plan.byteCount, utf8.encode(content).length);
    expect(plan.byteCount, isNot(content.length));
    expect(File('$cfg/room/new.md').existsSync(), isFalse);
  });

  test('an existing file yields a unified diff with context', () {
    final old = [for (var i = 1; i <= 10; i++) i == 5 ? 'old5' : 'line$i'].join('\n');
    File('$cfg/room/notes.md').writeAsStringSync('$old\n');
    final updated = [for (var i = 1; i <= 10; i++) i == 5 ? 'new5' : 'line$i'].join('\n');
    final plan = writer.prepare('$cfg/room/notes.md', '$updated\n');
    expect(plan.isNewFile, isFalse);
    expect(plan.diff, contains('--- a/room/notes.md'));
    expect(plan.diff, contains('+++ b/room/notes.md'));
    expect(plan.diff, contains('@@ -2,7 +2,7 @@'));
    expect(plan.diff, contains('-old5'));
    expect(plan.diff, contains('+new5'));
    expect(plan.diff, contains(' line4'));
    expect(plan.diff, contains(' line6'));
  });

  test('identical content is unchanged with an empty diff', () {
    File('$cfg/room/same.md').writeAsStringSync('a\nb\n');
    final plan = writer.prepare('$cfg/room/same.md', 'a\nb\n');
    expect(plan.unchanged, isTrue);
    expect(plan.diff, isEmpty);
  });

  test('write creates parents atomically and leaves no temp file', () async {
    final r = await writer.write('$cfg/workspaces/ws/deep/a.txt', 'exact content');
    expect(File('$cfg/workspaces/ws/deep/a.txt').readAsStringSync(), 'exact content');
    expect(r.isNewFile, isTrue);
    final names = [for (final e in Directory('$cfg/workspaces/ws/deep').listSync()) e.path];
    expect(names.any((n) => n.contains('gantry-tmp')), isFalse);
  });

  test('write is byte-exact (CRLF, unicode, no trailing newline)', () async {
    const content = 'a\r\nünïcødé ✓\r\nend';
    final r = await writer.write('$cfg/tmp/exact.txt', content);
    expect(File('$cfg/tmp/exact.txt').readAsBytesSync(), utf8.encode(content));
    expect(r.byteCount, utf8.encode(content).length);
  });

  test('an overwrite reports the byte count and isNewFile false', () async {
    File('$cfg/tmp/o.txt').writeAsStringSync('before\n');
    final r = await writer.write('$cfg/tmp/o.txt', 'after ø\n');
    expect(r.isNewFile, isFalse);
    expect(r.byteCount, utf8.encode('after ø\n').length);
    expect(r.diff, contains('-before'));
    expect(r.toJson()['path'], '$cfg/tmp/o.txt');
  });

  test('redaction applies to the diff but not to the file on disk', () async {
    final redacting = RoomFileWriter(
      configRoot: cfg,
      redact: (t) => t.replaceAll('SECRETVALUE1', '[redacted]'),
    );
    final plan = redacting.prepare('$cfg/room/s.txt', 'key=SECRETVALUE1\n');
    expect(plan.diff, contains('[redacted]'));
    expect(plan.diff, isNot(contains('SECRETVALUE1')));
    final r = await redacting.write('$cfg/room/s.txt', 'key=SECRETVALUE1\n');
    expect(r.diff, contains('[redacted]'));
    expect(r.diff, isNot(contains('SECRETVALUE1')));
    expect(File('$cfg/room/s.txt').readAsStringSync(), 'key=SECRETVALUE1\n');
  });

  test('unifiedDiff returns empty for equal texts', () {
    expect(unifiedDiff('a\n', 'a\n', 'x'), '');
  });
}
