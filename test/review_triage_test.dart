import 'dart:io';

import 'package:ohlhof_software_ai_core/routing.dart' show StageRunner;
import 'package:ohlhof_software_gantry/gantry.dart';
import 'package:test/test.dart';

import 'support/fake_provider.dart';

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
prices:
  claude-opus-5-5: {in: 4, out: 20}
''';

const _workspace = '''
gantry: 0
workspace: hello
projects:
  - name: hello_pkg
    repo: /tmp/gantry-review-test.git
    stack: dart
    scopes:
      write: [lib, test]
manualFiles: [pubspec.yaml]
''';

const _run = '''
gantry: 0
run: review triage test
intent: Add a greeting function.
workspace: hello
plan: ../plans/hello.plan.json
routing:
  default: "claude:claude-opus-5-5"
steps:
  - capture:
      command: ./tool/shot.sh
      outputs: ["out/*.png"]
  - implement:
      perWpGates: [static]
  - gate:
      levels: [static]
  - triage:
      escalate: [contract_change]
  - review: {}
  - report
''';

const _plan = '''
{
  "gantry": 0,
  "name": "Hello greeting",
  "goal": "Greet people.",
  "workPackages": [
    {
      "index": 1,
      "title": "Greeting function",
      "files": ["hello_pkg/lib/src/greeting.dart", "hello_pkg/test/greeting_test.dart"]
    }
  ]
}
''';

const _greeting = "/// Greets.\nString greeting(String name) => 'Hello, \$name!';\n";

const _sig = Signature(
  tool: 'analyze',
  file: 'hello_pkg/lib/src/greeting.dart',
  code: 'undefined_identifier',
  message: "Undefined name 'x'",
);

const _red = GateReport(
  project: 'hello_pkg',
  level: 'static',
  status: GateStatus.red,
  newSignatures: [_sig],
  tail: 'error x',
);

const _green = GateReport(project: 'hello_pkg', level: 'static', status: GateStatus.green);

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

class _CaptureRunner implements Runner {
  final List<RunnerJob> jobs = [];

  @override
  String get id => 'local';

  @override
  Future<RunnerResult> run(RunnerJob job, CancelToken cancel) async {
    jobs.add(job);
    final f = File('${job.workingDirectory}/out/shot.png');
    f.parent.createSync(recursive: true);
    f.writeAsStringSync('png');
    return RunnerResult(
      status: RunnerStatus.passed,
      exitCode: 0,
      log: 'shot taken',
      artifacts: collectArtifacts(job.workingDirectory, job.artifacts),
    );
  }
}

class _Fx {
  _Fx(this.root);

  final String root;

  String get home => '$root/home';

  void write(String rel, String content) {
    final f = File('$root/$rel');
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(content);
  }

  Future<ConfigBundle> load() {
    write('config/machine/machine.yaml', _machine(home));
    write('config/workspaces/hello/workspace.yaml', _workspace);
    write('config/workspaces/hello/runs/rt.run.yaml', _run);
    write('config/workspaces/hello/plans/hello.plan.json', _plan);
    return ConfigBundle.load(
      configRoot: '$root/config',
      runFile: '$root/config/workspaces/hello/runs/rt.run.yaml',
      environment: const {},
    );
  }

  Future<StepContext> context(
    ConfigBundle bundle,
    FakeProvider provider, {
    GateRunner? gates,
    List<String>? commits,
  }) async {
    final folder = await RunFolder.create(home: home, workspace: 'hello', run: 'review triage test');
    final services = ServiceRegistry();
    if (gates != null) services.register<GateRunner>(gates);
    final resolver = RunStageResolver(bundle.run.routing, bundle.machine);
    final ctx = StepContext(
      bundle: bundle,
      folder: folder,
      state: RunState.fresh(runId: folder.runId),
      blackboard: <String, Object?>{},
      services: services,
      cancel: CancelToken(),
      stopRules: StopRuleTracker(bundle.run.stopRules),
      cost: CostTracker(estimateUsd: 0, multiplier: 3),
      escalations: EscalationStore(folder, pollInterval: const Duration(milliseconds: 10)),
      notifier: const NoOpRunNotifier(),
      clock: RunClock(0),
      runnerFactory: (role, step) => StageRunner(
        resolver: FixedRoleResolver(resolver, role),
        providers: {'claude': provider},
        sleep: (_) async {},
      ),
    );
    WpExecutor(
      projectRootOf: (p) => '$root/ws/$p',
      commit: (p, m) async {
        commits?.add('$p:$m');
        return true;
      },
    ).attach(ctx);
    return ctx;
  }
}

Future<T> _eventually<T extends Object>(T? Function() probe, {Duration timeout = const Duration(seconds: 10)}) async {
  final deadline = DateTime.now().add(timeout);
  while (true) {
    final value = probe();
    if (value != null) return value;
    if (DateTime.now().isAfter(deadline)) fail('condition not reached within $timeout');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Map<String, Object?> _wp(String title) => {
  'index': 1,
  'title': title,
  'goal': 'g',
  'deliverable': 'd',
  'files': ['hello_pkg/lib/src/greeting.dart'],
  'hubFiles': <Object?>[],
  'details': 'details',
  'manualTasks': <Object?>[],
};

void main() {
  late Directory tmp;
  late String root;
  late _Fx fx;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_review_triage_');
    root = tmp.resolveSymbolicLinksSync();
    fx = _Fx(root)
      ..write('ws/hello_pkg/pubspec.yaml', 'name: hello_pkg\n')
      ..write('ws/hello_pkg/lib/hello_pkg.dart', "library;\n\nexport 'src/greeting.dart';\n")
      ..write('ws/hello_pkg/lib/src/greeting.dart', _greeting)
      ..write('ws/hello_pkg/test/greeting_test.dart', "import 'package:test/test.dart';\n\nvoid main() {}\n");
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  test('citation validator: path must be attached in full, lines within its physical line count', () {
    const counts = {'a/lib/x.dart': 10};
    expect(CitationValidator.problem('a/lib/x.dart:3', counts), isNull);
    expect(CitationValidator.problem('a/lib/x.dart:3-8', counts), isNull);
    expect(CitationValidator.problem('./a/lib/x.dart:10', counts), isNull);
    expect(CitationValidator.problem('a/lib/x.dart:11', counts), contains('outside'));
    expect(CitationValidator.problem('a/lib/x.dart:4-12', counts), contains('outside'));
    expect(CitationValidator.problem('a/lib/y.dart:1', counts), contains('not attached in full'));
    expect(CitationValidator.problem('a/lib/x.dart', counts), contains('not path:line'));
    expect(CitationValidator.problem('', counts), 'no citation');
    expect(CitationValidator.lineCountOf('a\nb\n'), 3);
    final v = CitationValidator.validate(['a/lib/x.dart:2', 'nope:1'], counts, (s) => s);
    expect(v.kept, ['a/lib/x.dart:2']);
    expect(v.rejected.single.citation, 'nope:1');
  });

  test('review: invalid citations are dropped and logged, a red final gate forces NOT PASSED, minors never become follow-ups', () async {
    final bundle = await fx.load();
    final provider = FakeProvider('claude', [
      {
        'findings': [
          {
            'severity': 'minor',
            'text': 'naming nit',
            'path': 'hello_pkg/lib/src/greeting.dart',
            'citation': 'hello_pkg/lib/src/greeting.dart:1',
          },
          {'severity': 'major', 'text': 'invented', 'path': 'hello_pkg/lib/ghost.dart', 'citation': 'hello_pkg/lib/ghost.dart:4'},
          {
            'severity': 'major',
            'text': 'out of range',
            'path': 'hello_pkg/lib/src/greeting.dart',
            'citation': 'hello_pkg/lib/src/greeting.dart:999',
          },
        ],
        'assumptionsAboutOtherModules': <Object?>[],
        'summary': 'looks fine',
      },
      {
        'verdict': 'all good',
        'passed': 1,
        'seamConflicts': <Object?>[],
        'followUpWorkPackages': [_wp('[minor] polish naming'), _wp('[major] ghost')],
        'manualTasksToVerify': <Object?>[],
        'lessonCandidates': ['Name greeting helpers after what they return.'],
      },
    ]);
    final ctx = await fx.context(bundle, provider);
    ctx.blackboard
      ..['touchedProjects'] = ['hello_pkg']
      ..['finalGates'] = [_red.toJson(includeTail: false)]
      ..['finalGatesRed'] = true;
    final step = ReviewStep(bundle.run.stepsOf<ReviewSpec>().single, diffOf: (p) async => 'diff --git a/x b/x\n+greeting');
    final outcome = await step.run(ctx);

    expect(outcome.status, StepStatus.red, reason: outcome.note);
    expect(provider.requests, hasLength(2));
    expect(provider.requests.first.files.map((f) => f.path), contains('hello_pkg/lib/src/greeting.dart'));
    expect(provider.requests.first.input, contains('REVIEW MAP — project hello_pkg'));
    expect(provider.requests.last.files, isEmpty);
    expect(provider.requests.last.input, contains('RED'));

    final review = ctx.folder.readJson('review.json') as Map;
    expect(review['passed'], isFalse);
    expect(review['followUpWorkPackages'] as List, isEmpty);
    expect((review['toolNotes'] as List).join(' '), contains('NOT PASSED'));
    expect(File('${ctx.folder.path}/review.md').readAsStringSync(), contains('NOT PASSED'));

    expect(ctx.blackboard['findings'], isNull);
    final rejected = ctx.blackboard[kRejectedCitationsKey] as List;
    expect(rejected, hasLength(2));
    expect(
      ctx.folder.readEvents().any((e) => e.type == RunEventType.info && e.data['rejectedCitations'] != null),
      isTrue,
    );
    expect(
      ctx.folder.readEvents().any((e) => '${e.data['message']}'.contains('review minor (logged only): naming nit')),
      isTrue,
    );
    final proposals = ctx.blackboard['knowledgeProposals'] as List;
    expect(proposals.any((p) => '${(p as Map)['text']}'.contains('greeting helpers')), isTrue);
  });

  test('review: follow-ups survive only for blocker/major findings with a severity prefix', () async {
    final bundle = await fx.load();
    final provider = FakeProvider('claude', [
      {
        'findings': [
          {
            'severity': 'major',
            'text': 'greeting ignores blank names',
            'path': 'hello_pkg/lib/src/greeting.dart',
            'citation': 'hello_pkg/lib/src/greeting.dart:2',
          },
        ],
        'assumptionsAboutOtherModules': <Object?>[],
        'summary': 'one gap',
      },
      {
        'verdict': 'one major gap',
        'passed': 0,
        'seamConflicts': <Object?>[],
        'followUpWorkPackages': [_wp('[major] handle blank names'), _wp('polish wording')],
        'manualTasksToVerify': <Object?>[],
        'lessonCandidates': <Object?>[],
      },
    ]);
    final ctx = await fx.context(bundle, provider);
    ctx.blackboard
      ..['touchedProjects'] = ['hello_pkg']
      ..['finalGates'] = [_green.toJson(includeTail: false)]
      ..['finalGatesRed'] = false;
    final outcome = await ReviewStep(bundle.run.stepsOf<ReviewSpec>().single, diffOf: (p) async => 'diff').run(ctx);

    expect(outcome.status, StepStatus.red);
    final review = ctx.folder.readJson('review.json') as Map;
    final ups = review['followUpWorkPackages'] as List;
    expect(ups, hasLength(1));
    expect((ups.single as Map)['title'], '[major] handle blank names');
    expect(review['droppedFollowUps'], ['polish wording']);
    final findings = ctx.blackboard['findings'] as List;
    expect((findings.single as Map)['source'], 'review');
    expect((findings.single as Map)['severity'], 'major');
  });

  test('triage: a mechanical finding executes a fix WP via WpExecutor and re-evaluates the red gate', () async {
    final bundle = await fx.load();
    final provider = FakeProvider('claude', [
      {
        'findings': [
          {
            'rootCause': 'greeting references an undefined name x',
            'classification': 'mechanical',
            'escalationClass': '',
            'evidence': ['hello_pkg/lib/src/greeting.dart:2'],
            'proposal': 'Replace x with name.',
            'fixFiles': ['hello_pkg/lib/src/greeting.dart'],
            'options': <Object?>[],
            'recommendation': '',
          },
        ],
        'summary': 'one typo',
      },
      {
        'files': [
          {'fileName': 'hello_pkg/lib/src/greeting.dart', 'code': _greeting},
        ],
        'manualTasks': <Object?>[],
        'newDependencies': <Object?>[],
        'summary': 'fixed',
      },
    ]);
    final gates = _FakeGates(bundle.machine, const [_green]);
    final commits = <String>[];
    final ctx = await fx.context(bundle, provider, gates: gates, commits: commits);
    ctx.blackboard
      ..['finalGates'] = [_red.toJson(includeTail: false)]
      ..['finalGatesRed'] = true
      ..['touchedProjects'] = ['hello_pkg'];
    ctx.state.putStepResult(const StepResult(index: 2, type: 'gate', status: 'red', note: '1 red'));

    final outcome = await TriageStep(bundle.run.stepsOf<TriageSpec>().single, diffOf: (p) async => 'diff').run(ctx);

    expect(outcome.status, StepStatus.succeeded, reason: outcome.note);
    expect(provider.requests, hasLength(2));
    expect(provider.requests.first.files.map((f) => f.path), contains('hello_pkg/lib/src/greeting.dart'));
    expect(provider.requests.first.input, contains('undefined_identifier'));
    expect(provider.requests.last.input, contains('Fix: greeting references an undefined name x'));
    expect(gates.calls, ['hello_pkg/static']);
    expect(commits.single, contains('Fix: greeting'));
    expect(ctx.blackboard['finalGatesRed'], isFalse);
    expect(ctx.state.resultAt(2)!.status, 'succeeded');
    expect(ctx.state.resultAt(2)!.note, contains('resolved by triage'));
    expect(((ctx.blackboard['findings'] as List).single as Map)['source'], 'triage');
    expect(File('${ctx.folder.path}/triage/cycle_01.json').existsSync(), isTrue);
  });

  test('triage: a semantic finding escalates; a finding with an invalid citation is never acted on', () async {
    final bundle = await fx.load();
    final provider = FakeProvider('claude', [
      {
        'findings': [
          {
            'rootCause': 'the greeting contract changed shape',
            'classification': 'semantic',
            'escalationClass': 'contract_change',
            'evidence': ['hello_pkg/lib/src/greeting.dart:1-2'],
            'proposal': 'Decide which signature is right.',
            'fixFiles': ['hello_pkg/lib/src/greeting.dart'],
            'options': [
              {'id': 'fix_code', 'label': 'Fix the code', 'consequence': 'code follows the old contract'},
              {'id': 'keep', 'label': 'Keep the new contract', 'consequence': 'the gate stays red'},
            ],
            'recommendation': 'keep',
          },
          {
            'rootCause': 'ghost file breaks',
            'classification': 'mechanical',
            'escalationClass': '',
            'evidence': ['hello_pkg/lib/ghost.dart:1'],
            'proposal': 'Delete it.',
            'fixFiles': ['hello_pkg/lib/src/greeting.dart'],
            'options': <Object?>[],
            'recommendation': '',
          },
        ],
        'summary': 'two causes',
      },
    ]);
    final gates = _FakeGates(bundle.machine, const []);
    final ctx = await fx.context(bundle, provider, gates: gates);
    ctx.blackboard
      ..['finalGates'] = [_red.toJson(includeTail: false)]
      ..['finalGatesRed'] = true;
    EscalationStore(ctx.folder).writeAnswer(
      EscalationAnswer(escalationId: '${ctx.folder.runId}.e1', optionId: 'keep', at: DateTime.now()),
    );

    final outcome = await TriageStep(bundle.run.stepsOf<TriageSpec>().single, diffOf: (p) async => 'diff').run(ctx);

    expect(outcome.status, StepStatus.red);
    expect(provider.requests, hasLength(1));
    expect(gates.calls, isEmpty);
    final escalation = ctx.escalations.list().single;
    expect(escalation.escalationClass, EscalationClass.contractChange);
    expect(escalation.options.map((o) => o.id), ['fix_code', 'keep']);
    expect(escalation.recommendation, 'keep');
    final rejected = ctx.blackboard[kRejectedCitationsKey] as List;
    expect(rejected, hasLength(1));
    expect('${(rejected.single as Map)['citation']}', contains('ghost'));
    expect((ctx.blackboard['findings'] as List), hasLength(1));
    expect(ctx.blackboard['finalGatesRed'], isTrue);
  });

  test('triage is skipped when nothing is red', () async {
    final bundle = await fx.load();
    final provider = FakeProvider('claude', const []);
    final ctx = await fx.context(bundle, provider);
    final outcome = await TriageStep(bundle.run.stepsOf<TriageSpec>().single).run(ctx);
    expect(outcome.status, StepStatus.skipped);
    expect(provider.requests, isEmpty);
  });

  test('capture waits for approval and copies the outputs into captures/', () async {
    final bundle = await fx.load();
    final ctx = await fx.context(bundle, FakeProvider('claude', const []));
    final runner = _CaptureRunner();
    ctx.services
      ..register<RunnerRegistry>(RunnerRegistry({'local': runner}))
      ..register<CommandAllowlist>(CommandAllowlist.fromBundle(bundle)..accept());
    final step = CaptureStep(bundle.run.stepsOf<CaptureSpec>().single, workDir: '$root/ws');
    final running = step.run(ctx);

    final escalation = await _eventually(() => ctx.escalations.list().isEmpty ? null : ctx.escalations.list().first);
    expect(escalation.escalationClass, EscalationClass.captureApproval);
    expect(escalation.options.map((o) => o.id), ['run', 'skip', 'abort']);
    expect(ctx.state.status, RunStatus.waitingHuman);
    expect(runner.jobs, isEmpty);
    ctx.escalations.writeAnswer(EscalationAnswer(escalationId: escalation.id, optionId: 'run', at: DateTime.now()));

    final outcome = await running;
    expect(outcome.status, StepStatus.succeeded, reason: outcome.note);
    expect(runner.jobs.single.commands.single, './tool/shot.sh');
    expect(File('${ctx.folder.path}/captures/out/shot.png').existsSync(), isTrue);
    expect(outcome.artifacts['captures'], ['captures/out/shot.png']);
    final findings = ctx.blackboard['findings'] as List;
    expect((findings.single as Map)['source'], 'capture');
  });

  test('capture refuses a command without consent', () async {
    final bundle = await fx.load();
    final ctx = await fx.context(bundle, FakeProvider('claude', const []));
    final runner = _CaptureRunner();
    ctx.services
      ..register<RunnerRegistry>(RunnerRegistry({'local': runner}))
      ..register<CommandAllowlist>(CommandAllowlist.fromBundle(bundle));
    final outcome = await CaptureStep(bundle.run.stepsOf<CaptureSpec>().single, workDir: '$root/ws').run(ctx);
    expect(outcome.status, StepStatus.failed);
    expect(outcome.note, contains('not allowlisted'));
    expect(ctx.escalations.list(), isEmpty);
    expect(runner.jobs, isEmpty);
  });

  test('findings.jsonl is appended once per finding; rejected citations land in the report appendix', () async {
    final bundle = await fx.load();
    final ctx = await fx.context(bundle, FakeProvider('claude', const []));
    ctx.blackboard
      ..['findings'] = [
        {
          'id': 'f1',
          'source': 'review',
          'severity': 'major',
          'text': 'greeting ignores blanks',
          'paths': ['hello_pkg/lib/src/greeting.dart:2'],
        },
        {'id': 'f2', 'source': 'investigate', 'severity': 'major', 'text': 'assumed 429', 'paths': <Object?>[]},
        {
          'id': 'f3',
          'source': 'capture',
          'severity': 'info',
          'text': 'shot taken',
          'paths': ['captures/out/shot.png'],
        },
      ]
      ..[kRejectedCitationsKey] = [
        {'source': 'review', 'text': 'invented', 'citation': 'hello_pkg/lib/ghost.dart:4', 'reason': 'not attached'},
      ];
    ctx.folder.writeText('REPORT.md', '# report\n');

    const hook = FindingsLedgerHook();
    await hook.afterRun(ctx, RunStatus.failed);
    await hook.afterRun(ctx, RunStatus.failed);

    final ledger = FindingsLedger(FindingsLedger.pathFor('$root/config', 'hello'));
    expect(File(ledger.path).existsSync(), isTrue);
    final lines = ledger.read();
    expect(lines, hasLength(3));
    expect(lines[0]['runId'], ctx.folder.runId);
    expect(lines[0]['grade'], 'measured');
    expect(lines[0]['anchor'], 'path');
    expect(lines[0]['evidence'], ['hello_pkg/lib/src/greeting.dart:2']);
    expect(lines[1]['grade'], 'assumed');
    expect(lines[2]['anchor'], 'capture');

    final report = File(ctx.folder.reportPath).readAsStringSync();
    expect(FindingsLedgerHook.appendixHeading.allMatches(report), hasLength(1));
    expect(report, contains('hello_pkg/lib/ghost.dart:4'));
  });

  test('triage, review and capture steps are registered', () {
    const registry = StepRegistry();
    expect(registry.create(const TriageSpec(1)), isA<TriageStep>());
    expect(registry.create(const ReviewSpec(2)), isA<ReviewStep>());
    expect(registry.create(const CaptureSpec(0, command: './x.sh')), isA<CaptureStep>());
  });
}
