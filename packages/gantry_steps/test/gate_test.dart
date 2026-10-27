import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_kernel/gantry_platform_kernel.dart';
import 'package:gantry_platform_upper/gantry_platform_upper.dart';
import 'package:gantry_steps/gantry_steps.dart';
import 'package:test/test.dart';

const _analyzeMixed = '''
Analyzing hello...

  error • Undefined name 'x' • lib/a.dart:3:5 • undefined_identifier
warning - lib/b.dart:1:8 - Unused import: 'dart:io'. - unused_import
   info - /tmp/r/ws/hello/lib/c.dart:10:3 - Use 'const' with the constructor at line 10. - prefer_const_constructors

3 issues found.
''';

const _dartTestOutput = '''
00:00 +0: loading test/a_test.dart
00:01 +0 -1: loading test/broken_test.dart [E]
  Failed to load "test/broken_test.dart": Compilation failed
00:01 +1 -1: test/a_test.dart: greets people
00:02 +1 -2: test/a_test.dart: greets 2 people loudly [E]
  Expected: 'HI'
00:02 +1 -2: Some tests failed.
''';

const _tscOutput = '''
src/x.ts(12,3): error TS2304: Cannot find name 'y'.
src/components/A.tsx:4:10 - error TS2322: Type 'string' is not assignable to type 'number'.
''';

const _viteOutput = '''
vite v5.0.0 building for production...
transforming...
error during build:
Error: [vite]: Rollup failed to resolve import "lodash" from "/tmp/r/ws/web/src/main.tsx".
    at viteWarn (file:///tmp/r/ws/web/node_modules/vite/dist/node/chunks/dep.js:1:1)
''';

const _green = 'Analyzing hello...\nNo issues found!\n';
const _redA = '''
Analyzing hello...

  error • Undefined name 'x' • lib/a.dart:3:5 • undefined_identifier

1 issue found.
''';
const _redAB = '''
Analyzing hello...

  error • Undefined name 'x' • lib/a.dart:3:5 • undefined_identifier
  error • Undefined name 'y' • lib/b.dart:7:1 • undefined_identifier

2 issues found.
''';

const _importPubspec =
    'name: hello_pkg\ndependencies:\n  http: ^1.0.0\n  meta: any\ndev_dependencies:\n  test: any\n';

// The unicode escapes (\u0069 = i, \u0065 = e) keep line-based import scanners
// (older Gantry gates) from reading the fixture text as real imports; the
// runtime string values are unchanged.
const _declaredPrologue = """
// Copyright header.
/* A block
   comment with import 'package:ghost/a.dart'; inside. */
/// Library doc.
@TestOn('vm')
library;

\u0069mport 'package:hello_pkg/hello_pkg.dart';
\u0069mport 'package:http/http.dart'
    show Client, Response
    hide get;
\u0065xport 'package:meta/meta.dart';
\u0069mport 'package:http/io_client.dart'
    if (dart.library.html) 'package:http/browser_client.dart';
part 'src/part.dart';

void main() {}
""";

const _fixtureStrings = """
\u0069mport 'package:test/test.dart';

const fixture = '''
\u0069mport 'package:hello_pkg/src/util.dart';
\u0069mport 'package:ghost/ghost.dart';
''';

void main() {}

\u0069mport 'package:late_ghost/late.dart';
""";

const _undeclaredPrologue = """
#!/usr/bin/env dart
// header
@Deprecated('x')
library;

\u0069mport 'package:test/test.dart';
\u0069mport 'package:path/path.dart' as p;
\u0069mport 'package:http/http.dart'
    if (dart.library.io) 'package:io_only/io.dart';

const fixture = '''
\u0069mport 'package:ghost/ghost.dart';
''';
""";

RunnerResult _ok(String log) => RunnerResult(status: RunnerStatus.passed, exitCode: 0, log: log);

RunnerResult _fail(String log) => RunnerResult(status: RunnerStatus.failed, exitCode: 3, log: log);

RunnerResult _testFail(String log) => RunnerResult(status: RunnerStatus.failed, exitCode: 1, log: log);

String _fixture(String name) => File('test/fixtures/gate_output/$name').readAsStringSync();

String _withoutErrorLines(String output) =>
    output.split('\n').where((l) => !l.trimRight().endsWith('[E]')).join('\n');

