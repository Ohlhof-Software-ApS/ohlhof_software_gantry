@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:ohlhof_software_gantry/gantry.dart';
import 'package:test/test.dart';

const _skipMarker = 'review: false (not reviewed)';

const _units = [
  ReviewUnitSpec(name: 'core', paths: ['lib/core/**']),
  ReviewUnitSpec(name: 'cli', paths: ['lib/cli/**']),
];

const _project = ProjectSpec(name: 'app', repo: '/tmp/app', stack: 'dart', units: _units);

final _files = [
  SourceFile(path: 'app/lib/core/a.dart', content: 'a' * 100),
  SourceFile(path: 'app/lib/core/b.dart', content: 'b' * 50),
  SourceFile(path: 'app/lib/cli/c.dart', content: 'c' * 70),
  SourceFile(path: 'app/tool/x.dart', content: 'x' * 30),
];

int _expected(Iterable<SourceFile> files, double ratio) => files.fold<int>(
  0,
  (s, f) => s + estimateTokensForChars(f.content.length + f.path.length, charsPerToken: ratio),
);

int _tokensOf(DoctorRow row) => int.parse(RegExp(r'~(\d+) tokens').firstMatch(row.detail)!.group(1)!);

int _reviewInputOf(DoctorRow row) =>
    int.parse(RegExp(r'review input ~(\d+) tokens').firstMatch(row.detail)!.group(1)!);

String _prefixOf(DoctorRow row) {
  final i = row.detail.indexOf('; review input');
  return i < 0 ? row.detail : row.detail.substring(0, i);
}

DoctorRow _row(List<DoctorRow> rows, String check) => rows.firstWhere((r) => r.check == check);

const _unitChecks = ['w/app/core', 'w/app/cli', 'w/app/rest'];

Future<void> _git(List<String> args, String cwd) async {
  final r = await Process.run('git', [
    '-c',
    'user.name=Seed',
    '-c',
    'user.email=seed@example.com',
    '-c',
    'commit.gpgsign=false',
    ...args,
  ], workingDirectory: cwd);
  if (r.exitCode != 0) throw StateError('git ${args.join(' ')} failed in $cwd:\n${r.stdout}\n${r.stderr}');
}

void _write(String path, String content) {
  final f = File(path);
  f.parent.createSync(recursive: true);
  f.writeAsStringSync(content);
}

String _longMethods(String prefix, int n) {
  final sb = StringBuffer();
  for (var i = 0; i < n; i++) {
    sb
      ..writeln('  /// Method $prefix number $i with a fairly long doc comment to make the surface bigger.')
      ..writeln(
        '  int ${prefix}Method$i(int firstArgumentWithLongName, String secondArgumentWithLongName) => $i;',
      )
      ..writeln();
  }
  return sb.toString();
}

const _barrelProject = ProjectSpec(
  name: 'proj',
  repo: '/tmp/proj',
  stack: 'dart',
  units: [
    ReviewUnitSpec(name: 'pkg', paths: ['packages/pkg/**']),
    ReviewUnitSpec(name: 'app', paths: ['lib/**']),
  ],
);

final _barrelFiles = [
  const SourceFile(
    path: 'proj/packages/pkg/lib/pkg.dart',
    content: "export 'src/a.dart' show Foo;\nexport 'src/b.dart' hide Hidden;\n",
  ),
  SourceFile(
    path: 'proj/packages/pkg/lib/src/a.dart',
    content:
        '/// A public greeter type.\n'
        'class Foo {\n'
        '  /// Creates a Foo.\n'
        '  Foo(this.x);\n'
        '\n'
        '  /// The x.\n'
        '  final int x;\n'
        '\n'
        '  /// Does one thing.\n'
        '  int doOne(int y) => x + y;\n'
        '\n'
        '  /// Does another thing.\n'
        '  int doTwo(int y) => x - y;\n'
        '}\n'
        '\n'
        '/// Package-private helper type.\n'
        'class Internal {\n'
        '${_longMethods('internal', 12)}'
        '}\n',
  ),
  SourceFile(
    path: 'proj/packages/pkg/lib/src/b.dart',
    content:
        '/// A visible top-level function.\n'
        'int visible(int a) => a;\n'
        '\n'
        '/// A type that is not re-exported.\n'
        'class Hidden {\n'
        '${_longMethods('hidden', 12)}'
        '}\n',
  ),
  SourceFile(
    path: 'proj/packages/pkg/lib/src/c.dart',
    content:
        '/// A type no barrel exports.\n'
        'class Secluded {\n'
        '${_longMethods('secluded', 12)}'
        '}\n',
  ),
  const SourceFile(
    path: 'proj/lib/app.dart',
    content:
        '/// Runs the app.\n'
        'void runApp() {}\n'
        '\n'
        '/// Stops the app.\n'
        'void stopApp() {}\n'
        '\n'
        '/// Counts.\n'
        'int count(int a) => a;\n',
  ),
];

