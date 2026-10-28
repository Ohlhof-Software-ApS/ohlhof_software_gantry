import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_upper/gantry_platform_upper.dart';
import 'package:test/test.dart';

const _base = '''
/// Greets people.
class Greeter {
  /// Creates a greeter.
  Greeter(this.prefix);

  /// The prefix.
  final String prefix;

  /// Greets [name].
  String greet(String name) => '\$prefix \$name';

  /// Says goodbye.
  String farewell(String name) {
    return 'Bye \$name';
  }
}

/// Adds two numbers.
int add(int a, int b) => a + b;
''';

String _without(String s, String part) => s.replaceFirst(part, '');

const _farewell = '''
  /// Says goodbye.
  String farewell(String name) {
    return 'Bye \$name';
  }
''';

SourceFile _f(String content, {String path = 'p/lib/a.dart'}) => SourceFile(path: path, content: content);

const _barrelPath = 'p/packages/pkg/lib/pkg.dart';
const _aPath = 'p/packages/pkg/lib/src/a.dart';
const _bPath = 'p/packages/pkg/lib/src/b.dart';
const _cPath = 'p/packages/pkg/lib/src/c.dart';

const _barrel = '''
export 'src/a.dart' show Alpha;
export 'src/b.dart' hide Hidden;
''';

const _a = '''
/// Alpha.
class Alpha {
  /// Runs.
  void run(int x) {}
}

/// Internal.
class Internal {
  /// Works.
  void work(int x) {}
}
''';

const _b = '''
/// Beta.
class Beta {
  /// Goes.
  void go(int x) {}
}

/// Hidden.
class Hidden {
  /// Secret.
  void secret(int x) {}
}

/// Helps.
int helper(int x) => x;
''';

const _c = '''
/// Gamma.
class Gamma {
  /// Hidden work.
  void hidden(int x) {}
}
''';

List<SourceFile> _pkg({String barrel = _barrel, String a = _a, String b = _b, String c = _c, bool withBarrel = true}) => [
  if (withBarrel) _f(barrel, path: _barrelPath),
  _f(a, path: _aPath),
  _f(b, path: _bPath),
  _f(c, path: _cPath),
];

FileContractDiff? _fileOf(UnitContractDiff d, String path) {
  for (final f in d.files) {
    if (f.path == path) return f;
  }
  return null;
}

