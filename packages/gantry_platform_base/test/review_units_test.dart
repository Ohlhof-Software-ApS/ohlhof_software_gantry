import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:test/test.dart';

ProjectSpec _project(List<ReviewUnitSpec> units) =>
    ProjectSpec(name: 'p', repo: '/tmp/p', stack: 'dart', units: units);

const _a = ReviewUnitSpec(name: 'a', paths: ['lib/src/a/**']);
const _b = ReviewUnitSpec(name: 'b', paths: ['lib/src/b/**']);

List<ReviewUnitSpec> _parse(Object? raw, List<ValidationIssue> issues) =>
    ReviewUnitSpec.parseList(raw, file: 'workspace.yaml', keyPath: 'projects[0].units', issues: issues);

Map<String, dynamic> _workspace(Object? units) => {
  'gantry': 0,
  'workspace': 'w',
  'projects': [
    {
      'name': 'p',
      'repo': '/tmp/p',
      'stack': 'dart',
      'scopes': {
        'write': ['lib', 'test'],
      },
      'units': ?units,
    },
  ],
};

void main() {
  test('a project without units has one implicit unit covering every path', () {
    final m = computeUnitMembership(_project(const []), ['lib/x.dart', 'README.md', 'test/x_test.dart']);
    expect(m.declared, isFalse);
    expect(m.unitNames, [kWholeProjectUnitName]);
    expect(m.filesOf(kWholeProjectUnitName), ['README.md', 'lib/x.dart', 'test/x_test.dart']);
    expect(m.hasOverlaps, isFalse);
    expect(m.restFiles, isEmpty);
  });

  test('two declared units: files land in their unit, unmatched files in rest (last)', () {
    final m = computeUnitMembership(_project(const [_a, _b]), [
      'lib/src/a/x.dart',
      'lib/src/b/y.dart',
      'README.md',
      'bin/m.dart',
    ]);
    expect(m.declared, isTrue);
    expect(m.unitNames, ['a', 'b', kRestUnitName]);
    expect(m.filesOf('a'), ['lib/src/a/x.dart']);
    expect(m.filesOf('b'), ['lib/src/b/y.dart']);
    expect(m.restFiles, ['README.md', 'bin/m.dart']);
    expect(m.unitOf('lib/src/a/x.dart'), 'a');
    expect(m.unitOf('lib/src/b/y.dart'), 'b');
    expect(m.unitOf('README.md'), kRestUnitName);
    expect(m.unitOf('nope.dart'), isNull);
    expect(m.filesOf('unknown'), isEmpty);
    expect(m.hasOverlaps, isFalse);
  });

  test('declared units keep empty buckets and no rest when everything matches', () {
    final m = computeUnitMembership(_project(const [_a, _b]), ['lib/src/a/x.dart']);
    expect(m.unitNames, ['a', 'b']);
    expect(m.filesOf('b'), isEmpty);
  });

  test('a file matched by two units is an overlap naming the file and both units', () {
    final project = _project(const [
      ReviewUnitSpec(name: 'a', paths: ['lib/**']),
      ReviewUnitSpec(name: 'b', paths: ['lib/src/**']),
    ]);
    final m = computeUnitMembership(project, ['lib/src/z.dart']);
    expect(m.overlaps, hasLength(1));
    final o = m.overlaps.single;
    expect(o.path, 'lib/src/z.dart');
    expect(o.first, 'a');
    expect(o.second, 'b');
    expect(o.message, contains('lib/src/z.dart'));
    expect(o.message, contains("'a'"));
    expect(o.message, contains("'b'"));
    expect(m.unitOf('lib/src/z.dart'), 'a');
    final issues = m.issues('workspace.yaml', 'projects[0].units');
    expect(issues, hasLength(1));
    expect(issues.single.isError, isTrue);
    expect(issues.single.message, o.message);
  });

  test('prefixed mode considers only the project paths and keeps the prefix', () {
    final m = computeUnitMembership(_project(const [_a]), ['p/lib/src/a/x.dart', 'q/lib/x.dart'], prefixed: true);
    expect(m.filesOf('a'), ['p/lib/src/a/x.dart']);
    expect(m.restFiles, isEmpty);
    expect(m.unitOf('p/lib/src/a/x.dart'), 'a');
  });

  group('parseList', () {
    test('a valid list parses in declaration order', () {
      final issues = <ValidationIssue>[];
      final units = _parse([
        {
          'name': 'core',
          'paths': ['lib/src/a/**', 'lib/*.dart'],
        },
        {
          'name': 'tests',
          'paths': ['test/**'],
        },
      ], issues);
      expect(issues.where((i) => i.isError), isEmpty);
      expect(units.map((u) => u.name), ['core', 'tests']);
      expect(units.first.paths, ['lib/src/a/**', 'lib/*.dart']);
      expect(units.first.keyPath, 'projects[0].units[0]');
      expect(units.first.matches('lib/main.dart'), isTrue);
      expect(units.last.matches('test/x_test.dart'), isTrue);
      expect(_parse(null, issues), isEmpty);
    });

    test('a non-list is an error', () {
      final issues = <ValidationIssue>[];
      expect(_parse('core', issues), isEmpty);
      expect(issues.single.isError, isTrue);
    });

    test('a bad name is an error', () {
      final issues = <ValidationIssue>[];
      final units = _parse([
        {
          'name': 'A b!',
          'paths': ['lib/**'],
        },
      ], issues);
      expect(units, isEmpty);
      expect(issues.any((i) => i.isError && i.keyPath == 'projects[0].units[0].name'), isTrue);
    });

    test('a reserved name is an error', () {
      final issues = <ValidationIssue>[];
      final units = _parse([
        {
          'name': 'rest',
          'paths': ['lib/**'],
        },
      ], issues);
      expect(units, isEmpty);
      expect(issues.any((i) => i.isError && i.message.contains('reserved')), isTrue);
    });

    test('a duplicate unit name is an error', () {
      final issues = <ValidationIssue>[];
      final units = _parse([
        {
          'name': 'a',
          'paths': ['lib/src/a/**'],
        },
        {
          'name': 'a',
          'paths': ['lib/src/b/**'],
        },
      ], issues);
      expect(units, hasLength(1));
      expect(issues.any((i) => i.isError && i.message.contains('duplicate unit name')), isTrue);
    });

    test('empty paths are an error', () {
      final issues = <ValidationIssue>[];
      final units = _parse([
        {'name': 'a', 'paths': <Object?>[]},
      ], issues);
      expect(units, isEmpty);
      expect(issues.any((i) => i.isError && i.keyPath.endsWith('.paths')), isTrue);
    });

    test('absolute and .. globs are errors', () {
      final issues = <ValidationIssue>[];
      final units = _parse([
        {
          'name': 'a',
          'paths': ['/abs/**'],
        },
        {
          'name': 'b',
          'paths': ['../x/**'],
        },
      ], issues);
      expect(units, isEmpty);
      expect(issues.where((i) => i.isError), hasLength(2));
    });

    test('the same glob in two units is an error naming both units', () {
      final issues = <ValidationIssue>[];
      _parse([
        {
          'name': 'a',
          'paths': ['lib/**'],
        },
        {
          'name': 'b',
          'paths': ['lib/**'],
        },
      ], issues);
      final error = issues.singleWhere((i) => i.isError);
      expect(error.message, contains('"a"'));
      expect(error.message, contains('"b"'));
      expect(error.message, contains('lib/**'));
    });
  });

  group('review flag', () {
    test('a unit without the flag is reviewed and gives no issue', () {
      final issues = <ValidationIssue>[];
      final units = _parse([
        {
          'name': 'core',
          'paths': ['lib/**'],
        },
      ], issues);
      expect(issues, isEmpty);
      expect(units.single.review, isTrue);
      expect(const ReviewUnitSpec(name: 'x', paths: ['x/**']).review, isTrue);
    });

    test('review: false parses to false', () {
      final issues = <ValidationIssue>[];
      final units = _parse([
        {
          'name': 'manifests',
          'paths': ['pubspec.yaml'],
          'review': false,
        },
      ], issues);
      expect(issues.where((i) => i.isError), isEmpty);
      expect(issues.where((i) => i.keyPath.contains('review')), isEmpty);
      expect(units.single.review, isFalse);
    });

    test('a non-bool review is one error at its key path and the unit is kept as reviewed', () {
      final issues = <ValidationIssue>[];
      final units = _parse([
        {
          'name': 'manifests',
          'paths': ['pubspec.yaml'],
          'review': 'no',
        },
      ], issues);
      final errors = issues.where((i) => i.isError).toList();
      expect(errors, hasLength(1));
      expect(errors.single.keyPath, 'projects[0].units[0].review');
      expect(errors.single.message, contains('review must be true or false'));
      expect(units.single.review, isTrue);
    });
  });

  group('workspace parsing', () {
    test('a project with valid units carries them', () {
      final issues = <ValidationIssue>[];
      final ws = WorkspaceConfig.fromMap(
        _workspace([
          {
            'name': 'a',
            'paths': ['lib/src/a/**'],
          },
          {
            'name': 'b',
            'paths': ['lib/src/b/**'],
          },
        ]),
        'workspace.yaml',
        issues,
      );
      expect(issues.where((i) => i.isError), isEmpty);
      final p = ws!.project('p')!;
      expect(p.units, hasLength(2));
      expect(p.hasUnits, isTrue);
      expect(issues.any((i) => i.keyPath.contains('units')), isFalse);
    });

    test('a bad unit name is an error issue at the units key path', () {
      final issues = <ValidationIssue>[];
      WorkspaceConfig.fromMap(
        _workspace([
          {
            'name': 'A b!',
            'paths': ['lib/**'],
          },
        ]),
        'workspace.yaml',
        issues,
      );
      expect(issues.any((i) => i.isError && i.keyPath.contains('units')), isTrue);
    });

    test('a workspace without units parses with empty units', () {
      final issues = <ValidationIssue>[];
      final ws = WorkspaceConfig.fromMap(_workspace(null), 'workspace.yaml', issues);
      expect(issues, isEmpty);
      expect(ws!.project('p')!.units, isEmpty);
      expect(ws.project('p')!.hasUnits, isFalse);
    });
  });
}