class _ScriptedRunner implements Runner {
  _ScriptedRunner(List<RunnerResult> script) : script = List.of(script);

  final List<RunnerResult> script;

  final List<RunnerJob> jobs = [];

  @override
  String get id => 'local';

  @override
  Future<RunnerResult> run(RunnerJob job, CancelToken cancel) async {
    jobs.add(job);
    if (script.isEmpty) throw StateError('no scripted result left');
    return script.removeAt(0);
  }
}

class _Env {
  _Env(this.root);

  final String root;

  void write(String rel, String content) {
    final f = File('$root/$rel');
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(content);
  }

  Future<ConfigBundle> load() async {
    write('config/machine/machine.yaml', '''
gantry: 0
name: t
home: "$root/home"
providers:
  claude:
    kind: anthropic
    keyEnv: GANTRY_TEST_KEY
toolchains:
  dart: fvm dart
''');
    write('config/workspaces/g/workspace.yaml', '''
gantry: 0
workspace: g
projects:
  - name: hello
    repo: https://github.com/example/hello.git
    stack: dart
    scopes:
      write: [lib, test]
''');
    write('config/workspaces/g/runs/g.run.yaml', '''
gantry: 0
run: gate test
intent: Gate the code.
workspace: g
routing:
  default: "claude:claude-opus-5-5"
steps:
  - gate:
      levels: [static]
  - report
''');
    return ConfigBundle.load(
      configRoot: '$root/config',
      runFile: '$root/config/workspaces/g/runs/g.run.yaml',
      environment: const {},
    );
  }

  Future<StepContext> context(ConfigBundle bundle) async {
    final folder = await RunFolder.create(home: '$root/home', workspace: 'g', run: 'gate test');
    return StepContext(
      bundle: bundle,
      folder: folder,
      state: RunState.fresh(runId: folder.runId),
      blackboard: <String, Object?>{},
      services: ServiceRegistry(),
      cancel: CancelToken(),
      stopRules: StopRuleTracker(bundle.run.stopRules),
      cost: CostTracker(estimateUsd: 0, multiplier: 3),
      escalations: EscalationStore(folder),
      notifier: const NoOpRunNotifier(),
      clock: RunClock(0),
      runnerFactory: (role, step) => throw UnimplementedError('no AI in gate tests'),
    );
  }

  GateRunner gates(ConfigBundle bundle, _ScriptedRunner runner, StepContext ctx) {
    final gates = GateRunner(
      toolchains: ToolchainResolver(bundle.machine, parentEnvironment: const {}),
      runners: RunnerRegistry({'local': runner}),
      projectRootOf: (p) => '$root/ws/$p',
      baselineRootOf: (p) async => '$root/baseline/$p',
    );
    gates.attach(ctx);
    return gates;
  }
}

