import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_upper/gantry_platform_upper.dart';
import 'package:test/test.dart';

const _barrel = 'p/packages/pkg/lib/pkg.dart';
const _a = 'p/packages/pkg/lib/src/a.dart';

const _aContent = '''
/// Class A.
class A {
  /// Creates A.
  A(this.x);

  /// The x.
  final int x;

  /// Does a thing.
  int doIt(int y) => x + y;
}

/// Class B.
class B {
  /// Runs b.
  void runB() {}
}

/// Function f.
int f(int a) => a;
''';

SourceFile _f(String path, String content) => SourceFile(path: path, content: content);

List<String> _sigs(BarrelResolution r) => [
  for (final e in r.entries)
    for (final m in e.members) m.signature,
];

BarrelResolution _resolve(List<SourceFile> files, {List<String>? unitPaths}) => resolveUnitBarrel(
  unit: 'pkg',
  unitPaths: unitPaths ?? [for (final f in files) f.path],
  files: files,
);

void main() {
  group('parseBarrelExports', () {
    test('reads show and hide, ignores comments and imports', () {
      const content = '''
// export 'src/old.dart';
/* export 'src/blocked.dart'; */
import 'package:x/x.dart';
export 'src/a.dart'
    show A, B;
export "src/b.dart" hide C;
''';
      final exports = parseBarrelExports(content);
      expect(exports, hasLength(2));
      expect(exports[0].uri, 'src/a.dart');
      expect(exports[0].show, {'A', 'B'});
      expect(exports[0].hide, isEmpty);
      expect(exports[1].uri, 'src/b.dart');
      expect(exports[1].show, isNull);
      expect(exports[1].hide, {'C'});
      expect(exports[0].allows('A'), isTrue);
      expect(exports[0].allows('Z'), isFalse);
      expect(exports[1].allows('C'), isFalse);
      expect(exports[1].allows('Z'), isTrue);
    });

    test('multiple show combinators intersect, conditional exports take the first uri', () {
      final exports = parseBarrelExports("export 'a.dart' if (dart.library.io) 'b.dart' show A, B show B, C hide D;");
      expect(exports.single.uri, 'a.dart');
      expect(exports.single.show, {'B'});
      expect(exports.single.hide, {'D'});
    });
  });

  group('packageDirOf', () {
    test('package paths give the package folder, others null', () {
      expect(packageDirOf('p/packages/pkg/lib/x.dart'), 'p/packages/pkg');
      expect(packageDirOf('p/lib/x.dart'), isNull);
      expect(packageDirOf('p/packages/pkg'), isNull);
    });
  });

  group('resolveUnitBarrel', () {
    test('show keeps only the shown class with its members', () {
      final r = _resolve([_f(_barrel, "export 'src/a.dart' show A;\n"), _f(_a, _aContent)]);
      expect(r.kind, BarrelResolutionKind.resolved);
      expect(r.barrelPath, _barrel);
      final sigs = _sigs(r);
      expect(sigs, containsAll(['class A', 'A(this.x)', 'final int x', 'int doIt(int y)']));
      expect(sigs, isNot(contains('class B')));
      expect(sigs, isNot(contains('void runB()')));
      expect(sigs, isNot(contains('int f(int a)')));
      expect(r.exportedNames[_a], {'A'});
      expect(r.warning, isNull);
    });

    test('hide drops the hidden class and its members', () {
      final r = _resolve([_f(_barrel, "export 'src/a.dart' hide B;\n"), _f(_a, _aContent)]);
      expect(r.isResolved, isTrue);
      final sigs = _sigs(r);
      expect(sigs, containsAll(['class A', 'int doIt(int y)', 'int f(int a)']));
      expect(sigs, isNot(contains('class B')));
      expect(sigs, isNot(contains('void runB()')));
      expect(r.exportedNames[_a], {'A', 'f'});
    });

    test('nested relative exports apply every filter on the chain', () {
      const c = '''
/// Class C.
class C {
  /// C method.
  void cMethod() {}
}

/// Class D.
class D {
  /// D method.
  void dMethod() {}
}
''';
      final r = _resolve([
        _f(_barrel, "export 'src/inner.dart';\n"),
        _f('p/packages/pkg/lib/src/inner.dart', "export 'deep/c.dart' show C;\n"),
        _f('p/packages/pkg/lib/src/deep/c.dart', c),
      ]);
      expect(r.isResolved, isTrue);
      final sigs = _sigs(r);
      expect(sigs, containsAll(['class C', 'void cMethod()']));
      expect(sigs, isNot(contains('class D')));
      expect(sigs, isNot(contains('void dMethod()')));
      expect(r.exportedNames['p/packages/pkg/lib/src/deep/c.dart'], {'C'});
      expect(r.exportedNames['p/packages/pkg/lib/src/inner.dart'], isEmpty);
    });

    test('a top-level function after a class is no class member', () {
      const k = '''
/// Class K.
class K {
  /// K method.
  void kMethod() {}
}

/// Top function.
int topFn(int a) => a;
''';
      final onlyFn = _resolve([_f(_barrel, "export 'src/a.dart' show topFn;\n"), _f(_a, k)]);
      expect(_sigs(onlyFn), ['int topFn(int a)']);
      expect(onlyFn.exportedNames[_a], {'topFn'});
      final onlyK = _resolve([_f(_barrel, "export 'src/a.dart' show K;\n"), _f(_a, k)]);
      expect(_sigs(onlyK), ['class K', 'void kMethod()']);
    });

    test('members of a private class never leak into the previous public class', () {
      const content = '''
/// Class A.
class A {
  /// A method.
  void aMethod() {}
}

class _Hidden {
  /// Hidden method.
  void hiddenMethod() {}
}
''';
      final r = _resolve([_f(_barrel, "export 'src/a.dart';\n"), _f(_a, content)]);
      expect(_sigs(r), ['class A', 'void aMethod()']);
    });

    test('a unit under p/lib is notPackage without warning', () {
      final r = resolveUnitBarrel(
        unit: 'app',
        unitPaths: const ['p/lib/x.dart'],
        files: [_f('p/lib/x.dart', 'class X {}\n')],
      );
      expect(r.kind, BarrelResolutionKind.notPackage);
      expect(r.warning, isNull);
      expect(r.entries, isEmpty);
    });
  });

  group('fallbacks', () {
    final main = _f('p/lib/main.dart', '/// Main.\nclass Main {}\n');

    void expectFallback(List<SourceFile> files, List<String> unitPaths, String warningPart) {
      final r = resolveUnitBarrel(unit: 'pkg', unitPaths: unitPaths, files: files);
      expect(r.kind, BarrelResolutionKind.fallback);
      expect(r.warning, isNotNull);
      expect(r.warning, contains(warningPart));
      final map = SurfaceExtractor.buildMap(files);
      final surface = renderOtherUnitsSurface(
        map: map,
        files: files,
        unitPaths: const ['p/lib/main.dart'],
        otherUnits: {'pkg': unitPaths},
      );
      final full = map.render(excludePaths: {'p/lib/main.dart'});
      expect(surface.text, full);
      expect(surface.text, isNotEmpty);
      expect(surface.warnings, contains(r.warning));
      expect(surface.barrelUnits, isEmpty);
    }

    test('files outside the package folder', () {
      final files = [
        _f(_barrel, "export 'src/a.dart';\n"),
        _f(_a, _aContent),
        _f('p/test/x_test.dart', 'void main() {}\n'),
        main,
      ];
      expectFallback(files, [_barrel, _a, 'p/test/x_test.dart'], 'files outside p/packages/pkg/');
    });

    test('a missing barrel', () {
      final files = [_f(_a, _aContent), main];
      expectFallback(files, [_a], 'missing');
    });

    test('a barrel exporting a nonexistent file', () {
      final files = [_f(_barrel, "export 'src/missing.dart';\n"), _f(_a, _aContent), main];
      expectFallback(files, [_barrel, _a], "cannot resolve export 'src/missing.dart'");
    });
  });

  group('renderOtherUnitsSurface', () {
    test('package unit from its barrel, non-package unit in full, reviewed unit excluded', () {
      final files = [
        _f(_barrel, "export 'src/a.dart' show A;\n"),
        _f(_a, _aContent),
        _f('p/lib/app.dart', '/// App.\nclass App {\n  /// Runs the app.\n  void run() {}\n}\n'),
        _f('p/lib/main.dart', '/// Main.\nclass Main {}\n'),
      ];
      final map = SurfaceExtractor.buildMap(files);
      final s = renderOtherUnitsSurface(
        map: map,
        files: files,
        unitPaths: const ['p/lib/main.dart'],
        otherUnits: {
          'pkg': [_barrel, _a],
          'app': ['p/lib/app.dart'],
        },
      );
      expect(s.barrelUnits, ['pkg']);
      expect(s.warnings, isEmpty);
      expect(s.text, contains('— class A\n'));
      expect(s.text, contains('— int doIt(int y)\n'));
      expect(s.text, isNot(contains('— class B\n')));
      expect(s.text, isNot(contains('int f(int a)')));
      expect(s.text, contains('— class App\n'));
      expect(s.text, contains('— void run()\n'));
      expect(s.text, isNot(contains('## p/lib/main.dart')));
      expect(s.chars, s.text.length);
      expect(s.text, isNot(map.render(excludePaths: {'p/lib/main.dart'})));
    });
  });
}
