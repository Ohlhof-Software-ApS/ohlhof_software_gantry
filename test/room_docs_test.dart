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

  group('doc errors', () {
    late List<String> entries;

    setUp(() {
      write('$p/proj/docs/a.md', 'DOC A');
      final bad = File('$p/proj/bad.md');
      bad.parent.createSync(recursive: true);
      bad.writeAsBytesSync([0xff, 0xfe, 0xfd]);
      entries = ['proj/missing.md', 'proj/bad.md', 'proj/docs/a.md'];
    });

    test('a missing entry yields an error rendered as [doc missing: path]', () {
      final load = loadRoomDocsChecked(entries, configRoot: cfg, roots: roots);
      expect(load.errors.map((e) => e.path), ['proj/missing.md', 'proj/bad.md']);
      expect(load.errors.first.reason, kDocNotFoundReason);
      final rendered = load.errors.first.toContextItem().render();
      expect(rendered, startsWith('[doc missing: proj/missing.md]'));
      expect(load.errors.first.toContextItem().kind, ContextKind.doc);
      final labels = [for (final i in load.contextItems) i.label];
      expect(labels, ['[doc proj/docs/a.md]', '[doc missing: proj/missing.md]', '[doc missing: proj/bad.md]']);
      expect(load.errors.first.toJson(), {'path': 'proj/missing.md', 'reason': kDocNotFoundReason});
    });

    test('an unreadable entry yields an error starting with unreadable', () {
      final load = loadRoomDocsChecked(entries, configRoot: cfg, roots: roots);
      expect(load.errors[1].reason, startsWith('unreadable'));
      expect(load.errors[1].reason.length, lessThanOrEqualTo(240));
    });

    test('a readable doc next to them loads unchanged', () {
      final load = loadRoomDocsChecked(entries, configRoot: cfg, roots: roots);
      final plain = loadRoomDocs(entries, configRoot: cfg, roots: roots);
      expect(load.docs, hasLength(1));
      expect(plain, hasLength(1));
      expect(load.docs.single.text, 'DOC A');
      expect(load.docs.single.text, plain.single.text);
      expect(load.docs.single.label, plain.single.label);
    });

    test('checkRoomDocs returns the same errors', () {
      final load = loadRoomDocsChecked(entries, configRoot: cfg, roots: roots);
      final checked = checkRoomDocs(entries, configRoot: cfg, roots: roots);
      expect([for (final e in checked) e.toJson()], [for (final e in load.errors) e.toJson()]);
    });
  });
}