void main() {
  test('a removed public method appears as removed', () {
    final d = diffFileContract(
      path: 'p/lib/a.dart',
      base: _f(_base),
      head: _f(_without(_base, _farewell)),
    );
    expect(d.removed, hasLength(1));
    expect(d.removed.single, contains('farewell('));
    expect(d.added, isEmpty);
    expect(d.changed, isEmpty);
  });

  test('a changed signature appears as changed', () {
    final head = _base.replaceFirst('int add(int a, int b) => a + b;', 'int add(int a, int b, int c) => a + b + c;');
    final d = diffFileContract(path: 'p/lib/a.dart', base: _f(_base), head: _f(head));
    expect(d.changed, hasLength(1));
    expect(d.changed.single.before, contains('add(int a, int b)'));
    expect(d.changed.single.after, contains('add(int a, int b, int c)'));
    expect(d.added, isEmpty);
    expect(d.removed, isEmpty);
  });

  test('an unchanged file and a doc or body only edit give an empty diff', () {
    expect(diffFileContract(path: 'p/lib/a.dart', base: _f(_base), head: _f(_base)).isEmpty, isTrue);
    final edited = _base
        .replaceFirst('/// Greets [name].', '/// Greets a person warmly.')
        .replaceFirst("return 'Bye \$name';", "return 'Goodbye \$name!';");
    expect(edited, isNot(_base));
    final d = diffFileContract(path: 'p/lib/a.dart', base: _f(_base), head: _f(edited));
    expect(d.isEmpty, isTrue, reason: '${d.toJson()}');
  });

  test('a file missing at base is all added, missing at head all removed', () {
    final added = diffFileContract(path: 'p/lib/a.dart', head: _f(_base));
    expect(added.added, isNotEmpty);
    expect(added.removed, isEmpty);
    expect(added.changed, isEmpty);
    final removed = diffFileContract(path: 'p/lib/a.dart', base: _f(_base));
    expect(removed.removed, isNotEmpty);
    expect(removed.added, isEmpty);
    expect(diffFileContract(path: 'p/lib/a.dart').isEmpty, isTrue);
  });

  test('computeUnitContractDiff keeps only changed files and has the JSON shape', () {
    final changedHead = _base.replaceFirst('int add(int a, int b)', 'int add(int a, int b, int c)');
    final unit = computeUnitContractDiff(
      project: 'p',
      unit: 'core',
      baseFiles: [_f(_base), _f(_base, path: 'p/lib/b.dart')],
      headFiles: [_f(_base), _f(changedHead, path: 'p/lib/b.dart')],
    );
    expect(unit.files.map((f) => f.path), ['p/lib/b.dart']);
    expect(unit.label, 'p/core');
    expect(unit.isEmpty, isFalse);
    final json = unit.toJson();
    expect(json.keys, containsAll(['project', 'unit', 'files']));
    final file = (json['files'] as List).single as Map;
    expect(file.keys, containsAll(['path', 'added', 'removed', 'changed']));
    final change = (file['changed'] as List).single as Map;
    expect(change.keys, containsAll(['before', 'after']));
    final all = contractDiffJson([unit, const UnitContractDiff(project: 'p', unit: 'cli')]);
    expect(all.keys, contains('units'));
    expect(all['units'] as List, hasLength(2));
  });

  test('contractDiffPromptBlock: empty, one changed unit, truncation', () {
    expect(contractDiffPromptBlock(const []), '');
    expect(contractDiffPromptBlock([const UnitContractDiff(project: 'p', unit: 'x')]), '');
    const unit = UnitContractDiff(
      project: 'p',
      unit: 'core',
      files: [
        FileContractDiff(
          path: 'p/lib/a.dart',
          changed: [ContractChange(before: 'int add(int a, int b)', after: 'int add(int a, int b, int c)')],
        ),
      ],
    );
    final block = contractDiffPromptBlock([unit, const UnitContractDiff(project: 'p', unit: 'empty')]);
    expect(block, startsWith(kContractDiffBlockHeading));
    expect(block, contains('p/core'));
    expect(block, contains('add(int a, int b, int c)'));
    expect(block, isNot(contains('p/empty')));

    final big = UnitContractDiff(
      project: 'p',
      unit: 'core',
      files: [
        FileContractDiff(path: 'p/lib/a.dart', added: [for (var i = 0; i < 30; i++) 'int f$i(int value)']),
      ],
    );
    final cut = contractDiffPromptBlock([big], maxChars: 120);
    expect(cut, endsWith(kContractDiffTruncatedMarker));
    expect(cut.length, lessThanOrEqualTo(120));
  });

  test('renderContractDiffSection lists units and marks unchanged ones', () {
    final md = renderContractDiffSection([const UnitContractDiff(project: 'p', unit: '')]);
    expect(md, contains(kContractDiffSectionHeading));
    expect(md, contains('### p'));
    expect(md, contains('no public surface change'));
    expect(renderContractDiffSection(const []), contains('no touched units'));
  });

  group('computed flag', () {
    test('a not computed unit renders (not computed) with its reason and computed false in JSON', () {
      const d = UnitContractDiff.notComputed(project: 'p', unit: 'u', reason: 'no base snapshot');
      final md = renderContractDiffSection([d]);
      expect(md, contains('### p/u'));
      expect(md, contains('(not computed) - no base snapshot'));
      expect(md, isNot(contains('no public surface change')));
      expect(md, isNot(contains('(no changes)')));
      final units = contractDiffJson([d])['units'] as List;
      final entry = units.single as Map;
      expect(entry['computed'], isFalse);
      expect(entry['reason'], 'no base snapshot');
      expect(entry['files'], isEmpty);
    });

    test('a not computed unit without a reason renders (not computed) only', () {
      const d = UnitContractDiff.notComputed(project: 'p', unit: 'u');
      expect(renderContractDiffSection([d]), contains('(not computed)\n'));
      expect((d.toJson()).containsKey('reason'), isFalse);
    });

    test('a computed empty unit keeps the no-change wording and computed true in JSON', () {
      const d = UnitContractDiff(project: 'p', unit: 'u');
      final md = renderContractDiffSection([d]);
      expect(md, contains('no public surface change'));
      expect(md, isNot(contains('(not computed)')));
      final entry = (contractDiffJson([d])['units'] as List).single as Map;
      expect(entry['computed'], isTrue);
      expect(entry.containsKey('reason'), isFalse);
    });

    test('defaults and prompt block', () {
      const computed = UnitContractDiff(project: 'p', unit: 'u');
      expect(computed.computed, isTrue);
      expect(computed.hasChanges, isFalse);
      const notComputed = UnitContractDiff.notComputed(project: 'p', unit: 'u', reason: 'error: x');
      expect(notComputed.computed, isFalse);
      expect(notComputed.isEmpty, isTrue);
      expect(notComputed.hasChanges, isFalse);
      expect(contractDiffPromptBlock([notComputed]), '');
    });
  });

  group('barrel filter', () {
    test('a change only in non-exported declarations gives an empty unit diff', () {
      final headA = _a.replaceFirst('void work(int x) {}', 'void work(int x, int y) {}');
      final headB = _b.replaceFirst('void secret(int x) {}', 'void secret(int x, int y) {}');
      final headC = _c.replaceFirst('void hidden(int x) {}', 'void hidden(int x, int y) {}');
      final base = _pkg();
      final head = _pkg(a: headA, b: headB, c: headC);
      final filtered = computeUnitContractDiff(
        project: 'p',
        unit: 'pkg',
        baseFiles: base,
        headFiles: head,
        barrelPath: _barrelPath,
      );
      expect(filtered.isEmpty, isTrue, reason: '${filtered.toJson()}');
      final unfiltered = computeUnitContractDiff(project: 'p', unit: 'pkg', baseFiles: base, headFiles: head);
      expect(unfiltered.isEmpty, isFalse);
      expect(unfiltered.files, hasLength(3));
    });

    test('added, removed and changed exported declarations are reported through show and hide', () {
      final headA = _a.replaceFirst('  void run(int x) {}\n', '  void run(int x) {}\n\n  /// Stops.\n  void stop() {}\n');
      final headB = _b
          .replaceFirst('/// Helps.\nint helper(int x) => x;\n', '')
          .replaceFirst('void go(int x) {}', 'void go(int x, int y) {}');
      final d = computeUnitContractDiff(
        project: 'p',
        unit: 'pkg',
        baseFiles: _pkg(),
        headFiles: _pkg(a: headA, b: headB),
        barrelPath: _barrelPath,
      );
      final a = _fileOf(d, _aPath);
      final b = _fileOf(d, _bPath);
      expect(a, isNotNull);
      expect(a!.added, hasLength(1));
      expect(a.added.single, contains('stop('));
      expect(a.removed, isEmpty);
      expect(a.changed, isEmpty);
      expect(b, isNotNull);
      expect(b!.removed, hasLength(1));
      expect(b.removed.single, contains('helper('));
      expect(b.added, isEmpty);
      expect(b.changed, hasLength(1));
      expect(b.changed.single.before, contains('go(int x)'));
      expect(b.changed.single.after, contains('go(int x, int y)'));
      expect(_fileOf(d, _cPath), isNull);
    });

    test('a package self-URI export resolves like the relative form', () {
      const barrel = "export 'package:pkg/src/b.dart' show Beta;\n";
      final headB = _b
          .replaceFirst('void go(int x) {}', 'void go(int x, int y) {}')
          .replaceFirst('void secret(int x) {}', 'void secret(int x, int y) {}')
          .replaceFirst('int helper(int x) => x;', 'int helper(int x, int y) => x;');
      final d = computeUnitContractDiff(
        project: 'p',
        unit: 'pkg',
        baseFiles: _pkg(barrel: barrel),
        headFiles: _pkg(barrel: barrel, b: headB),
        barrelPath: _barrelPath,
      );
      expect(d.files.map((f) => f.path), [_bPath]);
      final b = d.files.single;
      expect(b.changed, hasLength(1));
      expect(b.changed.single.after, contains('go(int x, int y)'));
      expect(b.added, isEmpty);
      expect(b.removed, isEmpty);
    });

    test('a new package lists all exported head declarations as added', () {
      final d = computeUnitContractDiff(
        project: 'p',
        unit: 'pkg',
        baseFiles: const [],
        headFiles: _pkg(),
        barrelPath: _barrelPath,
      );
      final a = _fileOf(d, _aPath)!;
      expect(a.added.any((s) => s.contains('class Alpha')), isTrue);
      expect(a.added.any((s) => s.contains('run(')), isTrue);
      expect(a.added.any((s) => s.contains('Internal') || s.contains('work(')), isFalse);
      final b = _fileOf(d, _bPath)!;
      expect(b.added.any((s) => s.contains('class Beta')), isTrue);
      expect(b.added.any((s) => s.contains('helper(')), isTrue);
      expect(b.added.any((s) => s.contains('Hidden') || s.contains('secret(')), isFalse);
      expect(_fileOf(d, _cPath), isNull);
    });

    test('a barrel missing at head falls back to the unfiltered diff', () {
      final headA = _a.replaceFirst('void work(int x) {}', 'void work(int x, int y) {}');
      final base = _pkg();
      final head = _pkg(a: headA, withBarrel: false);
      final filtered = computeUnitContractDiff(
        project: 'p',
        unit: 'pkg',
        baseFiles: base,
        headFiles: head,
        barrelPath: _barrelPath,
      );
      final unfiltered = computeUnitContractDiff(project: 'p', unit: 'pkg', baseFiles: base, headFiles: head);
      expect(filtered.isEmpty, isFalse);
      expect(filtered.toJson(), equals(unfiltered.toJson()));
    });

    test('barrelExportedNames resolves show and hide per source file', () {
      final names = barrelExportedNames(_barrelPath, _pkg());
      expect(names, isNotNull);
      expect(names![_aPath], equals({'Alpha'}));
      expect(names[_bPath], equals({'Beta', 'helper'}));
      expect(names.containsKey(_cPath), isFalse);
      expect(barrelExportedNames(_barrelPath, _pkg(withBarrel: false)), isNull);
    });
  });
}
