@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:ohlhof_software_gantry/gantry.dart';
import 'package:test/test.dart';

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

DoctorRow _row(List<DoctorRow> rows, String check) => rows.firstWhere((r) => r.check == check);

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
  });
}
