import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_kernel/gantry_platform_kernel.dart';
import 'package:gantry_platform_upper/gantry_platform_upper.dart';
import 'package:gantry_steps/gantry_steps.dart';
import 'package:ohlhof_software_ai_core/providers.dart' show StructuredProvider;
import 'package:ohlhof_software_ai_core/routing.dart' show StageRunner;
import 'package:ohlhof_software_ai_core/workspace.dart' show ShellRunner;
import 'package:test/test.dart';

import 'support/fake_provider.dart';

String _machine(String home, {String models = ''}) => '''
gantry: 0
name: test
home: "$home"
providers:
  claude:
    kind: anthropic
    keyEnv: GANTRY_TEST_KEY
  fixer:
    kind: anthropic
    keyEnv: GANTRY_TEST_KEY
toolchains:
  dart: fvm dart
prices:
  claude-opus-5-5: {in: 4, out: 20}
$models''';

const _smallImplementBudget = '''
models:
  claude:
    budgets:
      implement: 2000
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

final _runNoFix = _run.replaceFirst('  - review: {}', '  - review: {fixRounds: 0}');

final _runAutoFix = _run.replaceFirst('  - review: {}', '  - review: {autoFix: true}');

final _runFixRole = _run
    .replaceFirst('  default: "claude:claude-opus-5-5"\n', '  default: "claude:claude-opus-5-5"\n  fix: "fixer:fix-model"\n')
    .replaceFirst('      perWpGates: [static]\n', '      perWpGates: [static]\n      fixAttempts: 2\n');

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

const _broken = "/// Greets.\nString greeting(String name) => 'Hi, \$name';\n";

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

String _git(String dir, List<String> args) {
  final r = Process.runSync('git', [
    '-c',
    'user.name=Test',
    '-c',
    'user.email=test@example.com',
    '-c',
    'commit.gpgsign=false',
    '-c',
    'init.defaultBranch=main',
    ...args,
  ], workingDirectory: dir);
  if (r.exitCode != 0) fail('git ${args.join(' ')} failed in $dir: ${r.stderr}');
  return '${r.stdout}'.trim();
}

void _gitInit(String dir) {
  _git(dir, ['init', '-q']);
  _git(dir, ['add', '-A']);
  _git(dir, ['commit', '-q', '-m', 'base']);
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

  Future<ConfigBundle> load({String? run, String models = ''}) {
    write('config/machine/machine.yaml', _machine(home, models: models));
    write('config/workspaces/hello/workspace.yaml', _workspace);
    write('config/workspaces/hello/runs/rt.run.yaml', run ?? _run);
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
    Map<String, StructuredProvider> extraProviders = const {},
    bool realGit = false,
  }) async {
    final folder = await RunFolder.create(home: home, workspace: 'hello', run: 'review triage test');
    final services = ServiceRegistry();
    if (gates != null) services.register<GateRunner>(gates);
    if (realGit) {
      final userHome = Platform.environment['HOME'];
      services.register<GitClient>(
        GitClient(const ShellRunner(), {
          'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
          'HOME': ?userHome,
        }),
      );
    }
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
        providers: {'claude': provider, ...extraProviders},
        sleep: (_) async {},
      ),
    );
    WpExecutor(
      projectRootOf: (p) => '$root/ws/$p',
      commit: (p, m) async {
        commits?.add('$p:$m');
        if (!realGit) return true;
        final dir = '$root/ws/$p';
        _git(dir, ['add', '-A']);
        if (_git(dir, ['status', '--porcelain']).isEmpty) return false;
        _git(dir, ['commit', '-q', '-m', m]);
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

Map<String, Object?> _wp(String title) => _wpFiles(title, ['hello_pkg/lib/src/greeting.dart']);

Map<String, Object?> _wpFiles(String title, List<String> files) => {
  'index': 1,
  'title': title,
  'goal': 'g',
  'deliverable': 'd',
  'files': files,
  'hubFiles': <Object?>[],
  'details': 'details',
  'manualTasks': <Object?>[],
};

const Map<String, Object?> _blankFinding = {
  'severity': 'major',
  'text': 'greeting ignores blank names',
  'path': 'hello_pkg/lib/src/greeting.dart',
  'citation': 'hello_pkg/lib/src/greeting.dart:2',
  'triggerKind': 'reachable',
  'trigger': 'greeting is called with a blank or whitespace-only name',
};

Map<String, Object?> _mapper(List<Map<String, Object?>> findings) => {
  'findings': findings,
  'assumptionsAboutOtherModules': <Object?>[],
  'summary': 'reviewed',
};

Map<String, Object?> _reducer({required bool passed, List<Map<String, Object?>> followUps = const []}) => {
  'verdict': passed ? 'all good' : 'one major gap',
  'passed': passed ? 1 : 0,
  'seamConflicts': <Object?>[],
  'followUpWorkPackages': followUps,
  'manualTasksToVerify': <Object?>[],
  'lessonCandidates': <Object?>[],
};

const Map<String, Object?> _implementFix = {
  'files': [
    {'fileName': 'hello_pkg/lib/src/greeting.dart', 'code': _greeting},
  ],
  'manualTasks': <Object?>[],
  'newDependencies': <Object?>[],
  'summary': 'fixed',
};

const Map<String, Object?> _implementBroken = {
  'files': [
    {'fileName': 'hello_pkg/lib/src/greeting.dart', 'code': _broken},
  ],
  'manualTasks': <Object?>[],
  'newDependencies': <Object?>[],
  'summary': 'changed',
};

const Map<String, Object?> _triageMechanical = {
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
};

const Map<String, Object?> _triageNothing = {'findings': <Object?>[], 'summary': 'no mechanical root cause'};

List<Object> _fixPathResponses() => [
  _mapper([_blankFinding]),
  _reducer(passed: false, followUps: [_wp('[major] handle blank names')]),
  _implementFix,
  _mapper(const []),
  _reducer(passed: true),
];

void _answer(StepContext ctx, int n, String option) => ctx.escalations.writeAnswer(
  EscalationAnswer(escalationId: '${ctx.folder.runId}.e$n', optionId: option, at: DateTime.now()),
);

void _redReviewSetup(StepContext ctx, {bool gatesRed = false}) {
  ctx.blackboard
    ..['touchedProjects'] = ['hello_pkg']
    ..['finalGates'] = [(gatesRed ? _red : _green).toJson(includeTail: false)]
    ..['finalGatesRed'] = gatesRed;
}

Future<List<ChangedFile>> _changed(String project) async =>
    project == 'hello_pkg' ? const [ChangedFile(path: 'lib/src/greeting.dart', status: 'modified')] : const <ChangedFile>[];

const _fixWp = PlanWorkPackage(
  index: 201,
  title: '[major] fix both files',
  details: 'fix them',
  files: ['hello_pkg/lib/a.dart', 'hello_pkg/lib/b.dart'],
  covers: ['d1'],
);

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

  test('fix WP sizing: a fitting fix WP is returned unchanged as the only part', () {
    const files = [
      SourceFile(path: 'hello_pkg/lib/a.dart', content: 'a'),
      SourceFile(path: 'hello_pkg/lib/b.dart', content: 'b'),
    ];
    final sized = ReviewStep.sizeFixWorkPackage(_fixWp, files, 20000);
    expect(sized.tooLarge, isNull);
    expect(sized.parts, hasLength(1));
    expect(identical(sized.parts.single, _fixWp), isTrue);
  });

  test('fix WP sizing: an oversized fix WP is split into parts that each fit', () {
    final files = [
      SourceFile(path: 'hello_pkg/lib/a.dart', content: 'a' * 4500),
      SourceFile(path: 'hello_pkg/lib/b.dart', content: 'b' * 4500),
    ];
    const budget = 4000;
    final sized = ReviewStep.sizeFixWorkPackage(_fixWp, files, budget);
    expect(sized.tooLarge, isNull);
    expect(sized.estimateTokens, greaterThan(budget));
    expect(sized.parts, hasLength(2));
    expect(sized.parts.map((p) => p.title), ['[major] fix both files (part 1/2)', '[major] fix both files (part 2/2)']);
    expect({for (final p in sized.parts) ...p.files}, {'hello_pkg/lib/a.dart', 'hello_pkg/lib/b.dart'});
    for (final p in sized.parts) {
      expect(p.files, hasLength(1));
      expect(p.details, 'fix them');
      expect(p.covers, ['d1']);
      final again = ReviewStep.sizeFixWorkPackage(p, files, budget);
      expect(again.tooLarge, isNull);
      expect(again.parts, hasLength(1), reason: '${p.title} must fit the budget on its own');
    }
  });

  test('fix WP sizing: a file over the budget on its own makes the fix WP too large for one call', () {
    final files = [
      SourceFile(path: 'hello_pkg/lib/a.dart', content: 'a' * 20000),
      const SourceFile(path: 'hello_pkg/lib/b.dart', content: 'b'),
    ];
    final sized = ReviewStep.sizeFixWorkPackage(_fixWp, files, 4000);
    expect(sized.parts, isEmpty);
    expect(sized.tooLarge, contains(ReviewStep.tooLargeLabel));
    expect(sized.tooLarge, contains('hello_pkg/lib/a.dart'));
  });

  test('review: an unsplittable follow-up is not run, listed in review_red as too large and reported', () async {
    fx.write('ws/hello_pkg/lib/src/big.dart', '// ${'x' * 10000}\n');
    final bundle = await fx.load(models: _smallImplementBudget);
    final provider = FakeProvider('claude', [
      _mapper([_blankFinding]),
      _reducer(passed: false, followUps: [_wpFiles('[major] shrink the big file', ['hello_pkg/lib/src/big.dart'])]),
    ]);
    final ctx = await fx.context(bundle, provider);
    _redReviewSetup(ctx);
    _answer(ctx, 1, 'stop');
    final outcome = await ReviewStep(bundle.run.stepsOf<ReviewSpec>().single, diffOf: (p) async => 'diff').run(ctx);

    expect(outcome.status, StepStatus.red, reason: outcome.note);
    expect(provider.requests, hasLength(2));
    final escalation = ctx.escalations.list().single;
    expect(escalation.options.map((o) => o.id), ['accept', 'stop']);
    expect(escalation.question, contains('too large for one call'));
    expect(escalation.question, contains('[major] shrink the big file'));
    expect(escalation.context, contains('hello_pkg/lib/src/big.dart'));
    expect(escalation.context, contains('Fix is not offered'));
    final review = ctx.folder.readJson('review.json') as Map;
    final tooLarge = review['tooLargeFollowUps'] as List;
    expect(tooLarge, hasLength(1));
    expect((tooLarge.single as Map)['title'], '[major] shrink the big file');
    expect((review['fixes'] as List), isEmpty);
    final findings = ctx.blackboard['findings'] as List;
    expect(findings.any((f) => '${(f as Map)['text']}'.contains('too large for one call')), isTrue);
    expect(File('${ctx.folder.path}/review.md').readAsStringSync(), contains('too large for one call'));
  });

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

  test('review_red option texts match behaviour: fix loops, accept succeeds, stop ends needs_changes', () {
    expect(kReviewRedOptions.map((o) => o.id), ['fix', 'accept', 'stop']);
    final byId = {for (final o in kReviewRedOptions) o.id: o.consequence};
    expect(byId['fix'], contains('fix WPs'));
    expect(byId['fix'], contains('final gates re-run'));
    expect(byId['fix'], contains('review runs again'));
    expect(byId['accept'], contains('succeeds'));
    expect(byId['accept'], contains('accepted'));
    expect(byId['accept'], isNot(contains('needs_changes')));
    expect(byId['stop'], contains('needs_changes'));
    expect(byId['stop'], isNot(contains('fails')));
    expect(ReviewStep.offeredOptions(canFix: true).map((o) => o.id), ['fix', 'accept', 'stop']);
    expect(ReviewStep.offeredOptions(canFix: false).map((o) => o.id), ['accept', 'stop']);
    for (final o in ReviewStep.offeredOptions(canFix: true)) {
      expect(identical(o, kReviewRedOptions.firstWhere((k) => k.id == o.id)), isTrue);
    }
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
    _redReviewSetup(ctx, gatesRed: true);
    _answer(ctx, 1, 'stop');
    final step = ReviewStep(bundle.run.stepsOf<ReviewSpec>().single, diffOf: (p) async => 'diff --git a/x b/x\n+greeting');
    final outcome = await step.run(ctx);

    expect(outcome.status, StepStatus.red, reason: outcome.note);
    expect(provider.requests, hasLength(2));
    expect(provider.requests.first.files.map((f) => f.path), contains('hello_pkg/lib/src/greeting.dart'));
    expect(provider.requests.first.input, contains('REVIEW MAP — project hello_pkg'));
    expect(provider.requests.last.files, isEmpty);
    expect(provider.requests.last.input, contains('RED'));

    final escalation = ctx.escalations.list().single;
    expect(escalation.escalationClass, EscalationClass.reviewRed);
    expect(escalation.options.map((o) => o.id), ['accept', 'stop']);

    final review = ctx.folder.readJson('review.json') as Map;
    expect(review['passed'], isFalse);
    expect(review['followUpWorkPackages'] as List, isEmpty);
    expect(review['humanDecision'], 'stop');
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
      _mapper([_blankFinding]),
      _reducer(passed: false, followUps: [_wp('[major] handle blank names'), _wp('polish wording')]),
    ]);
    final ctx = await fx.context(bundle, provider);
    _redReviewSetup(ctx);
    _answer(ctx, 1, 'stop');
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
    expect(ctx.escalations.list().single.options.map((o) => o.id), ['fix', 'accept', 'stop']);
  });

  test('review_red fix: follow-ups run as fix WPs, the final gates re-run and the review runs again', () async {
    final bundle = await fx.load();
    final provider = FakeProvider('claude', _fixPathResponses());
    final gates = _FakeGates(bundle.machine, const [_green, _green]);
    final commits = <String>[];
    final ctx = await fx.context(bundle, provider, gates: gates, commits: commits);
    _redReviewSetup(ctx);
    _answer(ctx, 1, 'fix');
    final step = ReviewStep(
      bundle.run.stepsOf<ReviewSpec>().single,
      diffOf: (p) async => 'diff',
      changedFilesOf: _changed,
    );
    final outcome = await step.run(ctx);

    expect(outcome.status, StepStatus.succeeded, reason: outcome.note);
    expect(outcome.note, contains('PASSED'));
    expect(outcome.note, contains('1 fix round(s)'));
    expect(provider.requests, hasLength(5));
    expect(provider.requests[2].input, contains('[major] handle blank names'));
    expect(provider.requests[2].input, contains('greeting ignores blank names'));
    expect(gates.calls, ['hello_pkg/static', 'hello_pkg/static']);
    expect(commits.single, contains('WP 201'));
    final escalation = ctx.escalations.list().single;
    expect(escalation.escalationClass, EscalationClass.reviewRed);
    expect(escalation.options.map((o) => o.id), ['fix', 'accept', 'stop']);
    expect(escalation.recommendation, 'fix');
    expect(ctx.blackboard['finalGatesRed'], isFalse);
    expect(outcome.artifacts[ReviewStep.needsChangesKey], isFalse);
    final review = ctx.folder.readJson('review.json') as Map;
    expect(review['passed'], isTrue);
    expect((review['fixRounds'] as Map)['used'], 1);
    expect((review['fixes'] as List).single, containsPair('wp', 201));
    expect((review['fixes'] as List).single, containsPair('title', '[major] handle blank names'));
    expect(review['tooLargeFollowUps'] as List, isEmpty);
    expect((review['rounds'] as List).map((r) => (r as Map)['decision']), ['fix', 'passed']);
    expect(review['fixRoundReverted'], isFalse);
    expect(review['fixRevertReason'], '');
    expect(review['reReviewSkipped'], isFalse);
  });

  test('review fix round: red final gates are triaged, the original triage records stay untouched, the re-review runs when green', () async {
    final bundle = await fx.load();
    final provider = FakeProvider('claude', [
      _mapper([_blankFinding]),
      _reducer(passed: false, followUps: [_wp('[major] handle blank names')]),
      _implementFix,
      _triageMechanical,
      _implementFix,
      _mapper(const []),
      _reducer(passed: true),
    ]);
    final gates = _FakeGates(bundle.machine, const [_green, _red, _green, _green]);
    final commits = <String>[];
    final ctx = await fx.context(bundle, provider, gates: gates, commits: commits);
    _redReviewSetup(ctx);
    ctx.blackboard['triage'] = {'sentinel': true};
    ctx.folder.writeJson('triage/summary.json', {'sentinel': true});
    _answer(ctx, 1, 'fix');
    final outcome = await ReviewStep(
      bundle.run.stepsOf<ReviewSpec>().single,
      diffOf: (p) async => 'diff',
      changedFilesOf: _changed,
    ).run(ctx);

    expect(outcome.status, StepStatus.succeeded, reason: outcome.note);
    expect(provider.requests.where((r) => r.part is TriagePart), hasLength(1));
    expect(provider.requests.where((r) => r.part is ReviewMapPart), hasLength(2));
    expect(gates.calls, hasLength(4));
    expect(commits.any((c) => c.contains('WP 201')), isTrue);
    expect(commits.any((c) => c.contains('WP 310')), isTrue);
    expect(ctx.blackboard['triage'], {'sentinel': true});
    expect(ctx.folder.readJson('triage/summary.json'), {'sentinel': true});
    expect(File('${ctx.folder.path}/${ReviewStep.triageRecordPrefix}summary.json').existsSync(), isTrue);
    expect(ctx.blackboard['finalGatesRed'], isFalse);
    final review = ctx.folder.readJson('review.json') as Map;
    expect(review['fixRoundReverted'], isFalse);
    expect(review['reReviewSkipped'], isFalse);
  });

  test('review fix round: still red after triage - every touched project is reset, gates re-run, the re-review runs on the green reverted state', () async {
    final dir = '$root/ws/hello_pkg';
    _gitInit(dir);
    final base = _git(dir, ['rev-parse', 'HEAD']);
    final bundle = await fx.load();
    final provider = FakeProvider('claude', [
      _mapper([_blankFinding]),
      _reducer(passed: false, followUps: [_wp('[major] handle blank names')]),
      _implementBroken,
      _triageNothing,
      _mapper(const []),
      _reducer(passed: true),
    ]);
    final gates = _FakeGates(bundle.machine, const [_green, _red, _red, _green]);
    final commits = <String>[];
    final ctx = await fx.context(bundle, provider, gates: gates, commits: commits, realGit: true);
    _redReviewSetup(ctx);
    _answer(ctx, 1, 'fix');
    _answer(ctx, 2, 'accept');
    final outcome = await ReviewStep(
      bundle.run.stepsOf<ReviewSpec>().single,
      diffOf: (p) async => 'diff',
      changedFilesOf: _changed,
    ).run(ctx);

    expect(outcome.status, StepStatus.succeeded, reason: outcome.note);
    expect(commits.single, contains('WP 201'));
    expect(_git(dir, ['rev-parse', 'HEAD']), base);
    expect(File('$dir/lib/src/greeting.dart').readAsStringSync(), _greeting);
    expect(gates.calls, hasLength(4));
    expect(provider.requests.where((r) => r.part is TriagePart), hasLength(1));
    expect(provider.requests.where((r) => r.part is ReviewMapPart), hasLength(2));
    final review = ctx.folder.readJson('review.json') as Map;
    expect(review['fixRoundReverted'], isTrue);
    expect('${review['fixRevertReason']}', contains('hello_pkg/static'));
    expect(review['preFixCommits'], {'hello_pkg': base});
    expect(review['reReviewSkipped'], isFalse);
    final record = ctx.blackboard[ReviewStep.reviewKey] as Map;
    expect(record['fixRoundReverted'], isTrue);
    expect('${record['fixRevertReason']}', isNotEmpty);
    expect(record['preFixCommits'], {'hello_pkg': base});
    expect(File('${ctx.folder.path}/review.md').readAsStringSync(), contains('fix round reverted'));
  });

  test('review fix round: red after the revert too - no re-review, NOT PASSED, only accept and stop offered', () async {
    final dir = '$root/ws/hello_pkg';
    _gitInit(dir);
    final base = _git(dir, ['rev-parse', 'HEAD']);
    final bundle = await fx.load();
    final provider = FakeProvider('claude', [
      _mapper([_blankFinding]),
      _reducer(passed: false, followUps: [_wp('[major] handle blank names')]),
      _implementBroken,
      _triageNothing,
    ]);
    final gates = _FakeGates(bundle.machine, const [_green, _red, _red, _red]);
    final ctx = await fx.context(bundle, provider, gates: gates, commits: <String>[], realGit: true);
    _redReviewSetup(ctx);
    _answer(ctx, 1, 'fix');
    _answer(ctx, 2, 'stop');
    final outcome = await ReviewStep(
      bundle.run.stepsOf<ReviewSpec>().single,
      diffOf: (p) async => 'diff',
      changedFilesOf: _changed,
    ).run(ctx);

    expect(outcome.status, StepStatus.red, reason: outcome.note);
    expect(outcome.note, contains('NOT PASSED'));
    expect(outcome.artifacts[ReviewStep.needsChangesKey], isTrue);
    expect(provider.requests, hasLength(4));
    expect(provider.requests.where((r) => r.part is ReviewMapPart), hasLength(1));
    expect(gates.calls, hasLength(4));
    expect(_git(dir, ['rev-parse', 'HEAD']), base);
    final escalations = ctx.escalations.list();
    expect(escalations, hasLength(2));
    expect(escalations.last.options.map((o) => o.id), ['accept', 'stop']);
    expect(escalations.last.question, contains('re-review skipped'));
    final review = ctx.folder.readJson('review.json') as Map;
    expect(review['passed'], isFalse);
    expect(review['reReviewSkipped'], isTrue);
    expect(review['fixRoundReverted'], isTrue);
    expect('${review['fixRevertReason']}', isNotEmpty);
    expect(review['preFixCommits'], {'hello_pkg': base});
    final markdown = File('${ctx.folder.path}/review.md').readAsStringSync();
    expect(markdown, contains('fix round reverted, re-review skipped (gates red)'));
    expect(markdown, contains('NOT PASSED'));
  });

  test('review fix WPs use the implement fixAttempts on role fix and demand byte-identical untouched lines', () async {
    final bundle = await fx.load(run: _runFixRole);
    expect(bundle.run.stepsOf<ImplementSpec>().single.fixAttempts, 2);
    final provider = FakeProvider('claude', [
      _mapper([_blankFinding]),
      _reducer(passed: false, followUps: [_wp('[major] handle blank names')]),
      _mapper(const []),
      _reducer(passed: true),
    ]);
    final fixer = FakeProvider('fixer', [_implementFix, _implementFix]);
    final gates = _FakeGates(bundle.machine, const [_red, _green, _green]);
    final commits = <String>[];
    final ctx = await fx.context(bundle, provider, gates: gates, commits: commits, extraProviders: {'fixer': fixer});
    _redReviewSetup(ctx);
    _answer(ctx, 1, 'fix');
    final outcome = await ReviewStep(
      bundle.run.stepsOf<ReviewSpec>().single,
      diffOf: (p) async => 'diff',
      changedFilesOf: _changed,
    ).run(ctx);

    expect(outcome.status, StepStatus.succeeded, reason: outcome.note);
    expect(fixer.requests, hasLength(2));
    expect(fixer.requests.every((r) => r.part is ImplementPart && r.model == 'fix-model'), isTrue);
    expect(provider.requests.where((r) => r.part is ImplementPart), isEmpty);
    expect(fixer.requests.first.input, contains('byte-identical'));
    expect(fixer.requests.first.input, contains('only the code the follow-up names may change'));
    expect(gates.calls, hasLength(3));
    final fix = ((ctx.folder.readJson('review.json') as Map)['fixes'] as List).single as Map;
    expect(fix['wp'], 201);
    expect(fix['red'], isFalse);
  });

  test('review_red accept: the step succeeds and the findings are listed as accepted', () async {
    final bundle = await fx.load();
    final provider = FakeProvider('claude', [
      _mapper([_blankFinding]),
      _reducer(passed: false, followUps: [_wp('[major] handle blank names')]),
    ]);
    final ctx = await fx.context(bundle, provider);
    _redReviewSetup(ctx);
    _answer(ctx, 1, 'accept');
    final outcome = await ReviewStep(bundle.run.stepsOf<ReviewSpec>().single, diffOf: (p) async => 'diff').run(ctx);

    expect(outcome.status, StepStatus.succeeded, reason: outcome.note);
    expect(outcome.note, contains('accepted by a human'));
    expect(outcome.artifacts[ReviewStep.needsChangesKey], isFalse);
    expect(provider.requests, hasLength(2));
    final review = ctx.folder.readJson('review.json') as Map;
    expect(review['passed'], isFalse);
    expect(review['humanDecision'], 'accept');
    final finding = (ctx.blackboard['findings'] as List).single as Map;
    expect(finding['text'], contains('accepted by a human'));
    expect(File('${ctx.folder.path}/review.md').readAsStringSync(), contains('## Accepted by a human'));

    final escalation = ctx.escalations.list().single;
    expect(
      [for (final o in escalation.options) o.consequence],
      [for (final o in kReviewRedOptions) o.consequence],
    );
    final markdown = File('${ctx.folder.escalationsDir}/${escalation.id}.md').readAsStringSync();
    for (final o in kReviewRedOptions) {
      expect(markdown, contains('- `${o.id}` - ${o.label}: ${o.consequence}'));
    }
    expect(markdown, contains('the review step succeeds; the open findings are listed as accepted'));
    expect(markdown, contains('with green final gates the run ends needs_changes'));
    expect(markdown, isNot(contains('the run fails')));
  });

  test('review_red stop: the step stays red and the run ends needs_changes when nothing else is red', () async {
    final bundle = await fx.load();
    final provider = FakeProvider('claude', [
      _mapper([_blankFinding]),
      _reducer(passed: false, followUps: [_wp('[major] handle blank names')]),
    ]);
    final ctx = await fx.context(bundle, provider);
    _redReviewSetup(ctx);
    _answer(ctx, 1, 'stop');
    final outcome = await ReviewStep(bundle.run.stepsOf<ReviewSpec>().single, diffOf: (p) async => 'diff').run(ctx);

    expect(outcome.status, StepStatus.red);
    expect(outcome.artifacts[ReviewStep.needsChangesKey], isTrue);
    final reviewRed = StepResult(index: 4, type: 'review', status: 'red', note: outcome.note);

    final needs = computeRunStatus(
      cancelled: false,
      aborted: false,
      results: [reviewRed],
      blackboard: {...outcome.artifacts, 'finalGatesRed': false},
    );
    expect(needs.status, RunStatus.needsChanges);
    expect(needs.reason, contains('stop'));

    final gatesRed = computeRunStatus(
      cancelled: false,
      aborted: false,
      results: [reviewRed],
      blackboard: {...outcome.artifacts, 'finalGatesRed': true},
    );
    expect(gatesRed.status, RunStatus.failed);

    final otherRed = computeRunStatus(
      cancelled: false,
      aborted: false,
      results: [const StepResult(index: 1, type: 'implement', status: 'red'), reviewRed],
      blackboard: {...outcome.artifacts},
    );
    expect(otherRed.status, RunStatus.failed);

    final plainRed = computeRunStatus(
      cancelled: false,
      aborted: false,
      results: [reviewRed],
      blackboard: const <String, Object?>{},
    );
    expect(plainRed.status, RunStatus.failed);
    expect(plainRed.reason, 'red outcomes remain');
  });

  test('review fixRounds 0: no fix option is offered', () async {
    final bundle = await fx.load(run: _runNoFix);
    expect(bundle.run.stepsOf<ReviewSpec>().single.fixRounds, 0);
    final provider = FakeProvider('claude', [
      _mapper([_blankFinding]),
      _reducer(passed: false, followUps: [_wp('[major] handle blank names')]),
    ]);
    final ctx = await fx.context(bundle, provider);
    _redReviewSetup(ctx);
    _answer(ctx, 1, 'stop');
    final outcome = await ReviewStep(bundle.run.stepsOf<ReviewSpec>().single, diffOf: (p) async => 'diff').run(ctx);

    expect(outcome.status, StepStatus.red);
    expect(provider.requests, hasLength(2));
    final escalation = ctx.escalations.list().single;
    expect(escalation.options.map((o) => o.id), ['accept', 'stop']);
    expect(escalation.recommendation, 'stop');
    expect(escalation.context, contains('no fix round left'));
  });

  test('review autoFix answers fix once without an escalation', () async {
    final bundle = await fx.load(run: _runAutoFix);
    final provider = FakeProvider('claude', _fixPathResponses());
    final gates = _FakeGates(bundle.machine, const [_green, _green]);
    final ctx = await fx.context(bundle, provider, gates: gates, commits: <String>[]);
    _redReviewSetup(ctx);
    final outcome = await ReviewStep(
      bundle.run.stepsOf<ReviewSpec>().single,
      diffOf: (p) async => 'diff',
      changedFilesOf: _changed,
    ).run(ctx);

    expect(outcome.status, StepStatus.succeeded, reason: outcome.note);
    expect(ctx.escalations.list(), isEmpty);
    expect((ctx.folder.readJson('review.json') as Map)['autoFixUsed'], isTrue);
  });

  test('gate: GateStep behaviour is unchanged and the extracted final gate logic is reusable', () async {
    final bundle = await fx.load();
    final spec = bundle.run.stepsOf<GateSpec>().single;
    final gates = _FakeGates(bundle.machine, const [_red]);
    final ctx = await fx.context(bundle, FakeProvider('claude', const []), gates: gates);

    final noSandbox = await GateStep(spec).run(ctx);
    expect(noSandbox.status, StepStatus.failed);
    expect(noSandbox.note, 'workspace sandbox is not prepared');
    expect(gates.calls, isEmpty);

    final outcome = await runFinalGates(ctx, spec, changedFilesOf: _changed, projectRootOf: (p) => '$root/ws/$p');
    expect(outcome.status, StepStatus.red, reason: outcome.note);
    expect(outcome.note, contains('new signatures in hello_pkg/static'));
    expect(outcome.artifacts['finalGatesRed'], isTrue);
    expect(outcome.artifacts['touchedProjects'], ['hello_pkg']);
    expect(outcome.artifacts['finalGates'] as List, hasLength(1));
    expect(gates.calls, ['hello_pkg/static']);

    final ctx2 = await fx.context(bundle, FakeProvider('claude', const []));
    final noRunner = await runFinalGates(ctx2, spec, changedFilesOf: _changed, projectRootOf: (p) => '$root/ws/$p');
    expect(noRunner.status, StepStatus.failed);
    expect(noRunner.note, 'no gate runner registered');
  });

  test('triage: a mechanical finding executes a fix WP via WpExecutor and re-evaluates the red gate', () async {
    final bundle = await fx.load();
    final provider = FakeProvider('claude', [_triageMechanical, _implementFix]);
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
