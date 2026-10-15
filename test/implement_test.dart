@TestOn('mac-os || linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:ohlhof_software_ai_core/routing.dart' show StageRunner;
import 'package:ohlhof_software_ai_core/schema.dart';
import 'package:ohlhof_software_gantry/gantry.dart';
import 'package:ohlhof_software_gantry/src/context/output_estimate.dart';
import 'package:test/test.dart';

import 'support/fake_provider.dart';

String _machine(String home) => '''
gantry: 0
name: test
home: "$home"
pathDirs: [/opt/homebrew/bin]
providers:
  claude:
    kind: anthropic
    keyEnv: GANTRY_TEST_KEY
toolchains:
  dart: fvm dart
prices:
  claude-opus-5-5: {in: 4, out: 20}
''';

const _workspace = '''
gantry: 0
workspace: hello
projects:
  - name: hello_pkg
    repo: /tmp/gantry-hello-test.git
    stack: dart
    scopes:
      write: [lib, test]
manualFiles: [pubspec.yaml]
''';

const _run = '''
gantry: 0
run: implement test
intent: Add a greeting function.
workspace: hello
plan: ../plans/hello.plan.json
routing:
  default: "claude:claude-opus-5-5"
steps:
  - implement:
      perWpGates: [static]
      fixAttempts: 3
  - report
''';

const _decisions = '''
decisions:
  - id: d1
    text: Greetings are always polite.
  - id: d2
    text: The greeting never prints to stdout.
''';

const _runDerive = '''
gantry: 0
run: implement test
intent: Add a greeting function.
workspace: hello
routing:
  default: "claude:claude-opus-5-5"
$_decisions
steps:
  - implement:
      mode: derive
  - report
''';

const _runPlanDecisions = '$_run$_decisions';

const _plan = '''
{
  "gantry": 0,
  "name": "Hello greeting",
  "goal": "Greet people.",
  "workPackages": [
    {
      "index": 1,
      "title": "Greeting function",
      "goal": "Add greeting(name).",
      "files": ["hello_pkg/lib/src/greeting.dart", "hello_pkg/test/greeting_test.dart"],
      "manualTasks": ["Run the hello example by hand"]
    }
  ]
}
''';

class _Fx {
  _Fx(this.root);

  final String root;

  String get home => '$root/home';

  String get runFile => '$root/config/workspaces/hello/runs/hello.run.yaml';

  void write(String rel, String content) {
    final f = File('$root/$rel');
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(content);
  }

  Future<ConfigBundle> load({String run = _run, String plan = _plan}) {
    write('config/machine/machine.yaml', _machine(home));
    write('config/workspaces/hello/workspace.yaml', _workspace);
    write('config/workspaces/hello/runs/hello.run.yaml', run);
    write('config/workspaces/hello/plans/hello.plan.json', plan);
    return ConfigBundle.load(configRoot: '$root/config', runFile: runFile, environment: const {});
  }

  Future<StepContext> context(ConfigBundle bundle, FakeProvider provider, {GateRunner? gates}) async {
    final folder = await RunFolder.create(home: home, workspace: 'hello', run: 'implement test');
    final services = ServiceRegistry();
    if (gates != null) services.register<GateRunner>(gates);
    final resolver = RunStageResolver(bundle.run.routing, bundle.machine);
    return StepContext(
      bundle: bundle,
      folder: folder,
      state: RunState.fresh(runId: folder.runId),
      blackboard: <String, Object?>{},
      services: services,
      cancel: CancelToken(),
      stopRules: StopRuleTracker(bundle.run.stopRules),
      cost: CostTracker(estimateUsd: 0, multiplier: 3),
      escalations: EscalationStore(folder),
      notifier: const NoOpRunNotifier(),
      clock: RunClock(0),
      runnerFactory: (role, step) => StageRunner(
        resolver: FixedRoleResolver(resolver, role),
        providers: {'claude': provider},
        sleep: (_) async {},
      ),
    );
  }
}

class _FakeGates extends GateRunner {
  _FakeGates(MachineConfig machine, List<GateReport> script)
    : script = List.of(script),
      super(
        toolchains: ToolchainResolver(machine, parentEnvironment: const {}),
        runners: RunnerRegistry(const {}),
        projectRootOf: (p) => p,
        baselineRootOf: (p) async => p,
      );

  final List<GateReport> script;

  final List<String> calls = [];

  @override
  Future<GateReport> evaluate(
    String project,
    String level, {
    String label = '',
    Set<String> onlyTestFiles = const {},
    List<Signature> extraNewSignatures = const [],
  }) async {
    calls.add('$project/$level');
    return script.removeAt(0);
  }
}

class _BodyStep implements RunStep {
  _BodyStep(this.body);

  final Future<void> Function(StepContext ctx) body;

  @override
  String get type => 'report';

  @override
  Future<StepOutcome> run(StepContext ctx) async {
    await body(ctx);
    return const StepOutcome.succeeded(note: 'committed');
  }
}

class _BodyRegistry extends StepRegistry {
  const _BodyRegistry(this.body);

  final Future<void> Function(StepContext ctx) body;

  @override
  RunStep create(StepSpec spec) => spec is ReportSpec ? _BodyStep(body) : super.create(spec);
}

Future<void> _git(List<String> args, String cwd) async {
  final r = await Process.run('git', [
    '-c',
    'user.name=Seed',
    '-c',
    'user.email=seed@example.com',
    ...args,
  ], workingDirectory: cwd);
  if (r.exitCode != 0) {
    throw StateError('git ${args.join(' ')} failed in $cwd:\n${r.stdout}\n${r.stderr}');
  }
}

Future<String?> _rev(String dir, String ref) async {
  final r = await Process.run('git', ['rev-parse', '--verify', '--quiet', ref], workingDirectory: dir);
  return r.exitCode == 0 ? '${r.stdout}'.trim() : null;
}

void _writeFiles(String dir, Map<String, String> files) {
  for (final e in files.entries) {
    final f = File('$dir/${e.key}');
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(e.value);
  }
}

/// A bare remote with default branch [branch] plus its seed clone.
Future<(String, String)> _remote(String root, String name, String branch) async {
  final bare = '$root/remotes/$name.git';
  Directory(bare).createSync(recursive: true);
  await _git(['init', '--bare', '--initial-branch=$branch', bare], root);
  final seed = '$root/seeds/$name';
  Directory(seed).createSync(recursive: true);
  await _git(['init', '--initial-branch=$branch', seed], root);
  await _git(['remote', 'add', 'origin', bare], seed);
  _writeFiles(seed, {'a.txt': 'one\n'});
  await _git(['add', '-A'], seed);
  await _git(['commit', '-q', '-m', 'seed'], seed);
  await _git(['push', '-q', 'origin', branch], seed);
  return (bare, seed);
}

Future<void> _commitBoth(StepContext ctx) async {
  final sandbox = ctx.services.get<WorkspaceSandbox>();
  for (final p in sandbox.projects) {
    final root = sandbox.projectRoot(p);
    File('$root/a.txt').writeAsStringSync('feature $p\n');
    await sandbox.git.commitAll(root, 'feature $p');
  }
}

Future<RunFolder> _mergeRun(
  String root,
  String alpha,
  String beta,
  Future<void> Function(StepContext ctx) body,
) async {
  final home = '$root/home';
  final cfg = '$root/mcfg';
  _writeFiles(cfg, {
    'machine/machine.yaml': '''
gantry: 0
name: test
home: "$home"
pathDirs: [/opt/homebrew/bin]
providers:
  claude:
    kind: anthropic
    keyEnv: GANTRY_TEST_KEY
''',
    'workspaces/mrg/workspace.yaml': '''
gantry: 0
workspace: mrg
projects:
  - name: alpha
    repo: "$alpha"
    stack: dart
    scopes:
      write: [lib]
  - name: beta
    repo: "$beta"
    stack: dart
    scopes:
      write: [lib]
''',
    'workspaces/mrg/runs/mrg.run.yaml': '''
gantry: 0
run: merge test
intent: Exercise the merge hook.
workspace: mrg
merge: auto
routing:
  default: "claude:claude-opus-5-5"
steps:
  - report
''',
  });
  final env = {'HOME': root, 'GIT_CONFIG_NOSYSTEM': '1'};
  final bundle = await ConfigBundle.load(
    configRoot: cfg,
    runFile: '$cfg/workspaces/mrg/runs/mrg.run.yaml',
    environment: env,
  );
  final built = buildEngine(
    bundle: bundle,
    home: home,
    environment: env,
    providers: const {},
    registry: _BodyRegistry(body),
  );
  final folder = await built.engine.prepare(home);
  expect(await built.engine.execute(folder), RunStatus.succeeded);
  return folder;
}

/// One skeleton work package (no details).
Map<String, Object?> _wp(
  int index,
  List<String> files,
  List<String> covers, {
  String title = 'Greeting function',
  List<Object?> acceptance = const <Object?>[],
}) => {
  'index': index,
  'title': title,
  'goal': 'Add greeting(name).',
  'deliverable': 'compiles',
  'files': files,
  'hubFiles': <Object?>[],
  'acceptance': acceptance,
  'covers': covers,
};

/// A skeleton answer; [openQuestions] adds the optional key when given.
Map<String, Object?> _skeleton(
  List<Map<String, Object?>> wps, {
  String summary = 'skeleton',
  List<Object?>? openQuestions,
}) => {
  'workPackages': wps,
  'openQuestions': ?openQuestions,
  'changeSummary': summary,
};

/// A skeleton answer with the single greeting package.
Map<String, Object?> _derived(List<String> covers) => _skeleton([
  _wp(1, ['hello_pkg/lib/src/greeting.dart'], covers),
]);

/// A details answer.
Map<String, Object?> _detailsJson(String details, {List<String> manualTasks = const []}) => {
  'details': details,
  'manualTasks': manualTasks,
};

/// An implement answer writing [file].
Map<String, Object?> _implemented(String file, String code) => {
  'files': [
    {'fileName': file, 'code': code},
  ],
  'manualTasks': <Object?>[],
  'newDependencies': <Object?>[],
  'decisionNotes': <Object?>[],
  'deleteFiles': <Object?>[],
  'summary': 'done',
};

/// One open question of a skeleton answer; [conflictsWith] adds the key when given.
Map<String, Object?> _question(String question, String recommendation, {List<String>? conflictsWith}) => {
  'question': question,
  'options': ['shared helper', 'one helper per caller'],
  'recommendation': recommendation,
  'conflictsWith': ?conflictsWith,
};

/// New owned files enough to exceed the built-in implement output budget.
List<String> _oversizedFiles() {
  final n = ModelProfile.builtIn.budgetFor('implement') ~/ outputTokensForChars(kNewFileAllowanceChars) + 2;
  return [for (var i = 0; i < n; i++) 'hello_pkg/lib/src/part_$i.dart'];
}

WpExecutor _attachExecutor(String root, StepContext ctx) =>
    WpExecutor(projectRootOf: (p) => '$root/ws/$p', commit: (p, m) async => true)..attach(ctx);

void main() {
  late Directory tmp;
  late String root;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_implement_');
    root = tmp.resolveSymbolicLinksSync();
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  test('Applier writes inside scopes and blocks manual files, outside-scope paths and unknown projects', () async {
    Directory('$root/ws/hello_pkg').createSync(recursive: true);
    const ws = WorkspaceConfig(
      file: 'workspace.yaml',
      name: 'hello',
      projects: [
        ProjectSpec(name: 'hello_pkg', repo: '/tmp/x', stack: 'dart', writeScopes: ['lib', 'test']),
      ],
      manualFiles: ['pubspec.yaml'],
    );
    final applier = Applier(workspace: ws, stacks: builtinStacks(), projectRootOf: (p) => '$root/ws/$p');
    final report = await applier.apply(const [
      GeneratedFile(fileName: 'hello_pkg/lib/src/greeting.dart', code: 'a\nb\n'),
      GeneratedFile(fileName: 'hello_pkg/lib/pubspec.yaml', code: 'name: x\n'),
      GeneratedFile(fileName: 'hello_pkg/bin/main.dart', code: 'void main() {}\n'),
      GeneratedFile(fileName: 'other/lib/a.dart', code: ''),
      GeneratedFile(fileName: 'hello_pkg/lib/../../escape.dart', code: ''),
    ]);
    expect(report.applied, hasLength(1));
    expect(report.applied.single.path, 'hello_pkg/lib/src/greeting.dart');
    expect(report.applied.single.created, isTrue);
    expect(report.applied.single.lines, 3);
    expect(File('$root/ws/hello_pkg/lib/src/greeting.dart').readAsStringSync(), 'a\nb\n');
    expect(report.touchedProjects, {'hello_pkg'});

    final reasons = {for (final s in report.skipped) s.path: s.reason};
    expect(reasons.keys, hasLength(4));
    expect(reasons['hello_pkg/lib/pubspec.yaml'], contains('read-only'));
    expect(reasons['hello_pkg/bin/main.dart'], contains('outside the write scopes'));
    expect(reasons['other/lib/a.dart'], contains('unknown project'));
    expect(reasons['hello_pkg/lib/../../escape.dart'], isNotNull);
    expect(File('$root/ws/hello_pkg/bin/main.dart').existsSync(), isFalse);
    expect(File('$root/ws/hello_pkg/lib/pubspec.yaml').existsSync(), isFalse);
  });

  test('manual tasks dedupe structurally by kind and normalized target, merging sources', () {
    final tasks = ManualTasks.dedupe([
      ManualTask(kind: 'env', target: 'CLAUDE_API_KEY', text: 'Export the key', sources: [2]),
      ManualTask(kind: 'ENV', target: '  claude_api_key ', text: 'Set it on the server', sources: [1]),
      ManualTask(kind: 'package', target: 'http', text: 'pub add http', sources: [1]),
      ManualTask(kind: 'weird', text: 'Check the logs'),
      ManualTask(kind: 'other', text: 'check   the LOGS', sources: [3]),
    ]);
    expect(tasks, hasLength(3));
    expect(tasks.first.kind, 'env');
    expect(tasks.first.text, 'Export the key');
    expect(tasks.first.sources, [1, 2]);
    expect(tasks.last.kind, 'other');
    expect(tasks.last.sources, [3]);

    final bb = <String, Object?>{};
    ManualTasks.addToBlackboard(bb, tasks);
    final merged = ManualTasks.addToBlackboard(bb, [ManualTask(kind: 'package', target: 'HTTP', text: 'x', sources: [4])]);
    expect(merged, hasLength(3));
    expect(merged.firstWhere((t) => t.kind == 'package').sources, [1, 4]);
    expect(ManualTasks.fromBlackboard(bb[ManualTasks.blackboardKey]), hasLength(3));
  });

  test('WpExecutor applies via the guard, reports blocked paths and stops on sameErrorTwice', () async {
    final fx = _Fx(root);
    fx.write('ws/hello_pkg/pubspec.yaml', 'name: hello_pkg\n');
    fx.write('ws/hello_pkg/lib/hello_pkg.dart', 'library;\n');
    final bundle = await fx.load();
    final output = {
      'files': [
        {'fileName': 'hello_pkg/lib/src/greeting.dart', 'code': "/// Greets.\nString greeting(String n) => 'Hi \$n';\n"},
        {'fileName': 'hello_pkg/pubspec.yaml', 'code': 'name: x\n'},
      ],
      'manualTasks': [
        {'kind': 'test', 'target': 'hello_pkg', 'text': 'Run the tests'},
      ],
      'newDependencies': <Object?>[],
      'summary': 'greeting added',
    };
    final provider = FakeProvider('claude', [output, output]);
    const sig = Signature(
      tool: 'analyze',
      file: 'hello_pkg/lib/src/greeting.dart',
      code: 'undefined_identifier',
      message: "Undefined name 'x'",
    );
    const red = GateReport(
      project: 'hello_pkg',
      level: 'static',
      status: GateStatus.red,
      newSignatures: [sig],
      tail: 'error x',
    );
    final gates = _FakeGates(bundle.machine, const [red, red]);
    final ctx = await fx.context(bundle, provider, gates: gates);
    final commits = <String>[];
    final executor = WpExecutor(
      projectRootOf: (p) => '$root/ws/$p',
      commit: (p, m) async {
        commits.add('$p:$m');
        return true;
      },
    )..attach(ctx);

    final result = await executor.execute(bundle.plan!.workPackages.single, perWpGates: const ['static'], fixAttempts: 3);
    expect(result.red, isTrue);
    expect(result.attempts, 2);
    expect(result.stopReason, contains('sameErrorTwice'));
    expect(provider.requests, hasLength(2));
    expect(provider.requests.first.input, isNot(contains('FIX ROUND')));
    expect(provider.requests.last.input, contains('FIX ROUND 2'));
    expect(provider.requests.last.input, contains('undefined_identifier'));
    expect(provider.requests.last.input, contains('WRITE POLICY'));
    expect(gates.calls, ['hello_pkg/static', 'hello_pkg/static']);
    expect(File('$root/ws/hello_pkg/lib/src/greeting.dart').existsSync(), isTrue);
    expect(result.skipped.map((s) => s.path), contains('hello_pkg/pubspec.yaml'));
    expect(commits.single, contains('WP 1 Greeting function'));

    final stops = ctx.folder.readEvents().where((e) => e.type == RunEventType.stopRule).toList();
    expect(stops, hasLength(1));
    expect(stops.single.data['rule'], 'sameErrorTwice');
    expect(File('${ctx.folder.path}/wps/wp_01_attempt_1.json').existsSync(), isTrue);
    expect(File('${ctx.folder.path}/wps/wp_01_attempt_2.json').existsSync(), isTrue);
    expect(ctx.folder.readEvents().any((e) => e.type == RunEventType.filesApplied), isTrue);

    final results = ctx.blackboard[WpExecutor.resultsKey] as List;
    expect((results.single as Map)['red'], isTrue);
    final tasks = ManualTasks.fromBlackboard(ctx.blackboard[ManualTasks.blackboardKey]);
    expect(tasks, hasLength(2));
    expect(tasks.firstWhere((t) => t.kind == 'test').sources, [1]);
    expect(executor.doneIndexes(), isEmpty);
  });

  group('decision coverage', () {
    test('derive with full coverage proceeds; covers persist and the WP prompt lists its decisions', () async {
      final fx = _Fx(root);
      fx.write('ws/hello_pkg/pubspec.yaml', 'name: hello_pkg\n');
      fx.write('ws/hello_pkg/lib/hello_pkg.dart', 'library;\n');
      final bundle = await fx.load(run: _runDerive);
      final provider = FakeProvider('claude', [
        _derived(['d1', 'd2']),
        _detailsJson('Add greeting(name) in lib/src/greeting.dart.'),
        {
          'files': [
            {'fileName': 'hello_pkg/lib/src/greeting.dart', 'code': "/// Greets politely.\nString greeting(String n) => 'Hello, \$n!';\n"},
          ],
          'manualTasks': <Object?>[],
          'newDependencies': <Object?>[],
          'decisionNotes': [
            {'id': 'd1', 'how': 'the greeting says Hello'},
            {'id': 'd2', 'how': 'it returns a string and prints nothing'},
          ],
          'deleteFiles': <Object?>[],
          'summary': 'greeting added',
        },
      ]);
      final ctx = await fx.context(bundle, provider);
      _attachExecutor(root, ctx);

      final outcome = await ImplementStep(bundle.run.stepsOf<ImplementSpec>().single).run(ctx);

      expect(outcome.status, StepStatus.succeeded, reason: outcome.note);
      expect(provider.requests, hasLength(3));
      expect(provider.requests[0].part, isA<DeriveSkeletonPart>());
      expect(provider.requests[1].part, isA<DeriveDetailsPart>());
      expect(provider.requests[2].part, isA<ImplementPart>());
      final deriveInput = provider.requests.first.input;
      expect(deriveInput, contains(kDecisionBlockHeading));
      expect(deriveInput, contains('[d2] The greeting never prints to stdout.'));
      expect(deriveInput, contains('Coverage rule'));
      expect(deriveInput, isNot(contains('DECISION COVERAGE GAP')));
      final wpInput = provider.requests.last.input;
      final wpSection = wpInput.substring(wpInput.indexOf('This WP must satisfy'));
      expect(wpSection, contains('[d1] Greetings are always polite.'));
      expect(wpSection, contains('[d2] The greeting never prints to stdout.'));
      expect(ctx.escalations.list(), isEmpty);

      final derived = ctx.folder.readJson('derived.plan.json') as Map;
      expect(((derived['workPackages'] as List).single as Map)['covers'], ['d1', 'd2']);
      final coverage = ctx.blackboard[ImplementStep.decisionCoverageKey] as List;
      expect(coverage.map((c) => (c as Map)['coveredBy']).toList(), [
        [1],
        [1],
      ]);
      final results = ctx.blackboard[WpExecutor.resultsKey] as List;
      final notes = (results.single as Map)['decisionNotes'] as List;
      expect(notes.map((n) => (n as Map)['id']).toList(), ['d1', 'd2']);
    });

    test('derive leaving a decision uncovered re-derives once, then escalates; abort fails the step', () async {
      final fx = _Fx(root);
      fx.write('ws/hello_pkg/pubspec.yaml', 'name: hello_pkg\n');
      fx.write('ws/hello_pkg/lib/hello_pkg.dart', 'library;\n');
      final bundle = await fx.load(run: _runDerive);
      final provider = FakeProvider('claude', [
        _derived(['d1']),
        _derived(['d1']),
      ]);
      final ctx = await fx.context(bundle, provider);
      _attachExecutor(root, ctx);
      EscalationStore(ctx.folder).writeAnswer(
        EscalationAnswer(escalationId: '${ctx.folder.runId}.e1', optionId: 'abort', at: DateTime.now()),
      );

      final outcome = await ImplementStep(bundle.run.stepsOf<ImplementSpec>().single).run(ctx);

      expect(outcome.status, StepStatus.failed);
      expect(outcome.note, contains('d2'));
      expect(provider.requests, hasLength(2));
      expect(provider.requests.every((r) => r.part is DeriveSkeletonPart), isTrue);
      expect(provider.requests.first.input, isNot(contains('DECISION COVERAGE GAP')));
      expect(provider.requests.last.input, contains('DECISION COVERAGE GAP'));
      expect(provider.requests.last.input, contains('- [d2] The greeting never prints to stdout.'));
      final escalation = ctx.escalations.list().single;
      expect(escalation.escalationClass, EscalationClass.other);
      expect(escalation.options.map((o) => o.id), ['proceed', 'abort']);
      expect(escalation.question, contains('d2'));
      expect(escalation.signature, 'decision_coverage:derive:d2');
      expect(ctx.blackboard[WpExecutor.resultsKey], isNull);
    });

    test('plan mode with an uncovered decision escalates directly without any AI call', () async {
      final fx = _Fx(root);
      fx.write('ws/hello_pkg/pubspec.yaml', 'name: hello_pkg\n');
      final bundle = await fx.load(run: _runPlanDecisions);
      final provider = FakeProvider('claude', const []);
      final ctx = await fx.context(bundle, provider);
      _attachExecutor(root, ctx);
      EscalationStore(ctx.folder).writeAnswer(
        EscalationAnswer(escalationId: '${ctx.folder.runId}.e1', optionId: 'abort', at: DateTime.now()),
      );

      final outcome = await ImplementStep(bundle.run.stepsOf<ImplementSpec>().single).run(ctx);

      expect(outcome.status, StepStatus.failed);
      expect(provider.requests, isEmpty);
      final escalation = ctx.escalations.list().single;
      expect(escalation.escalationClass, EscalationClass.other);
      expect(escalation.signature, 'decision_coverage:plan:d1,d2');
      expect(escalation.context, contains('NOT COVERED'));
    });

    test('answer decisions are not required to be covered', () {
      final required = DecisionCoverage.requiredDecisions(const [
        RunDecision(id: 'd1', text: 'one'),
        RunDecision(id: 'a1', text: 'retry', source: 'run.e1'),
        RunDecision(id: 'd1', text: 'dup', source: 'plan'),
      ]);
      expect(required.map((d) => d.id), ['d1']);
    });
  });

  group('two-phase derive', () {
    test('a skeleton plus one details call per WP assemble the unchanged derived.plan.json shape', () async {
      final fx = _Fx(root);
      fx.write('ws/hello_pkg/pubspec.yaml', 'name: hello_pkg\n');
      fx.write('ws/hello_pkg/lib/hello_pkg.dart', 'library;\n');
      final bundle = await fx.load(run: _runDerive);
      final provider = FakeProvider('claude', [
        _skeleton([
          _wp(1, ['hello_pkg/lib/src/greeting.dart'], ['d1']),
          _wp(
            2,
            ['hello_pkg/test/greeting_test.dart'],
            ['d2'],
            title: 'Greeting test',
            acceptance: [
              {'kind': 'code', 'project': '', 'command': '', 'text': 'a test exercises greeting'},
            ],
          ),
        ], summary: 'two packages'),
        _detailsJson('Add greeting(name) in lib/src/greeting.dart.', manualTasks: ['Run the example by hand']),
        _detailsJson('Test greeting(name) without printing.'),
        _implemented('hello_pkg/lib/src/greeting.dart', "/// Greets.\nString greeting(String n) => 'Hello, \$n!';\n"),
        _implemented('hello_pkg/test/greeting_test.dart', 'void main() {}\n'),
      ]);
      final ctx = await fx.context(bundle, provider);
      _attachExecutor(root, ctx);

      final outcome = await ImplementStep(bundle.run.stepsOf<ImplementSpec>().single).run(ctx);

      expect(outcome.status, StepStatus.succeeded, reason: outcome.note);
      expect(provider.requests, hasLength(5));
      expect(provider.requests[0].part, isA<DeriveSkeletonPart>());
      expect(provider.requests[1].part, isA<DeriveDetailsPart>());
      expect(provider.requests[2].part, isA<DeriveDetailsPart>());
      expect(provider.requests[3].part, isA<ImplementPart>());
      expect(provider.requests[4].part, isA<ImplementPart>());
      expect(provider.requests[0].input, contains('OUTPUT BUDGET'));
      final details1 = provider.requests[1].input;
      expect(details1, contains('PLAN SKELETON'));
      expect(details1, contains('WP 2 Greeting test'));
      expect(details1.substring(details1.indexOf(DeriveDetailsPart.wpHeading)), contains('WP 1 — Greeting function'));
      final details2 = provider.requests[2].input;
      expect(details2.substring(details2.indexOf(DeriveDetailsPart.wpHeading)), contains('WP 2 — Greeting test'));
      expect(provider.requests[3].input, contains('Add greeting(name) in lib/src/greeting.dart.'));

      final derived = ctx.folder.readJson('derived.plan.json') as Map;
      expect(derived.keys.toSet(), {'gantry', 'name', 'goal', 'workPackages', 'changeSummary'});
      expect(derived['changeSummary'], 'two packages');
      final wps = [for (final w in derived['workPackages'] as List) w as Map];
      expect(wps.map((w) => w['index']).toList(), [1, 2]);
      expect(wps.first['details'], 'Add greeting(name) in lib/src/greeting.dart.');
      expect(wps.first['manualTasks'], ['Run the example by hand']);
      expect(wps.first['covers'], ['d1']);
      expect(wps.last['details'], 'Test greeting(name) without printing.');
      expect(wps.last['covers'], ['d2']);
      expect(wps.last['acceptance'], [
        {'kind': 'code', 'project': '', 'command': '', 'text': 'a test exercises greeting'},
      ]);
      final parsed = PlanConfig.fromMap(Map<String, dynamic>.from(derived), 'derived.plan.json', <ValidationIssue>[]);
      expect(parsed.workPackages.map((w) => w.title).toList(), ['Greeting function', 'Greeting test']);
      expect(parsed.workPackages.first.files, ['hello_pkg/lib/src/greeting.dart']);
      expect(ctx.blackboard[ImplementStep.derivedPlanKey], isA<Map>());
      expect(File('${ctx.folder.path}/${ImplementStep.skeletonFile}').existsSync(), isTrue);
      final tasks = ManualTasks.fromBlackboard(ctx.blackboard[ManualTasks.blackboardKey]);
      expect(tasks.map((t) => t.text), contains('Run the example by hand'));
      expect(ctx.escalations.list(), isEmpty);
    });

    test('an oversized WP triggers one re-skeleton with the split note, then an escalation; abort fails', () async {
      final fx = _Fx(root);
      fx.write('ws/hello_pkg/pubspec.yaml', 'name: hello_pkg\n');
      fx.write('ws/hello_pkg/lib/hello_pkg.dart', 'library;\n');
      final bundle = await fx.load(run: _runDerive);
      final big = _oversizedFiles();
      final provider = FakeProvider('claude', [
        _skeleton([_wp(1, big, ['d1', 'd2'], title: 'Everything at once')]),
        _skeleton([_wp(1, big, ['d1', 'd2'], title: 'Everything at once')]),
      ]);
      final ctx = await fx.context(bundle, provider);
      _attachExecutor(root, ctx);
      EscalationStore(ctx.folder).writeAnswer(
        EscalationAnswer(escalationId: '${ctx.folder.runId}.e1', optionId: 'abort', at: DateTime.now()),
      );

      final outcome = await ImplementStep(bundle.run.stepsOf<ImplementSpec>().single).run(ctx);

      expect(outcome.status, StepStatus.failed);
      expect(outcome.note, contains('output budget'));
      expect(provider.requests, hasLength(2));
      expect(provider.requests.every((r) => r.part is DeriveSkeletonPart), isTrue);
      expect(provider.requests.first.input, isNot(contains('SPLIT THESE WORK PACKAGES')));
      final second = provider.requests.last.input;
      expect(second, contains('SPLIT THESE WORK PACKAGES'));
      expect(second, contains('WP 1 "Everything at once"'));
      expect(second, contains('part 1'));
      final escalation = ctx.escalations.list().single;
      expect(escalation.escalationClass, EscalationClass.other);
      expect(escalation.options.map((o) => o.id), ['proceed', 'abort']);
      expect(escalation.question, contains('WP 1'));
      expect(escalation.signature, 'output_fit:derive:1');
      expect(ctx.blackboard[WpExecutor.resultsKey], isNull);
      expect(ctx.blackboard[ImplementStep.derivedPlanKey], isNull);
    });

    test('plan mode with an oversized WP escalates directly without any AI call', () async {
      final fx = _Fx(root);
      fx.write('ws/hello_pkg/pubspec.yaml', 'name: hello_pkg\n');
      final plan = jsonEncode({
        'gantry': 0,
        'name': 'Big',
        'goal': 'Too big.',
        'workPackages': [
          {'index': 1, 'title': 'Everything at once', 'goal': 'All of it.', 'files': _oversizedFiles()},
        ],
      });
      final bundle = await fx.load(plan: plan);
      final provider = FakeProvider('claude', const []);
      final ctx = await fx.context(bundle, provider);
      _attachExecutor(root, ctx);
      EscalationStore(ctx.folder).writeAnswer(
        EscalationAnswer(escalationId: '${ctx.folder.runId}.e1', optionId: 'abort', at: DateTime.now()),
      );

      final outcome = await ImplementStep(bundle.run.stepsOf<ImplementSpec>().single).run(ctx);

      expect(outcome.status, StepStatus.failed);
      expect(outcome.note, contains('output budget'));
      expect(provider.requests, isEmpty);
      final escalation = ctx.escalations.list().single;
      expect(escalation.escalationClass, EscalationClass.other);
      expect(escalation.signature, 'output_fit:plan:1');
      expect(escalation.context, contains('part 1'));
    });
  });

  group('open questions and prompt rules', () {
    test('open questions escalate once before any details call; the answer reaches the details prompt', () async {
      final fx = _Fx(root);
      fx.write('ws/hello_pkg/pubspec.yaml', 'name: hello_pkg\n');
      fx.write('ws/hello_pkg/lib/hello_pkg.dart', 'library;\n');
      final bundle = await fx.load(run: _runDerive);
      final provider = FakeProvider('claude', [
        _skeleton(
          [
            _wp(1, ['hello_pkg/lib/src/greeting.dart'], ['d1', 'd2']),
          ],
          openQuestions: [
            _question('Should the greeting share a helper with the farewell?', 'shared helper', conflictsWith: ['d2']),
          ],
        ),
        _detailsJson('Add greeting(name).'),
        _implemented('hello_pkg/lib/src/greeting.dart', "/// Greets.\nString greeting(String n) => 'Hello, \$n!';\n"),
      ]);
      final ctx = await fx.context(bundle, provider);
      _attachExecutor(root, ctx);
      EscalationStore(ctx.folder).writeAnswer(
        EscalationAnswer(
          escalationId: '${ctx.folder.runId}.e1',
          optionId: 'proceed',
          text: 'Keep one helper per caller, no sharing.',
          at: DateTime.now(),
        ),
      );

      final outcome = await ImplementStep(bundle.run.stepsOf<ImplementSpec>().single).run(ctx);

      expect(outcome.status, StepStatus.succeeded, reason: outcome.note);
      final escalation = ctx.escalations.list().single;
      expect(escalation.escalationClass, EscalationClass.sharedVsSplit);
      expect(escalation.options.map((o) => o.id), ['proceed', 'abort']);
      expect(escalation.question, contains('share a helper with the farewell'));
      expect(escalation.context, contains('shared helper'));
      expect(escalation.context, contains('   recommendation: shared helper ⚠ conflicts with [d2]'));
      expect(escalation.signature, startsWith(ImplementStep.openQuestionsSignaturePrefix));
      expect(provider.requests, hasLength(3));
      expect(provider.requests[0].part, isA<DeriveSkeletonPart>());
      expect(provider.requests[0].input, isNot(contains('Keep one helper per caller')));
      expect(provider.requests[1].part, isA<DeriveDetailsPart>());
      final details = provider.requests[1].input;
      expect(details, contains(kDecisionBlockHeading));
      expect(details, contains('Keep one helper per caller, no sharing.'));
      expect(ctx.decisions.where((d) => d.fromAnswer && d.isConstraint), hasLength(1));
      final derived = ctx.folder.readJson('derived.plan.json') as Map;
      expect(derived.keys.toSet(), {'gantry', 'name', 'goal', 'workPackages', 'changeSummary'});
      final skeleton = ctx.folder.readJson(ImplementStep.skeletonFile) as Map;
      expect(skeleton['openQuestions'], hasLength(1));
      expect(((skeleton['openQuestions'] as List).single as Map)['conflictsWith'], ['d2']);
    });

    test('proceed without text records the recommendations as a constraint for the details prompt', () async {
      final fx = _Fx(root);
      fx.write('ws/hello_pkg/pubspec.yaml', 'name: hello_pkg\n');
      fx.write('ws/hello_pkg/lib/hello_pkg.dart', 'library;\n');
      final bundle = await fx.load(run: _runDerive);
      final provider = FakeProvider('claude', [
        _skeleton(
          [
            _wp(1, ['hello_pkg/lib/src/greeting.dart'], ['d1', 'd2']),
          ],
          openQuestions: [_question('Where does the punctuation come from?', 'a constant in greeting.dart')],
        ),
        _detailsJson('Add greeting(name).'),
        _implemented('hello_pkg/lib/src/greeting.dart', "/// Greets.\nString greeting(String n) => 'Hello, \$n!';\n"),
      ]);
      final ctx = await fx.context(bundle, provider);
      _attachExecutor(root, ctx);
      EscalationStore(ctx.folder).writeAnswer(
        EscalationAnswer(escalationId: '${ctx.folder.runId}.e1', optionId: 'proceed', at: DateTime.now()),
      );

      final outcome = await ImplementStep(bundle.run.stepsOf<ImplementSpec>().single).run(ctx);

      expect(outcome.status, StepStatus.succeeded, reason: outcome.note);
      expect(provider.requests[1].part, isA<DeriveDetailsPart>());
      expect(provider.requests[1].input, contains('a constant in greeting.dart'));
      expect(ctx.decisions.where((d) => d.fromAnswer && d.isConstraint), hasLength(1));
      expect(ctx.escalations.list().single.context, isNot(contains('⚠')));
    });

    test('abort on the open questions fails the step before any details call', () async {
      final fx = _Fx(root);
      fx.write('ws/hello_pkg/pubspec.yaml', 'name: hello_pkg\n');
      fx.write('ws/hello_pkg/lib/hello_pkg.dart', 'library;\n');
      final bundle = await fx.load(run: _runDerive);
      final provider = FakeProvider('claude', [
        _skeleton(
          [
            _wp(1, ['hello_pkg/lib/src/greeting.dart'], ['d1', 'd2']),
          ],
          openQuestions: [_question('Clear the cache on logout or keep it?', 'clear it')],
        ),
      ]);
      final ctx = await fx.context(bundle, provider);
      _attachExecutor(root, ctx);
      EscalationStore(ctx.folder).writeAnswer(
        EscalationAnswer(escalationId: '${ctx.folder.runId}.e1', optionId: 'abort', at: DateTime.now()),
      );

      final outcome = await ImplementStep(bundle.run.stepsOf<ImplementSpec>().single).run(ctx);

      expect(outcome.status, StepStatus.failed);
      expect(outcome.note, contains('open questions'));
      expect(provider.requests, hasLength(1));
      expect(ctx.blackboard[ImplementStep.derivedPlanKey], isNull);
    });

    test('an empty openQuestions list changes nothing', () async {
      final fx = _Fx(root);
      fx.write('ws/hello_pkg/pubspec.yaml', 'name: hello_pkg\n');
      fx.write('ws/hello_pkg/lib/hello_pkg.dart', 'library;\n');
      final bundle = await fx.load(run: _runDerive);
      final provider = FakeProvider('claude', [
        _skeleton([
          _wp(1, ['hello_pkg/lib/src/greeting.dart'], ['d1', 'd2']),
        ], openQuestions: <Object?>[]),
        _detailsJson('Add greeting(name).'),
        _implemented('hello_pkg/lib/src/greeting.dart', "/// Greets.\nString greeting(String n) => 'Hello, \$n!';\n"),
      ]);
      final ctx = await fx.context(bundle, provider);
      _attachExecutor(root, ctx);

      final outcome = await ImplementStep(bundle.run.stepsOf<ImplementSpec>().single).run(ctx);

      expect(outcome.status, StepStatus.succeeded, reason: outcome.note);
      expect(ctx.escalations.list(), isEmpty);
      expect(provider.requests, hasLength(3));
      final skeleton = ctx.folder.readJson(ImplementStep.skeletonFile) as Map;
      expect(skeleton.containsKey('openQuestions'), isFalse);
    });

    test('the skeleton schema and prompt carry open questions and the exemplar rule', () {
      const part = DeriveSkeletonPart();
      expect(part.properties.map((p) => p.name), contains('openQuestions'));
      expect(part.systemInstructions, contains(kExemplarRule));
      expect(part.systemInstructions, contains('follow WP n'));
      expect(part.systemInstructions, contains('openQuestions'));
      final parsed = DerivePart.parse({
        'workPackages': <Object?>[],
        'openQuestions': [
          _question('Q?', 'R'),
          {'question': '', 'options': <Object?>[], 'recommendation': 'x'},
        ],
        'changeSummary': '',
      }, name: 'n');
      expect(parsed.openQuestions.single.question, 'Q?');
      expect(parsed.openQuestions.single.recommendation, 'R');
      expect(parsed.openQuestions.single.conflictsWith, isEmpty);
      expect(parsed.raw.containsKey('openQuestions'), isFalse);
    });

    test('the skeleton instructions require test-file ownership and open questions for ownership doubts', () {
      final instructions = const DeriveSkeletonPart().systemInstructions;
      expect(instructions, contains('test helper'));
      expect(instructions, contains('files or hubFiles'));
      expect(instructions, contains('open question'));
      expect(instructions, contains('acceptance tests need'));
      expect(instructions, contains('conflictsWith'));
    });

    test('the openQuestions items schema carries conflictsWith as an array of strings', () {
      const part = DeriveSkeletonPart();
      final oq = part.properties.firstWhere((p) => p.name == 'openQuestions') as ArrayProperty;
      final conflicts = oq.objectProperties!['conflictsWith'];
      expect(conflicts, isA<ArrayProperty>());
      expect((conflicts! as ArrayProperty).itemsType, JsonPropertyType.string);
      expect(oq.requiredItemProperties, isNull);
      expect(jsonEncode(oq.toSchema(SchemaDialect.openaiStrict)), contains('conflictsWith'));
    });

    test('SkeletonOpenQuestion parses conflictsWith tolerantly and round-trips through toJson', () {
      final questions = SkeletonOpenQuestion.parseList([
        {
          'question': 'Q',
          'options': ['a'],
          'recommendation': 'a',
          'conflictsWith': ['d1', 'd2', ' d1 ', ''],
        },
        {'question': 'R'},
        {'question': 'S', 'conflictsWith': 'd3'},
      ]);
      expect(questions, hasLength(3));
      expect(questions[0].conflictsWith, ['d1', 'd2']);
      expect(questions[1].conflictsWith, isEmpty);
      expect(questions[2].conflictsWith, isEmpty);

      final json = questions[0].toJson();
      expect(json['conflictsWith'], ['d1', 'd2']);
      expect(questions[1].toJson()['conflictsWith'], isEmpty);

      final again = SkeletonOpenQuestion.parseList([json]).single;
      expect(again.question, questions[0].question);
      expect(again.options, questions[0].options);
      expect(again.recommendation, questions[0].recommendation);
      expect(again.conflictsWith, questions[0].conflictsWith);
    });

    test('the escalation recommendation line shows the conflict marker only for a non-empty list', () {
      const conflicting = SkeletonOpenQuestion(question: 'Q', recommendation: 'use X', conflictsWith: ['d1', 'd2']);
      final line = ImplementStep.recommendationLine(conflicting);
      expect(line, '   recommendation: use X ⚠ conflicts with [d1, d2]');
      expect(line, contains('⚠ conflicts with [d1, d2]'));
      expect(line, contains('use X'));

      const clean = SkeletonOpenQuestion(question: 'Q', recommendation: 'use X');
      expect(ImplementStep.recommendationLine(clean), '   recommendation: use X');
      expect(ImplementStep.recommendationLine(clean), isNot(contains('⚠')));

      const noRecommendation = SkeletonOpenQuestion(question: 'Q', conflictsWith: ['d1']);
      expect(ImplementStep.recommendationLine(noRecommendation), '   recommendation: (none) ⚠ conflicts with [d1]');
    });

    test('the shared preamble carries the pragmatism rule', () {
      const rule =
          'Prefer the simplest code that satisfies the decisions. No new abstraction, interface, dependency-injection layer or config option unless a decision or an existing pattern requires it.';
      expect(kPragmatismRule, rule);
      expect(kGantryPreamble, contains(rule));
      expect(const ImplementPart().systemInstructions, contains(rule));
    });
  });

  test('REPORT.md contains every section', () async {
    final fx = _Fx(root);
    final bundle = await fx.load();
    final ctx = await fx.context(bundle, FakeProvider('claude', const []));
    ctx.blackboard
      ..['runBranch'] = 'gantry/x'
      ..['targetBranches'] = {'hello_pkg': 'main'}
      ..['findings'] = [
        {'severity': 'major', 'source': 'seam_check', 'text': 'seam changed on one side only'},
      ]
      ..['manualTasks'] = [
        ManualTask(kind: 'env', target: 'CLAUDE_API_KEY', text: 'Export the key', sources: [1]).toJson(),
      ]
      ..['finalGates'] = [
        const GateReport(project: 'hello_pkg', level: 'static', status: GateStatus.green).toJson(includeTail: false),
      ]
      ..['wpResults'] = [
        const WpResult(index: 1, title: 'Greeting function', red: false, summary: 'done').toJson(),
      ];
    ctx.state.putStepResult(const StepResult(index: 0, type: 'implement', status: 'succeeded', note: '1 WP'));

    final md = await ReportBuilder.build(ctx);
    for (final heading in const [
      '## 1. Intent',
      '## 2. Outcome',
      '## 3. Per-step summary',
      '## 4. Files changed',
      '## 5. Gates',
      '## 6. Findings',
      '## 7. Escalations and answers',
      '## 8. Parked manual tasks',
      '## 9. Cost and duration',
      '## 10. Proposed knowledge updates',
      '## 11. Pointers',
    ]) {
      expect(md, contains(heading));
    }
    expect(md, contains('- Status: succeeded'));
    expect(md, contains('- Merge: manual'));
    expect(md, contains('| hello_pkg | gantry/x | main |'));
    expect(md, contains('seam changed on one side only'));
    expect(md, contains('CLAUDE_API_KEY'));
    expect(md, contains('Run the hello example by hand'));
    expect(md, contains('WP 1 Greeting function: green'));
    expect(md.length, lessThanOrEqualTo(ReportBuilder.maxChars));

    final outcome = await const ReportStep().run(ctx);
    expect(outcome.status, StepStatus.succeeded);
    expect(File(ctx.folder.reportPath).readAsStringSync(), contains('## 11. Pointers'));
  });

  test('REPORT section 9 prices failed calls with reported usage and counts the rest as unknown', () async {
    final fx = _Fx(root);
    final bundle = await fx.load();
    final ctx = await fx.context(bundle, FakeProvider('claude', const []));
    ctx.folder
      ..append(RunEventType.callFinished, {
        'role': 'implement',
        'ok': true,
        'model': 'claude-opus-5-5',
        'attempts': 1,
        'inputTokens': 500,
        'outputTokens': 100,
        'thoughtsTokens': 0,
        'costUsd': 0.004,
        'file': 'calls/0001_implement_implement.json',
      })
      ..append(RunEventType.callFinished, {
        'role': 'implement',
        'ok': false,
        'model': 'claude-opus-5-5',
        'attempts': 1,
        'detailsCode': 'OUTPUT_TRUNCATED',
        'inputTokens': 1000,
        'outputTokens': 64000,
        'thoughtsTokens': 0,
        'costUsd': 1.284,
        'file': 'calls/0002_implement_implement_FAILED.json',
      })
      ..append(RunEventType.callFinished, {
        'role': 'implement',
        'ok': false,
        'model': 'claude-opus-5-5',
        'attempts': 3,
        'detailsCode': 'NETWORK_FAILURE',
        'inputTokens': null,
        'outputTokens': null,
        'thoughtsTokens': null,
        'costUsd': null,
        'file': 'calls/0003_implement_implement_FAILED.json',
      });

    final md = await ReportBuilder.build(ctx);
    final section = md.substring(md.indexOf('## 9. Cost and duration'), md.indexOf('## 10. Proposed knowledge updates'));
    expect(section, contains('- AI calls: 1; 2 failed (1 with reported usage, priced; 1 without reported usage'));
    expect(section, contains('| implement | claude-opus-5-5 | 1 (+1 failed) | 1500 | 64100 |'));
    expect(section, contains('Failed calls whose usage the provider reported are priced'));
    expect(section, contains('OUTPUT_TRUNCATED'));
    expect(section, isNot(contains('no usage known')));
  });

  group('MergeHook', () {
    test('one conflicting repo: nothing is merged anywhere and both run branches are pushed', () async {
      final (alpha, _) = await _remote(root, 'alpha', 'main');
      final (beta, betaSeed) = await _remote(root, 'beta', 'master');
      final alphaMainBefore = await _rev(alpha, 'refs/heads/main');
      final folder = await _mergeRun(root, alpha, beta, (ctx) async {
        await _commitBoth(ctx);
        File('$betaSeed/a.txt').writeAsStringSync('upstream\n');
        await _git(['commit', '-q', '-am', 'upstream'], betaSeed);
        await _git(['push', '-q', 'origin', 'master'], betaSeed);
      });

      final merge = folder.readArtifacts()['merge'] as Map;
      expect(merge['status'], 'skipped_conflict');
      expect((merge['conflicts'] as Map).keys, ['beta']);
      expect(await _rev(alpha, 'refs/heads/main'), alphaMainBefore);
      final branch = 'refs/heads/gantry/${folder.runId}';
      expect(await _rev(alpha, branch), isNotNull);
      expect(await _rev(beta, branch), isNotNull);
      final findings = folder.readArtifacts()['findings'] as List;
      expect(findings.any((f) => '${(f as Map)['text']}'.contains('merge conflict in beta')), isTrue);
    });

    test('both clean: merges and pushes both targets (main and master), run branches stay local', () async {
      final (alpha, _) = await _remote(root, 'alpha', 'main');
      final (beta, _) = await _remote(root, 'beta', 'master');
      final folder = await _mergeRun(root, alpha, beta, _commitBoth);

      final merge = folder.readArtifacts()['merge'] as Map;
      expect(merge['status'], 'merged');
      expect(merge['targetBranches'], {'alpha': 'main', 'beta': 'master'});
      expect(await _rev(alpha, 'refs/heads/main'), await _rev('${folder.path}/ws/alpha', 'HEAD'));
      expect(await _rev(beta, 'refs/heads/master'), await _rev('${folder.path}/ws/beta', 'HEAD'));
      final branch = 'refs/heads/gantry/${folder.runId}';
      expect(await _rev(alpha, branch), isNull);
      expect(await _rev(beta, branch), isNull);
    });
  });
}