List<String> _pathsWith(String prefix) => [
  for (final f in _barrelFiles)
    if (f.path.startsWith(prefix)) f.path,
];

int _charsOf(List<String> paths) =>
    _barrelFiles.where((f) => paths.contains(f.path)).fold<int>(0, (s, f) => s + f.content.length);

/// Seeds a bare repo at `root/remote/repo.git` with [files] (repo-relative path to content) and returns its path.
Future<String> _seedRepo(String root, Map<String, String> files) async {
  final bare = '$root/remote/repo.git';
  Directory(bare).createSync(recursive: true);
  await _git(['init', '-q', '--bare', '--initial-branch=main', bare], root);
  final seed = '$root/seed';
  Directory(seed).createSync(recursive: true);
  await _git(['init', '-q', '--initial-branch=main', seed], root);
  for (final e in files.entries) {
    _write('$seed/${e.key}', e.value);
  }
  await _git(['add', '-A'], seed);
  await _git(['commit', '-q', '-m', 'seed'], seed);
  await _git(['remote', 'add', 'origin', bare], seed);
  await _git(['push', '-q', 'origin', 'main'], seed);
  return bare;
}

void main() {
  group('doctorUnitRows', () {
    test('two declared units plus rest: counts, tokens at the ratio, rest files', () {
      final rows = doctorUnitRows(
        check: 'w/app',
        project: _project,
        files: _files,
        charsPerToken: 2.2,
        budgetTokens: 700000,
      );
      final core = _row(rows, 'w/app/core');
      final cli = _row(rows, 'w/app/cli');
      expect(core.detail, contains('2 files in full'));
      expect(cli.detail, contains('1 files in full'));
      expect(_tokensOf(core), _expected(_files.take(2), 2.2));
      expect(_tokensOf(cli), _expected([_files[2]], 2.2));
      expect(core.detail, contains('2.2 chars/token'));
      expect(rows.any((r) => r.check == 'w/app/rest'), isTrue);
      final rest = _row(rows, 'w/app/rest files');
      expect(rest.level, DoctorLevel.info);
      expect(rest.detail, contains('tool/x.dart'));
      expect(rows.indexOf(_row(rows, 'w/app/rest')), greaterThan(rows.indexOf(cli)));
    });

    test('a unit over the budget is a WARN with EXCEEDS, within budget is OK', () {
      final small = doctorUnitRows(check: 'w/app', project: _project, files: _files, charsPerToken: 2.2, budgetTokens: 1);
      final core = _row(small, 'w/app/core');
      expect(core.level, DoctorLevel.warn);
      expect(core.detail, contains('EXCEEDS'));
      final large = doctorUnitRows(
        check: 'w/app',
        project: _project,
        files: _files,
        charsPerToken: 2.2,
        budgetTokens: 1000000,
      );
      expect(_row(large, 'w/app/core').level, DoctorLevel.ok);
      expect(_row(large, 'w/app/core').detail, contains('within budget'));
    });

    test('a higher ratio gives fewer tokens', () {
      final at22 = doctorUnitRows(check: 'w/app', project: _project, files: _files, charsPerToken: 2.2, budgetTokens: 1000);
      final at4 = doctorUnitRows(check: 'w/app', project: _project, files: _files, charsPerToken: 4.0, budgetTokens: 1000);
      expect(_tokensOf(_row(at4, 'w/app/core')), lessThan(_tokensOf(_row(at22, 'w/app/core'))));
      expect(_tokensOf(_row(at4, 'w/app/core')), _expected(_files.take(2), 4.0));
    });

    test('a project without units gives one row covering all files', () {
      const plain = ProjectSpec(name: 'app', repo: '/tmp/app', stack: 'dart');
      final rows = doctorUnitRows(check: 'w/app', project: plain, files: _files, charsPerToken: 2.2, budgetTokens: 1000);
      expect(rows, hasLength(1));
      expect(rows.single.check, 'w/app/$kWholeProjectUnitName');
      expect(rows.single.detail, contains('4 files in full'));
      expect(_tokensOf(rows.single), _expected(_files, 2.2));
      expect(rows.any((r) => r.check.endsWith('rest files')), isFalse);
    });

    test('an overlap is a FAIL row naming the file and both units', () {
      const overlapping = ProjectSpec(
        name: 'app',
        repo: '/tmp/app',
        stack: 'dart',
        units: [
          ReviewUnitSpec(name: 'core', paths: ['lib/**']),
          ReviewUnitSpec(name: 'cli', paths: ['lib/cli/**']),
        ],
      );
      final rows = doctorUnitRows(
        check: 'w/app',
        project: overlapping,
        files: const [SourceFile(path: 'app/lib/cli/a.dart', content: 'x')],
        charsPerToken: 2.2,
        budgetTokens: 1000,
      );
      final fail = rows.where((r) => r.level == DoctorLevel.fail).toList();
      expect(fail, hasLength(1));
      expect(fail.single.check, 'w/app/units');
      expect(fail.single.detail, contains('lib/cli/a.dart'));
      expect(fail.single.detail, contains('core'));
      expect(fail.single.detail, contains('cli'));
    });
  });

  group('doctorUnitRows review flag', () {
    const flagged = ProjectSpec(
      name: 'app',
      repo: '/tmp/app',
      stack: 'dart',
      units: [
        ReviewUnitSpec(name: 'core', paths: ['lib/**']),
        ReviewUnitSpec(name: 'manifests', paths: ['pubspec.yaml'], review: false),
      ],
    );
    final flaggedFiles = [
      SourceFile(path: 'app/lib/a.dart', content: 'a' * 300),
      SourceFile(path: 'app/pubspec.yaml', content: 'name: app\n' * 30, readOnly: true),
    ];

    test('a review: false unit carries the skip marker and never warns; a default unit does not', () {
      final rows = doctorUnitRows(
        check: 'w/app',
        project: flagged,
        files: flaggedFiles,
        charsPerToken: 2.2,
        budgetTokens: 1,
        reviewWarnTokens: 1,
      );
      final manifests = rows.where((r) => r.check == 'w/app/manifests').toList();
      expect(manifests, isNotEmpty);
      for (final r in manifests) {
        expect(r.level, isNot(DoctorLevel.warn));
        expect(r.detail, contains(_skipMarker));
      }
      expect(manifests.single.detail, contains('1 files in full'));
      expect(manifests.single.detail, contains('review input ~'));
      final core = _row(rows, 'w/app/core');
      expect(core.detail, isNot(contains(_skipMarker)));
      expect(core.level, DoctorLevel.warn);
    });

    test('units default to reviewed, parsed or constructed', () {
      expect(const ReviewUnitSpec(name: 'x', paths: ['lib/**']).review, isTrue);
      final issues = <ValidationIssue>[];
      final parsed = ReviewUnitSpec.parseList(
        [
          {
            'name': 'core',
            'paths': ['lib/**'],
          },
          {
            'name': 'manifests',
            'paths': ['pubspec.yaml'],
            'review': false,
          },
        ],
        file: 'workspace.yaml',
        keyPath: 'projects[0].units',
        issues: issues,
      );
      expect(issues.where((i) => i.isError), isEmpty, reason: issues.join('\n'));
      expect(parsed, hasLength(2));
      expect(parsed.first.review, isTrue);
      expect(parsed.last.review, isFalse);
    });
  });

  group('doctorUnitRows review input estimate', () {
    List<DoctorRow> rowsWith({int budgetTokens = 1000, int? warn}) => warn == null
        ? doctorUnitRows(check: 'w/app', project: _project, files: _files, charsPerToken: 2.2, budgetTokens: budgetTokens)
        : doctorUnitRows(
            check: 'w/app',
            project: _project,
            files: _files,
            charsPerToken: 2.2,
            budgetTokens: budgetTokens,
            reviewWarnTokens: warn,
          );

    test('a small warn limit appends the estimate after the existing columns and warns', () {
      final defaults = rowsWith();
      final rows = rowsWith(warn: 1);
      for (final check in _unitChecks) {
        final row = _row(rows, check);
        expect(row.detail, contains('review input ~'), reason: check);
        expect(row.detail, contains('WARN > 1'), reason: check);
        expect(row.level, DoctorLevel.warn, reason: check);
        expect(_prefixOf(row), _prefixOf(_row(defaults, check)), reason: check);
        expect(row.detail.indexOf('within budget'), lessThan(row.detail.indexOf('; review input')));
      }
    });

    test('a large warn limit keeps the estimate without WARN and the default levels', () {
      final defaults = rowsWith();
      final rows = rowsWith(warn: 100000000);
      for (final check in _unitChecks) {
        final row = _row(rows, check);
        expect(row.detail, contains('review input ~'), reason: check);
        expect(row.detail, isNot(contains('WARN >')), reason: check);
        expect(row.level, _row(defaults, check).level, reason: check);
        expect(row.level, DoctorLevel.ok, reason: check);
      }
    });

    test('the estimate of a unit includes the surface of the other units', () {
      final rows = rowsWith();
      final core = _row(rows, 'w/app/core');
      final coreChars = _files.take(2).fold<int>(0, (s, f) => s + f.content.length);
      expect(
        _reviewInputOf(core),
        greaterThan(estimateTokensForChars(coreChars, charsPerToken: 2.2) + kReviewPromptAllowanceTokens),
      );
      expect(core.detail, contains('prompt $kReviewPromptAllowanceTokens'));
    });

    test('the budget check is unchanged whatever the warn limit is', () {
      final base = doctorUnitRows(check: 'w/app', project: _project, files: _files, charsPerToken: 2.2, budgetTokens: 1);
      for (final warn in [1, 100000000]) {
        final rows = rowsWith(budgetTokens: 1, warn: warn);
        final core = _row(rows, 'w/app/core');
        expect(core.level, _row(base, 'w/app/core').level);
        expect(core.level, DoctorLevel.warn);
        expect(core.detail, contains('EXCEEDS reviewBudgetTokens'));
        expect(_prefixOf(core), _prefixOf(_row(base, 'w/app/core')));
      }
    });
  });

  group('barrel surfaces', () {
    final pkgPaths = _pathsWith('proj/packages/pkg/');
    final appPaths = _pathsWith('proj/lib/');

    test('a non-package unit sees the package unit through its barrel only', () {
      final map = SurfaceExtractor.buildMap(_barrelFiles);
      final fullChars = map.render(excludePaths: appPaths.toSet()).length;
      final barrel = renderOtherUnitsSurface(
        map: map,
        files: _barrelFiles,
        unitPaths: appPaths,
        otherUnits: {'pkg': pkgPaths},
      );
      final barrelChars = barrel.chars;
      expect(barrelChars, lessThan(fullChars));
      expect(barrel.text, contains('Foo'));
      expect(barrel.text, contains('visible'));
      expect(barrel.text, isNot(contains('Internal')));
      expect(barrel.text, isNot(contains('Hidden')));
      expect(barrel.text, isNot(contains('Secluded')));

      final appChars = _charsOf(appPaths);
      final barrelEstimate = estimateReviewInputTokens(
        unitChars: appChars,
        surfaceChars: barrelChars,
        charsPerToken: 2.2,
      );
      final fullEstimate = estimateReviewInputTokens(unitChars: appChars, surfaceChars: fullChars, charsPerToken: 2.2);
      expect(barrelEstimate, lessThan(fullEstimate));

      final rows = doctorUnitRows(
        check: 'w/proj',
        project: _barrelProject,
        files: _barrelFiles,
        charsPerToken: 2.2,
        budgetTokens: 1000000,
      );
      final app = _row(rows, 'w/proj/app');
      expect(_reviewInputOf(app), barrelEstimate);
      expect(app.detail, contains('review input ~$barrelEstimate tokens'));
      expect(app.detail, isNot(contains('review input ~$fullEstimate tokens')));
      expect(
        app.detail,
        contains('surface ${estimateTokensForChars(barrelChars, charsPerToken: 2.2)} + prompt'),
      );
    });

    test('a package unit keeps the full surface of a non-package unit', () {
      final map = SurfaceExtractor.buildMap(_barrelFiles);
      final full = map.render(excludePaths: pkgPaths.toSet());
      final other = renderOtherUnitsSurface(
        map: map,
        files: _barrelFiles,
        unitPaths: pkgPaths,
        otherUnits: {'app': appPaths},
      );
      expect(other.text, full);
      expect(other.chars, full.length);

      final fullEstimate = estimateReviewInputTokens(
        unitChars: _charsOf(pkgPaths),
        surfaceChars: full.length,
        charsPerToken: 2.2,
      );
      final rows = doctorUnitRows(
        check: 'w/proj',
        project: _barrelProject,
        files: _barrelFiles,
        charsPerToken: 2.2,
        budgetTokens: 1000000,
      );
      final pkg = _row(rows, 'w/proj/pkg');
      expect(_reviewInputOf(pkg), fullEstimate);
      expect(pkg.detail, contains('${pkgPaths.length} files in full'));
    });
  });

  group('Doctor.run(units: true)', () {
    late Directory tmp;
    late String root;

    setUp(() => tmp = Directory.systemTemp.createTempSync('gantry_doctor_units_'));
    tearDown(() => tmp.deleteSync(recursive: true));

    test('lists the unit rows of a synthetic local repo; without --units there are none', () async {
      root = tmp.resolveSymbolicLinksSync();
      final bare = '$root/remote/repo.git';
      Directory(bare).createSync(recursive: true);
      await _git(['init', '-q', '--bare', '--initial-branch=main', bare], root);
      final seed = '$root/seed';
      Directory(seed).createSync(recursive: true);
      await _git(['init', '-q', '--initial-branch=main', seed], root);
      _write('$seed/pubspec.yaml', 'name: repo\nenvironment:\n  sdk: ^3.0.0\n');
      _write('$seed/lib/core/a.dart', '// a\n');
      _write('$seed/lib/cli/b.dart', '// b\n');
      _write('$seed/lib/other.dart', '// other\n');
      await _git(['add', '-A'], seed);
      await _git(['commit', '-q', '-m', 'seed'], seed);
      await _git(['remote', 'add', 'origin', bare], seed);
      await _git(['push', '-q', 'origin', 'main'], seed);

      final cfg = '$root/config';
      _write('$cfg/workspaces/w/workspace.yaml', '''
gantry: 0
workspace: w
projects:
  - name: repo
    repo: "$bare"
    stack: dart
    scopes:
      write: [lib]
    units:
      - name: core
        paths: ["lib/core/**"]
      - name: cli
        paths: ["lib/cli/**"]
''');
      final machine = MachineConfig(
        file: 'machine.yaml',
        name: 't',
        home: '$root/home',
        pathDirs: const ['/opt/homebrew/bin'],
      );
      final doctor = Doctor(
        configRoot: cfg,
        machine: machine,
        home: '$root/home',
        environment: {
          'HOME': root,
          'GIT_CONFIG_NOSYSTEM': '1',
          'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
        },
      );

      final report = await doctor.run(units: true);
      final reason = report.format();
      final core = report.rows.where((r) => r.check == 'w/repo/core').toList();
      final cli = report.rows.where((r) => r.check == 'w/repo/cli').toList();
      expect(core, hasLength(1), reason: reason);
      expect(cli, hasLength(1), reason: reason);
      expect(core.single.detail, contains('1 files'), reason: reason);
      expect(cli.single.detail, contains('1 files'), reason: reason);
      final rest = report.rows.where((r) => r.check == 'w/repo/rest files').toList();
      expect(rest, hasLength(1), reason: reason);
      expect(rest.single.detail, contains('lib/other.dart'));
      expect(reason, contains('rest files'));

      final plain = await doctor.run();
      expect(plain.rows.where((r) => r.check == 'w/repo/core'), isEmpty);
      expect(plain.rows.where((r) => r.check.endsWith('rest files')), isEmpty);
    });

    test('end to end: review-input column, package-barrel surface row and the review: false marker', () async {
      root = tmp.resolveSymbolicLinksSync();
      const pubspec = 'name: repo\nenvironment:\n  sdk: ^3.0.0\n';
      final bare = await _seedRepo(root, {
        'pubspec.yaml': pubspec,
        for (final f in _barrelFiles) f.relPath: f.content,
      });

      final cfg = '$root/config';
      _write('$cfg/workspaces/w/workspace.yaml', '''
gantry: 0
workspace: w
projects:
  - name: repo
    repo: "$bare"
    stack: dart
    scopes:
      write: [lib, packages]
    units:
      - name: pkg
        paths: ["packages/pkg/**"]
      - name: app
        paths: ["lib/**"]
      - name: manifests
        paths: ["pubspec.yaml"]
        review: false
''');
      final machine = MachineConfig(
        file: 'machine.yaml',
        name: 't',
        home: '$root/home',
        pathDirs: const ['/opt/homebrew/bin'],
      );
      final doctor = Doctor(
        configRoot: cfg,
        machine: machine,
        home: '$root/home',
        environment: {
          'HOME': root,
          'GIT_CONFIG_NOSYSTEM': '1',
          'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
        },
      );

      final report = await doctor.run(units: true);
      final reason = report.format();
      final app = report.rows.where((r) => r.check == 'w/repo/app').toList();
      final pkg = report.rows.where((r) => r.check == 'w/repo/pkg').toList();
      final manifests = report.rows.where((r) => r.check == 'w/repo/manifests').toList();
      expect(app, hasLength(1), reason: reason);
      expect(pkg, hasLength(1), reason: reason);
      expect(manifests, hasLength(1), reason: reason);

      final mirror = [
        for (final f in _barrelFiles) SourceFile(path: 'repo/${f.relPath}', content: f.content),
        const SourceFile(path: 'repo/pubspec.yaml', content: pubspec, readOnly: true),
      ];
      final mirrorApp = [
        for (final f in mirror)
          if (f.path.startsWith('repo/lib/')) f.path,
      ];
      final mirrorPkg = [
        for (final f in mirror)
          if (f.path.startsWith('repo/packages/pkg/')) f.path,
      ];
      final map = SurfaceExtractor.buildMap(mirror);
      final barrel = renderOtherUnitsSurface(
        map: map,
        files: mirror,
        unitPaths: mirrorApp,
        otherUnits: {
          'pkg': mirrorPkg,
          'manifests': const ['repo/pubspec.yaml'],
        },
      );
      final fullChars = map.render(excludePaths: mirrorApp.toSet()).length;
      expect(barrel.barrelUnits, contains('pkg'));
      expect(barrel.chars, lessThan(fullChars));

      final ratio = machine.limits.charsPerToken;
      final appChars = mirror.where((f) => mirrorApp.contains(f.path)).fold<int>(0, (s, f) => s + f.content.length);
      final expected = estimateReviewInputTokens(unitChars: appChars, surfaceChars: barrel.chars, charsPerToken: ratio);

      // (a) the review-input column of a named unit row.
      expect(_reviewInputOf(app.single), expected, reason: reason);
      expect(app.single.detail, contains('review input ~$expected tokens'), reason: reason);
      expect(
        app.single.detail,
        contains('unit ${estimateTokensForChars(appChars, charsPerToken: ratio)} + '),
        reason: reason,
      );
      expect(app.single.detail, contains('prompt $kReviewPromptAllowanceTokens'), reason: reason);

      // (b) the app row sees the package unit through its barrel surface only.
      expect(
        app.single.detail,
        contains('surface ${estimateTokensForChars(barrel.chars, charsPerToken: ratio)} + prompt'),
        reason: reason,
      );
      expect(pkg.single.detail, contains('${mirrorPkg.length} files in full'), reason: reason);

      // The review: false unit is marked and never warns.
      expect(manifests.single.detail, contains(_skipMarker), reason: reason);
      expect(manifests.single.level, isNot(DoctorLevel.warn), reason: reason);
      expect(app.single.detail, isNot(contains(_skipMarker)));
      expect(reason, contains(_skipMarker));
    });
  });
}
