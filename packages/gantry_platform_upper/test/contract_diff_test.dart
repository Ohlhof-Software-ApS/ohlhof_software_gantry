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
}
