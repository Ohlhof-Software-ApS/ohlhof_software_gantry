import 'dart:convert';
import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_kernel/gantry_platform_kernel.dart';
import 'package:gantry_platform_upper/gantry_platform_upper.dart';
import 'package:test/test.dart';

String _machine(String home) => '''
gantry: 0
name: test
home: "$home"
providers:
  claude:
    kind: anthropic
    keyEnv: GANTRY_TEST_KEY
toolchains:
  dart: fvm dart
''';

const _workspace = '''
gantry: 0
workspace: robust
projects:
  - name: pkg
    repo: /tmp/gantry-robust-test.git
    stack: dart
    scopes:
      write: [lib, test]
''';

const _run = '''
gantry: 0
run: gate robustness
intent: Gate robustness.
workspace: robust
routing:
  default: "claude:some-model"
steps:
  - gate:
      levels: [unit]
''';

const _failingLine = '00:03 +12 -1: test/foo_test.dart: greets blank names [E]';

String _bigOutput() {
  final sb = StringBuffer();
  for (var i = 0; i < 30; i++) {
    sb.writeln('00:01 +$i: test/foo_test.dart: passing test $i');
  }
  sb
    ..writeln(_failingLine)
    ..writeln("  Expected: 'Hello, friend!'")
    ..writeln("    Actual: 'Hello, !'");
  var n = 13;
  while (sb.length < 20000) {
    sb.writeln('00:05 +$n -1: test/bar_test.dart: another passing test number $n');
    n++;
  }
  sb.writeln('00:09 +$n -1: Some tests failed.');
  return sb.toString();
}

class _ScriptedRunner implements Runner {
  _ScriptedRunner(List<RunnerResult> script) : script = List.of(script);

  final List<RunnerResult> script;

  final List<RunnerJob> jobs = [];

  @override
  String get id => 'local';

  @override
  Future<RunnerResult> run(RunnerJob job, CancelToken cancel) async {
    jobs.add(job);
    return script.removeAt(0);
  }
}

