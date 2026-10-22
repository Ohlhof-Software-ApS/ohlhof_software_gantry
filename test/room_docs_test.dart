import 'dart:io';

import 'package:ohlhof_software_gantry/src/room/context_assembler.dart';
import 'package:ohlhof_software_gantry/src/room/path_roots.dart';
import 'package:ohlhof_software_gantry/src/room/room_docs.dart';
import 'package:test/test.dart';

void main() {
  late Directory tmp;
  late Directory outside;
  late String p;
  late String cfg;
  late PathRoots roots;

  void write(String abs, String content) {
    final f = File(abs);
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(content);
  }

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_room_docs_');
    outside = Directory.systemTemp.createTempSync('gantry_room_docs_out_');
    p = tmp.resolveSymbolicLinksSync();
    cfg = '$p/cfg';
    Directory(cfg).createSync(recursive: true);
    roots = PathRoots([p]);
  });

  tearDown(() {
    tmp.deleteSync(recursive: true);
    outside.deleteSync(recursive: true);
  });

  test('an absolute doc inside the read roots loads with its label and full text', () {
    write('$p/proj/docs/a.md', 'DOC A');
    final entry = '$p/proj/docs/a.md';
    final docs = loadRoomDocs([entry], configRoot: cfg, roots: roots);
    expect(docs, hasLength(1));
    expect(docs.single.label, '[doc $entry]');
    expect(docs.single.text, 'DOC A');
    expect(docs.single.truncated, isFalse);
    final item = docs.single.toContextItem();
    expect(item.kind, ContextKind.doc);
    expect(item.render(), '[doc $entry]\nDOC A');
  });

  test('a relative doc resolves against the projects root', () {
    write('$p/proj/docs/a.md', 'DOC A');
    final docs = loadRoomDocs(['proj/docs/a.md'], configRoot: cfg, roots: roots);
    expect(docs.single.label, '[doc proj/docs/a.md]');
    expect(docs.single.text, 'DOC A');
  });

  test('a doc outside the read roots and a missing doc are skipped', () {
    final out = '${outside.resolveSymbolicLinksSync()}/secret.md';
    write(out, 'SECRET');
    write('$p/proj/docs/a.md', 'DOC A');
    final docs = loadRoomDocs([out, '$p/missing.md', 'proj/docs/a.md'], configRoot: cfg, roots: roots);
    expect(docs.map((d) => d.text), ['DOC A']);
    expect(docs.any((d) => d.text.contains('SECRET')), isFalse);
  });

  test('docs over the token budget are truncated with a visible marker', () {
    write('$p/proj/big.md', 'x' * 200);
    write('$p/proj/next.md', 'NEXT DOC');
    final docs = loadRoomDocs(['proj/big.md', 'proj/next.md'], configRoot: cfg, roots: roots, budgetTokens: 10);
    expect(docs, hasLength(2));
    final first = docs.first;
    expect(first.truncated, isTrue);
    expect(first.text, contains(kDocTruncationMarker));
    final before = first.text.substring(0, first.text.indexOf(kDocTruncationMarker));
    expect(before.trimRight().length, lessThanOrEqualTo(40));
    expect(docs[1].truncated, isTrue);
    expect(docs[1].text, kDocTruncationMarker);
  });

  test('existing room/x.md entries still resolve against the config root', () {
    write('$cfg/room/x.md', 'ROOM DOC');
    final docs = loadRoomDocs(['room/x.md'], configRoot: cfg, roots: roots);
    expect(docs.single.label, '[doc room/x.md]');
    expect(docs.single.text, 'ROOM DOC');
  });
}