void main() {
  group('parsers', () {
    test('dart/flutter analyze: bullet and dash separators, message- and file-first, infos count', () {
      final sigs = GateOutputParser.parseAnalyze(
        _analyzeMixed,
        project: 'hello',
        roots: const ['/tmp/r/ws/hello'],
      );
      expect(sigs.map((s) => s.key), [
        "analyze|hello/lib/a.dart|undefined_identifier|Undefined name 'x'",
        "analyze|hello/lib/b.dart|unused_import|Unused import: 'dart:io'.",
        "analyze|hello/lib/c.dart|prefer_const_constructors|Use 'const' with the constructor at line #.",
      ]);
    });

    test('dart test: failing tests and load errors', () {
      final parsed = GateOutputParser.parse(_dartTestOutput, exitCode: 1, project: 'hello');
      expect(parsed.unparsed, isFalse);
      // Deliberately updated: test names keep their digits (was 'greets # people loudly').
      expect(parsed.signatures.map((s) => s.key), [
        'test|hello/test/broken_test.dart|load_error|failed to load',
        'test|hello/test/a_test.dart|test_failure|greets 2 people loudly',
      ]);
    });

    test('tsc: paren and colon forms', () {
      final sigs = GateOutputParser.parseTsc(_tscOutput, project: 'web');
      expect(sigs.map((s) => s.key), [
        "tsc|web/src/x.ts|TS2304|Cannot find name 'y'.",
        "tsc|web/src/components/A.tsx|TS2322|Type 'string' is not assignable to type 'number'.",
      ]);
    });

    test('vite build: first meaningful line after error during build', () {
      final sigs = GateOutputParser.parseBuild(_viteOutput, project: 'web', roots: const ['/tmp/r/ws/web']);
      expect(sigs, hasLength(1));
      expect(sigs.single.tool, 'build');
      expect(sigs.single.file, 'web/src/main.tsx');
      expect(sigs.single.code, 'build_error');
      expect(
        sigs.single.message,
        'Error: [vite]: Rollup failed to resolve import "lodash" from "src/main.tsx".',
      );
    });

    test('unknown output with a non-zero exit is unparsed', () {
      expect(GateOutputParser.parse('Segmentation fault', exitCode: 139, project: 'hello').unparsed, isTrue);
      expect(GateOutputParser.parse('all fine', exitCode: 0, project: 'hello').unparsed, isFalse);
    });
  });

  group('honest test parsing', () {
    test('real dart test fixture: exactly the failing test', () {
      final parsed = GateOutputParser.parse(_fixture('dart_test_failing.txt'), exitCode: 1, project: 'hello');
      expect(parsed.unparsed, isFalse);
      expect(parsed.signatures, hasLength(1), reason: parsed.signatures.join('\n'));
      final sig = parsed.signatures.single;
      expect(sig.tool, 'test');
      expect(sig.code, 'test_failure');
      expect(sig.file, 'hello/test/codemagic_runner_test.dart');
      expect(sig.message, startsWith('schemas'));
    });

    test('the same fixture without any [E] line (simulated truncation) yields the same key', () {
      final full = _fixture('dart_test_failing.txt');
      final truncated = _withoutErrorLines(full);
      expect(truncated, isNot(contains('[E]')));
      final a = GateOutputParser.parse(full, exitCode: 1, project: 'hello');
      final b = GateOutputParser.parse(truncated, exitCode: 1, project: 'hello');
      expect(b.unparsed, isFalse);
      expect(b.signatures.map((s) => s.key), a.signatures.map((s) => s.key));
    });

    test('real load-error fixture (dart test exits 1 on load errors): one load_error signature', () {
      final parsed = GateOutputParser.parse(_fixture('dart_test_load_error.txt'), exitCode: 1, project: 'hello');
      expect(parsed.unparsed, isFalse);
      final tests = parsed.signatures.where((s) => s.tool == 'test').toList();
      expect(tests.map((s) => s.key), ['test|hello/test/zz_broken_test.dart|load_error|failed to load']);
    });

    test('two failures whose names differ only in digits stay two signatures', () {
      const output = '''
00:01 +3 -1: test/a_test.dart: greets 2 people [E]
  Expected: 2
00:01 +3 -2: test/a_test.dart: greets 3 people [E]
  Expected: 3
00:02 +4 -2: Some tests failed.
''';
      final parsed = GateOutputParser.parse(output, exitCode: 1, project: 'hello');
      expect(parsed.signatures.map((s) => s.key), [
        'test|hello/test/a_test.dart|test_failure|greets 2 people',
        'test|hello/test/a_test.dart|test_failure|greets 3 people',
      ]);
    });

    test('a failure counter above the identified failures adds an unparsed_failures signature', () {
      const output = '''
00:01 +3 -1: test/a_test.dart: known failure [E]
  boom
00:05 +9 -2: Some tests failed.
''';
      final parsed = GateOutputParser.parse(output, exitCode: 1, project: 'hello');
      expect(parsed.signatures.map((s) => s.key), [
        'test|hello/test/a_test.dart|test_failure|known failure',
        'test||unparsed_failures|1 failure(s) not identified',
      ]);
    });

    test('summary lines map like [E] lines, ANSI codes are stripped', () {
      const output = '''
00:05 +9 -2: Some tests failed.

\x1B[31mFailing tests:\x1B[0m
  test/a_test.dart: greets 2 people
  test/b_test.dart: loading test/b_test.dart

Done.
''';
      final parsed = GateOutputParser.parse(output, exitCode: 1, project: 'hello');
      expect(parsed.signatures.map((s) => s.key), [
        'test|hello/test/a_test.dart|test_failure|greets 2 people',
        'test|hello/test/b_test.dart|load_error|failed to load',
      ]);
    });

    test('failed tests without names or counter give one tests_failed_unidentified signature', () {
      final parsed = GateOutputParser.parse('Some tests failed.\n', exitCode: 1, project: 'hello');
      expect(parsed.unparsed, isFalse);
      expect(parsed.signatures.map((s) => s.key), ['test||tests_failed_unidentified|tests failed (names not parsed)']);
    });
  });

  group('signatures', () {
    test('normalization: digits, roots, whitespace; baseline and run worktrees give the same key', () {
      expect(
        normalizeDiagnosticMessage(
          "Undefined  name 'x2'\n at /tmp/r/ws/hello/lib/a.dart line 12",
          roots: const ['/tmp/r/ws/hello'],
        ),
        "Undefined name 'x#' at lib/a.dart line #",
      );
      const line =
          '  error - {root}/lib/a.dart:12:3 - Undefined name in {root}/lib/a.dart. - undefined_identifier';
      final run = GateOutputParser.parseAnalyze(
        line.replaceAll('{root}', '/tmp/r/ws/hello'),
        project: 'hello',
        roots: const ['/tmp/r/ws/hello'],
      );
      final base = GateOutputParser.parseAnalyze(
        line.replaceAll('{root}', '/tmp/r/baseline/hello'),
        project: 'hello',
        roots: const ['/tmp/r/baseline/hello'],
      );
      expect(run.single.key, base.single.key);
      expect(run.single.file, 'hello/lib/a.dart');
      expect(Signature.fromJson(run.single.toJson()), run.single);
    });

    test('diff: baseline minus current', () {
      const a = Signature(tool: 'analyze', file: 'h/lib/a.dart', code: 'c', message: 'A');
      const b = Signature(tool: 'analyze', file: 'h/lib/b.dart', code: 'c', message: 'B');
      expect(diffSignatures([a, b, b], [a]), [b]);
      expect(diffSignatures([a], [a, b]), isEmpty);
    });

    test('env classification', () {
      final dart = builtinStacks()['dart']!.envPatterns;
      expect(
        envReasonOf(
          status: RunnerStatus.failed,
          exitCode: 1,
          output: 'Because hello requires SDK version ^9.0.0, version solving failed.',
          unparsed: true,
          envPatterns: dart,
        ),
        contains('requires SDK version'),
      );
      expect(
        envReasonOf(
          status: RunnerStatus.failed,
          exitCode: 2,
          output: 'boom',
          unparsed: true,
          envPatterns: dart,
        ),
        contains('unparsed'),
      );
      expect(
        envReasonOf(status: RunnerStatus.timeout, exitCode: -1, output: '', unparsed: true),
        'runner timeout',
      );
      expect(
        envReasonOf(status: RunnerStatus.envFailure, exitCode: -1, output: '', unparsed: true),
        'runner env_failure',
      );
      expect(
        envReasonOf(
          status: RunnerStatus.failed,
          exitCode: 3,
          output: _redA,
          unparsed: false,
          envPatterns: dart,
        ),
        isNull,
      );
      expect(
        envReasonOf(
          status: RunnerStatus.passed,
          exitCode: 0,
          output: 'command not found',
          unparsed: false,
          envPatterns: dart,
        ),
        isNull,
      );
    });
  });

  group('GateRunner', () {
    late Directory tmp;
    late _Env env;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('gantry_gate_');
      env = _Env(tmp.path);
    });
    tearDown(() => tmp.deleteSync(recursive: true));

    test('new signatures that vanish on one identical re-run are flaky; the baseline never reruns', () async {
      final bundle = await env.load();
      final ctx = await env.context(bundle);
      final runner = _ScriptedRunner([_ok(_green), _fail(_redA), _ok(_green)]);
      final gates = env.gates(bundle, runner, ctx);

      final report = await gates.evaluate('hello', 'static', label: 'touched');
      expect(report.status, GateStatus.flaky);
      expect(report.newSignatures, isEmpty);
      expect(report.flakySignatures.single.message, "Undefined name 'x'");
      expect(report.rerun, isTrue);
      expect(runner.jobs.first.workingDirectory, '${tmp.path}/baseline/hello');
      expect(runner.jobs.first.commands.single, 'fvm dart analyze --fatal-infos');
      expect(runner.jobs[1].workingDirectory, '${tmp.path}/ws/hello');

      final stored = ctx.folder.readJson(report.file) as Map;
      expect(stored['status'], 'flaky');
      expect(
        stored['tail'],
        contains("Undefined name 'x'"),
        reason: 'a flaky report keeps the failing run as evidence',
      );
      expect(ctx.folder.readJson(GateRunner.baselineFileFor('hello', 'static')), isA<Map>());
      final types = ctx.folder.readEvents().map((e) => e.type).toList();
      expect(types, containsAll(['gate_baseline', 'classification', 'gate_result']));

      runner.script.add(_ok(_green));
      final again = await gates.evaluate('hello', 'static');
      expect(again.status, GateStatus.green);
      expect(runner.jobs.where((j) => j.workingDirectory.contains('/baseline/')), hasLength(1));
      expect((ctx.blackboard[GateRunner.baselinesKey] as Map).keys, ['hello|static']);
    });

    test('only signatures new against a red baseline and persisting on re-run are red', () async {
      final bundle = await env.load();
      final ctx = await env.context(bundle);
      final runner = _ScriptedRunner([_fail(_redA), _fail(_redAB), _fail(_redAB)]);
      final gates = env.gates(bundle, runner, ctx);

      final report = await gates.evaluate('hello', 'static');
      expect(report.status, GateStatus.red);
      expect(report.newSignatures.single.message, "Undefined name 'y'");
      expect(report.baselineStatus, 'red');
      expect(report.baselineCount, 1);
      expect(report.persistingCount, 1);
      expect(report.forModel(), contains('hello/lib/b.dart'));
    });

    test('a red baseline with no new signatures is green; extra signatures make it red', () async {
      final bundle = await env.load();
      final ctx = await env.context(bundle);
      final runner = _ScriptedRunner([_fail(_redA), _fail(_redA), _fail(_redA)]);
      final gates = env.gates(bundle, runner, ctx);

      final green = await gates.evaluate('hello', 'static');
      expect(green.status, GateStatus.green);
      expect(green.persistingCount, 1);

      const violation = Signature(
        tool: 'import_check',
        file: 'hello/lib/a.dart',
        code: 'undeclared_package',
        message: 'package "path" is imported but not declared in pubspec.yaml',
      );
      final red = await gates.evaluate('hello', 'static', extraNewSignatures: [violation]);
      expect(red.status, GateStatus.red);
      expect(red.newSignatures, [violation]);
    });

    test('a known failure found only in the summary block persists from the [E]-parsed baseline', () async {
      const base = '''
00:01 +3 -1: test/a_test.dart: known 1 failure [E]
  boom
00:02 +4 -1: Some tests failed.

Failing tests:
  test/a_test.dart: known 1 failure
''';
      const now = '''
00:02 +4 -1: Some tests failed.

Failing tests:
  test/a_test.dart: known 1 failure
''';
      final bundle = await env.load();
      final ctx = await env.context(bundle);
      final runner = _ScriptedRunner([_testFail(base), _testFail(now)]);
      final gates = env.gates(bundle, runner, ctx);

      final report = await gates.evaluate('hello', 'static');
      expect(report.status, GateStatus.green);
      expect(report.persistingCount, 1);
      expect(report.envReason, isNull);
    });

    test('a persisting known failure cannot hide a truncated second failure: red, not green', () async {
      const base = '''
00:01 +3 -1: test/a_test.dart: known 1 failure [E]
  boom
00:02 +4 -1: Some tests failed.
''';
      const now = '''
00:01 +3 -1: test/a_test.dart: known 1 failure [E]
  boom
00:05 +9 -2: Some tests failed.
''';
      final bundle = await env.load();
      final ctx = await env.context(bundle);
      final runner = _ScriptedRunner([_testFail(base), _testFail(now), _testFail(now)]);
      final gates = env.gates(bundle, runner, ctx);

      final report = await gates.evaluate('hello', 'static');
      expect(report.status, GateStatus.red);
      expect(report.baselineStatus, 'red');
      expect(report.persistingCount, 1);
      expect(report.newSignatures.single.code, 'unparsed_failures');
      expect(report.newSignatures.single.message, '1 failure(s) not identified');
    });
  });

  group('blast radius', () {
    late Directory tmp;

    setUp(() => tmp = Directory.systemTemp.createTempSync('gantry_blast_'));
    tearDown(() => tmp.deleteSync(recursive: true));

    void write(String rel, String content) {
      final f = File('${tmp.path}/$rel');
      f.parent.createSync(recursive: true);
      f.writeAsStringSync(content);
    }

    test('path dependencies and declared edges, transitively', () {
      write('core/pubspec.yaml', 'name: core\n');
      write('app/pubspec.yaml', 'name: app\ndependencies:\n  core:\n    path: ../core\n');
      write('api/pubspec.yaml', "name: api\ndependencies:\n  app:\n    path: '../app'\n");
      write('other/pubspec.yaml', 'name: other\n');
      const ws = WorkspaceConfig(
        file: 'workspace.yaml',
        name: 'w',
        projects: [
          ProjectSpec(name: 'core', repo: '/r/core', stack: 'dart'),
          ProjectSpec(name: 'app', repo: '/r/app', stack: 'dart'),
          ProjectSpec(name: 'api', repo: '/r/api', stack: 'dart'),
          ProjectSpec(name: 'web', repo: '/r/web', stack: 'vite-react'),
          ProjectSpec(name: 'other', repo: '/r/other', stack: 'dart'),
        ],
        edges: [WorkspaceEdge(from: 'web', to: 'api')],
      );
      final roots = {
        for (final p in ['core', 'app', 'api', 'web', 'other']) p: '${tmp.path}/$p',
      };
      expect(BlastRadius.dependents({'core'}, ws, roots), {'app', 'api', 'web'});
      expect(BlastRadius.dependents({'api'}, ws, roots), {'web'});
      expect(BlastRadius.dependents({'other'}, ws, roots), isEmpty);
      expect(BlastRadius.pathDependenciesOf('deps:\n  x:\n    path: ../ohlhof_x # local\n'), {'ohlhof_x'});
    });
  });

  group('import check', () {
    test('Dart: own package, dependencies, dev_dependencies, flutter SDK only for flutter', () {
      const pubspec = 'name: hello_pkg\ndependencies:\n  http: ^1.0.0\ndev_dependencies:\n  test: any\n';
      const files = {
        'lib/a.dart':
            "import 'package:hello_pkg/x.dart';\nimport 'package:http/http.dart';\n"
            "import 'package:path/path.dart';\nimport 'package:flutter/material.dart';\n// import 'package:ghost/g.dart';\n",
        'test/a_test.dart': "import 'package:test/test.dart';\n",
      };
      final dart = ImportManifestCheck.checkDart(project: 'hello', pubspecContent: pubspec, files: files);
      expect(dart.map((v) => v.package), ['path', 'flutter']);
      expect(dart.first.toSignature().code, 'undeclared_package');
      expect(dart.first.toSignature().tool, 'import_check');
      expect(dart.first.toSignature().file, 'hello/lib/a.dart');
      expect(dart.first.manualTask, contains('hello/pubspec.yaml'));

      final flutter = ImportManifestCheck.checkDart(
        project: 'hello',
        pubspecContent: pubspec,
        files: files,
        flutter: true,
      );
      expect(flutter.map((v) => v.package), ['path']);
    });

    test('Dart prologue: comments, annotations, library/part, multi-line and conditional imports are read', () {
      expect(ImportManifestCheck.dartDirectiveUris(_declaredPrologue), [
        'package:hello_pkg/hello_pkg.dart',
        'package:http/http.dart',
        'package:meta/meta.dart',
        'package:http/io_client.dart',
        'package:http/browser_client.dart',
      ]);
      final violations = ImportManifestCheck.checkDart(
        project: 'hello',
        pubspecContent: _importPubspec,
        files: const {'lib/a.dart': _declaredPrologue},
      );
      expect(violations, isEmpty);
    });

    test('Dart prologue: import text in a later string literal or after a declaration yields no signature', () {
      expect(ImportManifestCheck.dartDirectiveUris(_fixtureStrings), ['package:test/test.dart']);
      final violations = ImportManifestCheck.checkDart(
        project: 'hello',
        pubspecContent: _importPubspec,
        files: const {'test/context_test.dart': _fixtureStrings},
      );
      expect(violations, isEmpty);
      expect(violations.map((v) => v.manualTask), isEmpty);
    });

    test('Dart prologue: an undeclared real import still yields a signature', () {
      final violations = ImportManifestCheck.checkDart(
        project: 'hello',
        pubspecContent: _importPubspec,
        files: const {'bin/tool.dart': _undeclaredPrologue},
      );
      expect(violations.map((v) => v.package), ['path', 'io_only']);
      expect(violations.first.toSignature().code, 'undeclared_package');
      expect(violations.first.toSignature().file, 'hello/bin/tool.dart');
      expect(violations.map((v) => v.package), isNot(contains('ghost')));
    });

    test('TS: bare imports must be declared; relative, aliases, node: and built-ins are skipped', () {
      const pkg =
          '{"dependencies": {"react": "^18"}, "devDependencies": {"vitest": "^1"}, '
          '"peerDependencies": {"@scope/ui": "^2"}}';
      const files = {
        'src/main.tsx':
            "import React from 'react';\nimport { createRoot } from 'react-dom/client';\n"
            "import { Button } from '@scope/ui/button';\nimport x from '@other/pkg/x';\nimport a from './a';\n"
            "import b from '@/lib/b';\nimport fs from 'node:fs';\nimport path from 'path';\n",
        'src/main.test.ts': "import { it } from 'vitest';\n",
      };
      final ts = ImportManifestCheck.checkTs(project: 'web', packageJsonContent: pkg, files: files);
      expect(ts.map((v) => v.package), ['react-dom', '@other/pkg']);
      expect(ts.first.manifest, 'package.json');
      expect(ImportManifestCheck.bareSpecifierPackage('@scope/pkg/sub'), '@scope/pkg');
      expect(ImportManifestCheck.bareSpecifierPackage('~/x'), isNull);
    });
  });

  group('seam check', () {
    const ws = WorkspaceConfig(
      file: 'workspace.yaml',
      name: 'w',
      seams: [
        WorkspaceSeam(paths: ['api/lib/dto.dart', 'web/src/dto.ts'], keyPath: 'seams[0]'),
      ],
    );

    test('a lone seam change is a major finding', () {
      final findings = SeamCheck.check(ws, {'api/lib/dto.dart', 'api/lib/other.dart'});
      expect(findings, hasLength(1));
      expect(findings.single.severity, 'major');
      expect(findings.single.text, contains('web/src/dto.ts'));
      expect(findings.single.paths, ['api/lib/dto.dart', 'web/src/dto.ts']);
    });

    test('both sides or neither side changed is fine', () {
      expect(SeamCheck.check(ws, {'api/lib/dto.dart', 'web/src/dto.ts'}), isEmpty);
      expect(SeamCheck.check(ws, {'api/lib/other.dart'}), isEmpty);
    });
  });

  test('red-first recognizes new test files', () {
    expect(RedFirst.isTestFile('test/a_test.dart'), isTrue);
    expect(RedFirst.isTestFile('integration_test/app_test.dart'), isTrue);
    expect(RedFirst.isTestFile('src/x.test.tsx'), isTrue);
    expect(RedFirst.isTestFile('lib/a_test.dart'), isFalse);
    expect(
      RedFirst.addedTestFiles(const [
        ChangedFile(path: 'test/b_test.dart', status: 'added'),
        ChangedFile(path: 'test/a_test.dart', status: 'modified'),
        ChangedFile(path: 'lib/a.dart', status: 'added'),
      ]),
      ['test/b_test.dart'],
    );
  });

  test('the allowlist accepts stack commands with safe test file paths only', () {
    final allowlist = CommandAllowlist(stackCommands: {'fvm dart test'});
    expect(allowlist.isAllowed('fvm dart test test/a_test.dart test/b_test.dart'), isTrue);
    expect(allowlist.isAllowed('fvm dart test ../x_test.dart'), isFalse);
    expect(allowlist.isAllowed('fvm dart test test/a_test.dart; rm -rf /'), isFalse);
    expect(allowlist.isAllowed('fvm dart test lib/a.dart'), isFalse);
  });

  test('the gate step is registered', () {
    expect(const StepRegistry().create(const GateSpec(0, levels: ['static'])), isA<GateStep>());
  });
}
