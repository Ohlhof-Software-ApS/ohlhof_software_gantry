import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_upper/gantry_platform_upper.dart';
import 'package:gantry_steps/gantry_steps.dart';
import 'package:test/test.dart';

const _p = 'ohlhof_software_gantry';
const _barrel = '$_p/packages/base_pkg/lib/base_pkg.dart';
const _foo = '$_p/packages/base_pkg/lib/src/foo.dart';
const _kernel = '$_p/packages/kernel_pkg/lib/src/k.dart';
const _upper = '$_p/packages/upper_pkg/lib/src/u.dart';
const _root = '$_p/lib/x.dart';

const _baseFiles = [
  SourceFile(path: _barrel, content: "export 'src/foo.dart';\n"),
  SourceFile(path: _foo, content: '/// Foo.\nclass Foo {\n  /// Runs.\n  int run(int a) => a;\n}\n'),
];

const _files = [
  ..._baseFiles,
  SourceFile(path: _kernel, content: "import 'package:base_pkg/base_pkg.dart';\n\nint k() => Foo().run(1);\n"),
  SourceFile(path: _upper, content: "import 'package:base_pkg/base_pkg.dart';\n\nvoid up() => print('x');\n"),
  SourceFile(path: _root, content: 'int x() => 1;\n'),
];

const _units = {
  'base': [_barrel, _foo],
  'kernel': [_kernel],
  'upper': [_upper],
  'root': [_root],
};

final _pubspecs = {
  ReviewStep.pubspecFolderKey(_p, 'kernel_pkg'): 'name: kernel_pkg\ndependencies:\n  base_pkg:\n    path: ../base_pkg\n',
};

const _diff = UnitContractDiff(
  project: _p,
  unit: 'base',
  files: [
    FileContractDiff(path: _foo, changed: [ContractChange(before: 'int run(int a)', after: 'int run(int a, int b)')]),
  ],
);