void main() {
  late Directory tmp;
  late String root;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_gate_robust_');
    root = tmp.resolveSymbolicLinksSync();
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  void write(String rel, String content) {
    final f = File('$root/$rel');
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(content);
  }

  Future<ConfigBundle> load() {
    write('config/machine/machine.yaml', _machine('$root/home'));
    write('config/workspaces/robust/workspace.yaml', _workspace);
    write('config/workspaces/robust/runs/r.run.yaml', _run);
    return ConfigBundle.load(
      configRoot: '$root/config',
      runFile: '$root/config/workspaces/robust/runs/r.run.yaml',
      environment: const {},
    );
  }

  Future<StepContext> context(ConfigBundle bundle) async {
    final folder = await RunFolder.create(home: '$root/home', workspace: 'robust', run: 'gate robustness');
    return StepContext(
      bundle: bundle,
      folder: folder,
      state: RunState.fresh(runId: folder.runId),
      blackboard: <String, Object?>{},
      services: ServiceRegistry(),
      cancel: CancelToken(),
      stopRules: StopRuleTracker(bundle.run.stopRules),
      cost: CostTracker(estimateUsd: 0, multiplier: 3),
      escalations: EscalationStore(folder, pollInterval: const Duration(milliseconds: 10)),
      notifier: const NoOpRunNotifier(),
      clock: RunClock(0),
      runnerFactory: (role, step) => throw StateError('no AI call expected'),
    );
  }

  GateRunner gates(ConfigBundle bundle, _ScriptedRunner runner, StepContext ctx) => GateRunner(
    toolchains: ToolchainResolver(bundle.machine, parentEnvironment: const {}),
    runners: RunnerRegistry({'local': runner}),
    projectRootOf: (p) => '$root/ws/$p',
    baselineRootOf: (p) async => '$root/base/$p',
  )..attach(ctx);

  test('a 20,000-char output whose [E] line is in the first 4,000 chars parses via the full output', () async {
    final output = _bigOutput();
    expect(output.length, greaterThanOrEqualTo(20000));
    expect(output.indexOf('[E]'), lessThan(4000));
    expect(tailLog(output), isNot(contains('[E]')));

    write('ws/pkg/out.txt', output);
    const command = 'cat out.txt && exit 1';
    final runner = LocalRunner(allowlist: CommandAllowlist(stackCommands: [command]));
    final result = await runner.run(
      RunnerJob(
        runId: 'r',
        jobId: 'j',
        project: 'pkg',
        workingDirectory: '$root/ws/pkg',
        commands: [command],
        env: const {'PATH': '/usr/bin:/bin'},
      ),
      CancelToken(),
    );
    expect(result.status, RunnerStatus.failed, reason: result.log);
    expect(result.exitCode, 1);
    expect(result.log, isNot(contains('[E]')));
    expect(result.output, contains(_failingLine));
    expect(result.outputCapped, isFalse);

    final full = GateOutputParser.parse(result.output, exitCode: 1, project: 'pkg');
    expect(
      full.signatures.any(
        (s) => s.code == 'test_failure' && s.file == 'pkg/test/foo_test.dart' && s.message == 'greets blank names',
      ),
      isTrue,
    );
    final tailOnly = GateOutputParser.parse(result.log, exitCode: 1, project: 'pkg');
    expect(tailOnly.signatures.any((s) => s.message == 'greets blank names'), isFalse);
  });

  test('GateRunner parses the full output, not the stored tail', () async {
    final bundle = await load();
    final ctx = await context(bundle);
    final output = _bigOutput();
    final failed = RunnerResult(status: RunnerStatus.failed, exitCode: 1, log: tailLog(output), fullOutput: output);
    final runner = _ScriptedRunner([
      const RunnerResult(status: RunnerStatus.passed, exitCode: 0, log: 'All tests passed!'),
      failed,
      failed,
    ]);
    final report = await gates(bundle, runner, ctx).evaluate('pkg', 'unit');

    expect(report.status, GateStatus.red);
    expect(
      report.newSignatures.any((s) => s.code == 'test_failure' && s.message == 'greets blank names'),
      isTrue,
    );
    expect(report.tail.length, lessThanOrEqualTo(kGateTailChars));
    final stored = ctx.folder.readJson(report.file) as Map;
    expect(stored['status'], 'red');
  });

  test('capped output: marker inserted and a failed run without summary is never green', () async {
    final capped = capFullOutput('${'a' * 100}${'b' * 100}', maxChars: 50);
    expect(capped.capped, isTrue);
    expect(capped.text, contains(kOutputCappedMarker));
    expect(capped.text, startsWith('a'));
    expect(capped.text, endsWith('b'));
    expect(capFullOutput('short').capped, isFalse);

    final bundle = await load();
    final ctx = await context(bundle);
    final cappedRun = RunnerResult(
      status: RunnerStatus.failed,
      exitCode: 1,
      log: _failingLine,
      fullOutput: _failingLine,
      outputCapped: true,
    );
    final runner = _ScriptedRunner([
      const RunnerResult(status: RunnerStatus.failed, exitCode: 1, log: _failingLine),
      cappedRun,
      cappedRun,
    ]);
    final report = await gates(bundle, runner, ctx).evaluate('pkg', 'unit');
    expect(report.status, GateStatus.red);
    expect(report.newSignatures.map((s) => s.code), contains(kOutputCappedCode));
    expect(report.outputCapped, isTrue);
    expect((ctx.folder.readJson(report.file) as Map)['outputCapped'], isTrue);
  });

  test('an env-escalated gate run writes a report before the escalation', () async {
    final bundle = await load();
    final ctx = await context(bundle);
    final runner = _ScriptedRunner([
      const RunnerResult(status: RunnerStatus.passed, exitCode: 0, log: 'All tests passed!'),
      const RunnerResult(status: RunnerStatus.envFailure, exitCode: -1, log: '[runner:local] fvm not found on PATH'),
    ]);
    ctx.escalations.writeAnswer(
      EscalationAnswer(escalationId: '${ctx.folder.runId}.e1', optionId: 'abort', at: DateTime.now()),
    );
    final report = await gates(bundle, runner, ctx).evaluate('pkg', 'unit');

    expect(report.status, GateStatus.env);
    expect(report.aborted, isTrue);
    final files = Directory(ctx.folder.gatesDir)
        .listSync()
        .whereType<File>()
        .map((f) => f.uri.pathSegments.last)
        .where((n) => n.endsWith('_pkg_unit.json') && !n.startsWith('baseline_'))
        .toList()
      ..sort();
    expect(files, hasLength(2));
    final reports = [
      for (final n in files) jsonDecode(File('${ctx.folder.gatesDir}/$n').readAsStringSync()) as Map<String, dynamic>,
    ];
    for (final r in reports) {
      expect(r['status'], 'env');
      expect(r['envReason'], 'runner env_failure');
      expect(r['tail'], contains('fvm not found'));
    }
    final pending = reports.firstWhere((r) => r['aborted'] == false);
    expect(reports.where((r) => r['aborted'] == true), hasLength(1));
    final escalation = ctx.escalations.list().single;
    expect(escalation.escalationClass, EscalationClass.envFailure);
    expect(escalation.context, contains('${pending['file']}'));
  });

  test('an envPattern inside a failing test message does not classify as env', () {
    const output = '''
00:01 +0: test/net_test.dart: retries
00:02 +0 -1: test/net_test.dart: maps connection refused to a retry [E]
  Expected: 'Connection refused'
    Actual: 'timeout'
00:02 +0 -1: Some tests failed.
''';
    expect(GateOutputParser.hasTestRunnerMarkers(output), isTrue);
    final parsed = GateOutputParser.parse(output, exitCode: 1, project: 'pkg');
    expect(parsed.signatures.any((s) => s.message == 'maps connection refused to a retry'), isTrue);
    expect(
      envReasonOf(
        status: RunnerStatus.failed,
        exitCode: 1,
        output: output,
        unparsed: parsed.unparsed,
        envPatterns: const ['Connection refused'],
      ),
      isNull,
    );

    const summaryOnly = 'Failing tests:\n  test/net_test.dart: connection refused case\n';
    expect(GateOutputParser.hasTestRunnerMarkers(summaryOnly), isTrue);
    expect(
      envReasonOf(
        status: RunnerStatus.failed,
        exitCode: 1,
        output: summaryOnly,
        unparsed: false,
        envPatterns: const ['connection refused'],
      ),
      isNull,
    );

    const envOutput = 'Resolving dependencies...\nError: Connection refused while downloading the SDK\n';
    expect(GateOutputParser.hasTestRunnerMarkers(envOutput), isFalse);
    expect(
      envReasonOf(
        status: RunnerStatus.failed,
        exitCode: 1,
        output: envOutput,
        unparsed: true,
        envPatterns: const ['Connection refused'],
      ),
      'env pattern "Connection refused"',
    );
  });
}