void main() {
  group('impactChangedSymbols', () {
    test('a changed method yields its name', () {
      expect(impactChangedSymbols(_diff), ['run']);
    });

    test('class, constructor, getter and field signatures yield their names', () {
      const d = UnitContractDiff(
        project: _p,
        unit: 'base',
        files: [
          FileContractDiff(
            path: _foo,
            added: ['class Bar', 'abstract class Baz<T> extends Foo', 'Greeter.named(this.x)', 'String get loud'],
            removed: ['final int count', 'void _hidden()'],
          ),
        ],
      );
      final names = impactChangedSymbols(d);
      expect(names, containsAll(['Bar', 'Baz', 'named', 'Greeter', 'loud', 'count']));
      expect(names, isNot(contains('_hidden')));
      expect(names.toSet().length, names.length);
    });
  });

  group('impactPackageOf', () {
    test('a single package unit gives its package', () {
      expect(impactPackageOf(_units['base']!), 'base_pkg');
    });

    test('mixed or non-package paths give null', () {
      expect(impactPackageOf([_foo, _kernel]), isNull);
      expect(impactPackageOf([_root]), isNull);
      expect(impactPackageOf(const []), isNull);
    });
  });

  group('ReviewStep.pubspecFolderKey', () {
    test('is the package folder of the unit files that impactDependents looks up', () {
      expect(ReviewStep.pubspecFolderKey(_p, 'kernel_pkg'), '$_p/packages/kernel_pkg');
      final pkg = impactPackageOf(_units['kernel']!)!;
      expect(_kernel.startsWith('${ReviewStep.pubspecFolderKey(_p, pkg)}/'), isTrue);
    });
  });

  group('impactDependents', () {
    test('kernel via pubspec, upper via imports, root not', () {
      final deps = impactDependents(unit: 'base', unitFiles: _units, files: _files, pubspecs: _pubspecs);
      expect(deps, ['kernel', 'upper']);
    });

    test('a non-package unit importing the package is found via imports', () {
      const app = '$_p/lib/app.dart';
      final files = [..._files, const SourceFile(path: app, content: "import 'package:base_pkg/base_pkg.dart';\n")];
      final units = {..._units, 'app': [app]};
      final deps = impactDependents(unit: 'base', unitFiles: units, files: files, pubspecs: _pubspecs);
      expect(deps, contains('app'));
      expect(deps, isNot(contains('root')));
    });

    test('a known pubspec without the dependency wins over imports', () {
      final deps = impactDependents(
        unit: 'base',
        unitFiles: _units,
        files: _files,
        pubspecs: {ReviewStep.pubspecFolderKey(_p, 'kernel_pkg'): 'name: kernel_pkg\ndependencies:\n  yaml: any\n'},
      );
      expect(deps, ['upper']);
    });
  });

  group('planImpactCalls', () {
    test('one call base -> kernel citing the run line; upper has no usage sites', () {
      final plan = planImpactCalls(diffs: [_diff], unitFiles: _units, files: _files, pubspecs: _pubspecs);
      expect(plan.calls, hasLength(1));
      expect(plan.dropped, isEmpty);
      final c = plan.calls.single;
      expect(c.label, 'base -> kernel');
      expect(c.usage.sites.single.path, _kernel);
      expect(c.usage.sites.single.line, 3);
      expect(c.usage.sites.single.symbol, 'run');
      expect(c.usage.paths, [_kernel]);
    });

    test('a unit without dependents and an empty diff plan nothing', () {
      const rootDiff = UnitContractDiff(
        project: _p,
        unit: 'root',
        files: [FileContractDiff(path: _root, changed: [ContractChange(before: 'int x()', after: 'int x(int a)')])],
      );
      expect(planImpactCalls(diffs: [rootDiff], unitFiles: _units, files: _files).calls, isEmpty);
      const empty = UnitContractDiff(project: _p, unit: 'base');
      final plan = planImpactCalls(diffs: [empty], unitFiles: _units, files: _files, pubspecs: _pubspecs);
      expect(plan.calls, isEmpty);
      expect(plan.dropped, isEmpty);
    });

    test('six dependents give 4 calls and 2 dropped in sorted order', () {
      final files = <SourceFile>[..._baseFiles];
      final units = <String, List<String>>{'base': [_barrel, _foo]};
      for (var i = 1; i <= 6; i++) {
        final path = '$_p/lib/d$i.dart';
        files.add(SourceFile(path: path, content: "import 'package:base_pkg/base_pkg.dart';\n\nint d() => Foo().run($i);\n"));
        units['d$i'] = [path];
      }
      final plan = planImpactCalls(diffs: [_diff], unitFiles: units, files: files);
      expect([for (final c in plan.calls) c.dependentUnit], ['d1', 'd2', 'd3', 'd4']);
      expect([for (final c in plan.dropped) c.dependentUnit], ['d5', 'd6']);
    });
  });

  test('usage sites are capped', () {
    const dep = '$_p/lib/many.dart';
    final content = StringBuffer("import 'package:base_pkg/base_pkg.dart';\n");
    for (var i = 0; i < 5; i++) {
      content.writeln('final v$i = Foo().run($i);');
    }
    final file = SourceFile(path: dep, content: content.toString());
    final usage = impactUsageSites(
      symbols: const ['run'],
      unitPaths: _units['base']!,
      dependentFiles: [file],
      files: [..._baseFiles, file],
      maxSites: 3,
    );
    expect(usage.sites, hasLength(3));
    expect(usage.droppedSites, 2);
    expect([for (final s in usage.sites) s.line], [2, 3, 4]);
  });

  test('ReviewImpactPart.buildInput contains the question, the diff and the sites', () {
    const site = ImpactUsageSite(path: _kernel, line: 3, symbol: 'run', text: 'int k() => Foo().run(1);');
    const candidate = ImpactCandidate(
      project: _p,
      changedUnit: 'base',
      dependentUnit: 'kernel',
      diff: _diff,
      usage: ImpactUsage(sites: [site], droppedSites: 2, importingFiles: [_kernel]),
    );
    final input = ReviewImpactPart.buildInput(intent: 'the intent', candidate: candidate);
    expect(input, contains(kReviewImpactQuestion));
    expect(input, contains('int run(int a) -> int run(int a, int b)'));
    expect(input, contains(site.toPromptLine()));
    expect(input, contains('... 2 more usage site(s) not shown'));
    expect(input, contains(_kernel));
    expect(const ReviewImpactPart().outputName, 'review_impact');
  });

  test('parseFindings maps findings like mapper findings', () {
    final findings = ReviewImpactPart.parseFindings({
      'findings': [
        {
          'severity': 'major',
          'text': 'run now needs two arguments',
          'path': _kernel,
          'citation': '$_kernel:3',
          'triggerKind': 'reachable',
          'trigger': 'k() is called',
        },
        'junk',
      ],
      'summary': 'breaks',
    }, project: _p);
    expect(findings, hasLength(1));
    final f = findings.single;
    expect(f.project, _p);
    expect(f.citation, '$_kernel:3');
    expect(f.severity, 'major');
    expect(f.triggerKind, 'reachable');
  });
}
