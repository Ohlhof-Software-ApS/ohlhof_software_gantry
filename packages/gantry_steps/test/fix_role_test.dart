import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_kernel/gantry_platform_kernel.dart';
import 'package:gantry_platform_upper/gantry_platform_upper.dart';
import 'package:gantry_steps/gantry_steps.dart';
import 'package:ohlhof_software_ai_core/providers.dart' show StructuredProvider;
import 'package:ohlhof_software_ai_core/routing.dart' show StageRunner;
import 'package:test/test.dart';

import 'support/fake_provider.dart';

String _machine(String home) => '''
gantry: 0
name: test
home: "$home"
providers:
  impl:
    kind: openai_compatible
    keyEnv: GANTRY_TEST_IMPL_KEY
    baseUrl: https://impl.example.invalid/v1
  der:
    kind: openai_compatible
    keyEnv: GANTRY_TEST_DER_KEY
    baseUrl: https://der.example.invalid/v1
  fixp:
    kind: openai_compatible
    keyEnv: GANTRY_TEST_FIX_KEY
    baseUrl: https://fix.example.invalid/v1
toolchains:
  dart: fvm dart
''';

const _workspace = '''
gantry: 0
workspace: hello
projects:
  - name: hello_pkg
    repo: /tmp/gantry-fix-role-test.git
    stack: dart
    scopes:
      write: [lib, test]
manualFiles: [pubspec.yaml]
''';

const _ownRoutes = '  derive: "der:m"\n  fix: "fixp:m"\n';

String _run(String extraRouting) => '''
gantry: 0
run: fix role test
intent: Add a farewell function.
workspace: hello
routing:
  default: "impl:m"
  implement: "impl:m"
$extraRouting
steps:
  - implement:
      mode: derive
  - gate:
      levels: [static]
  - triage: {}
  - report
''';

const _greeting = "/// Greets.\nString greeting(String name) => 'Hello, \$name!';\n";

const _farewell = "/// Says goodbye.\nString farewell(String name) => 'Bye, \$name!';\n";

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

const Map<String, Object?> _skeleton = {
  'workPackages': [
    {
      'index': 1,
      'title': 'Farewell function',
      'goal': 'Say goodbye.',
      'deliverable': 'farewell exists',
      'files': ['hello_pkg/lib/src/farewell.dart'],
      'hubFiles': <Object?>[],
      'details': 'Add a farewell function.',
      'manualTasks': <Object?>[],
      'acceptance': <Object?>[],
      'covers': <Object?>[],
    },
  ],
  'changeSummary': 'adds farewell',
  'openQuestions': <Object?>[],
};

const Map<String, Object?> _details = {
  'details': 'Add farewell(String name) in hello_pkg/lib/src/farewell.dart with a doc comment.',
  'manualTasks': <Object?>[],
};

const Map<String, Object?> _implementFarewell = {
  'files': [
    {'fileName': 'hello_pkg/lib/src/farewell.dart', 'code': _farewell},
  ],
  'manualTasks': <Object?>[],
  'newDependencies': <Object?>[],
  'summary': 'farewell added',
};

const Map<String, Object?> _implementGreeting = {
  'files': [
    {'fileName': 'hello_pkg/lib/src/greeting.dart', 'code': _greeting},
  ],
  'manualTasks': <Object?>[],
  'newDependencies': <Object?>[],
  'summary': 'fixed',
};

const Map<String, Object?> _triageAnswer = {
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

const _planWp = PlanWorkPackage(
  index: 1,
  title: 'Plan WP farewell',
  goal: 'Say goodbye.',
  files: ['hello_pkg/lib/src/farewell.dart'],
  details: 'Add farewell.',
);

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

class _Fx {
  _Fx(this.root);

  final String root;

  final List<String> commits = [];

  final FakeProvider impl = FakeProvider('impl', const []);

  String get home => '$root/home';

  void write(String rel, String content) {
    final f = File('$root/$rel');
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(content);
  }

  Future<ConfigBundle> load(String extraRouting) {
    write('config/machine/machine.yaml', _machine(home));
    write('config/workspaces/hello/workspace.yaml', _workspace);
    write('config/workspaces/hello/runs/fr.run.yaml', _run(extraRouting));
    return ConfigBundle.load(
      configRoot: '$root/config',
      runFile: '$root/config/workspaces/hello/runs/fr.run.yaml',
      environment: const {},
    );
  }

  Future<StepContext> context(
    ConfigBundle bundle,
    Map<String, StructuredProvider> providers, {
    GateRunner? gates,
  }) async {
    final folder = await RunFolder.create(home: home, workspace: 'hello', run: 'fix role test');
    final services = ServiceRegistry();
    if (gates != null) services.register<GateRunner>(gates);
    final resolver = RunStageResolver(bundle.run.routing, bundle.machine, fallback: bundle.run.fallback);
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
        providers: providers,
        sleep: (_) async {},
      ),
    );
    WpExecutor(
      projectRootOf: (p) => '$root/ws/$p',
      commit: (p, m) async {
        commits.add('$p:$m');
        return true;
      },
    ).attach(ctx);
    return ctx;
  }
}

void _redFinalGate(StepContext ctx) {
  ctx.blackboard
    ..['finalGates'] = [_red.toJson(includeTail: false)]
    ..['finalGatesRed'] = true
    ..['touchedProjects'] = ['hello_pkg'];
}

void main() {
  late Directory tmp;
  late _Fx fx;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_fix_role_');
    fx = _Fx(tmp.resolveSymbolicLinksSync())
      ..write('ws/hello_pkg/pubspec.yaml', 'name: hello_pkg\n')
      ..write('ws/hello_pkg/lib/hello_pkg.dart', "library;\n\nexport 'src/greeting.dart';\n")
      ..write('ws/hello_pkg/lib/src/greeting.dart', _greeting);
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  group('with own derive and fix routes', () {
    test('derive skeleton and details calls hit the derive provider, the derived WP hits implement', () async {
      final bundle = await fx.load(_ownRoutes);
      final impl = FakeProvider('impl', [_implementFarewell]);
      final der = FakeProvider('der', [_skeleton, _details]);
      final fixp = FakeProvider('fixp', const []);
      final ctx = await fx.context(bundle, {'impl': impl, 'der': der, 'fixp': fixp});

      final outcome = await ImplementStep(bundle.run.stepsOf<ImplementSpec>().single).run(ctx);

      expect(outcome.status, StepStatus.succeeded, reason: outcome.note);
      expect(der.requests, hasLength(2));
      expect(impl.requests, hasLength(1));
      expect(fixp.requests, isEmpty);
      expect(File('${fx.root}/ws/hello_pkg/lib/src/farewell.dart').existsSync(), isTrue);
    });

    test('a triage fix WP hits the fix provider; the triage call stays on its own route', () async {
      final bundle = await fx.load(_ownRoutes);
      final impl = FakeProvider('impl', [_triageAnswer]);
      final der = FakeProvider('der', const []);
      final fixp = FakeProvider('fixp', [_implementGreeting]);
      final gates = _FakeGates(bundle.machine, const [_green]);
      final ctx = await fx.context(bundle, {'impl': impl, 'der': der, 'fixp': fixp}, gates: gates);
      _redFinalGate(ctx);

      final outcome = await TriageStep(const TriageSpec(2), diffOf: (p) async => 'diff').run(ctx);

      expect(outcome.status, StepStatus.succeeded, reason: outcome.note);
      expect(impl.requests, hasLength(1));
      expect(fixp.requests, hasLength(1));
      expect(fixp.requests.single.input, contains('Fix: greeting references an undefined name x'));
      expect(der.requests, isEmpty);
      expect(gates.calls, ['hello_pkg/static']);
      expect(fx.commits.single, contains('WP 110'));
      expect(outcome.artifacts.containsKey(TriageStep.triageKey), isTrue);
      expect(File('${ctx.folder.path}/triage/summary.json').existsSync(), isTrue);
      expect(File('${ctx.folder.path}/triage/cycle_01.json').existsSync(), isTrue);
    });

    test('a plan WP without a role hits implement; role fix hits the fix provider', () async {
      final bundle = await fx.load(_ownRoutes);
      final impl = FakeProvider('impl', [_implementFarewell]);
      final der = FakeProvider('der', const []);
      final fixp = FakeProvider('fixp', [_implementFarewell]);
      final ctx = await fx.context(bundle, {'impl': impl, 'der': der, 'fixp': fixp});
      final executor = ctx.services.get<WpExecutor>();

      final plan = await executor.execute(_planWp, fixAttempts: 0);
      expect(plan.red, isFalse, reason: plan.stopReason);
      expect(impl.requests, hasLength(1));
      expect(fixp.requests, isEmpty);

      final fix = await executor.execute(_planWp.withIndex(2), fixAttempts: 0, role: 'fix');
      expect(fix.red, isFalse, reason: fix.stopReason);
      expect(fixp.requests, hasLength(1));
      expect(impl.requests, hasLength(1));
      expect(der.requests, isEmpty);
    });
  });

  group('without derive and fix routes', () {
    test('derive calls and the derived WP all hit implement', () async {
      final bundle = await fx.load('');
      final impl = FakeProvider('impl', [_skeleton, _details, _implementFarewell]);
      final der = FakeProvider('der', const []);
      final fixp = FakeProvider('fixp', const []);
      final ctx = await fx.context(bundle, {'impl': impl, 'der': der, 'fixp': fixp});

      final outcome = await ImplementStep(bundle.run.stepsOf<ImplementSpec>().single).run(ctx);

      expect(outcome.status, StepStatus.succeeded, reason: outcome.note);
      expect(impl.requests, hasLength(3));
      expect(der.requests, isEmpty);
      expect(fixp.requests, isEmpty);
    });

    test('the triage call and its fix WP both hit implement', () async {
      final bundle = await fx.load('');
      final impl = FakeProvider('impl', [_triageAnswer, _implementGreeting]);
      final der = FakeProvider('der', const []);
      final fixp = FakeProvider('fixp', const []);
      final gates = _FakeGates(bundle.machine, const [_green]);
      final ctx = await fx.context(bundle, {'impl': impl, 'der': der, 'fixp': fixp}, gates: gates);
      _redFinalGate(ctx);

      final outcome = await TriageStep(const TriageSpec(2), diffOf: (p) async => 'diff').run(ctx);

      expect(outcome.status, StepStatus.succeeded, reason: outcome.note);
      expect(impl.requests, hasLength(2));
      expect(der.requests, isEmpty);
      expect(fixp.requests, isEmpty);
    });

    test('a WP with role fix hits implement', () async {
      final bundle = await fx.load('');
      final impl = FakeProvider('impl', [_implementFarewell]);
      final ctx = await fx.context(bundle, {
        'impl': impl,
        'der': FakeProvider('der', const []),
        'fixp': FakeProvider('fixp', const []),
      });
      final r = await ctx.services.get<WpExecutor>().execute(_planWp, fixAttempts: 0, role: 'fix');
      expect(r.red, isFalse, reason: r.stopReason);
      expect(impl.requests, hasLength(1));
    });
  });

  test('TriageStep defaults keep index base, record prefix and artifact key', () {
    const spec = TriageSpec(2);
    final plain = TriageStep(spec);
    expect(TriageStep.fixIndexBase, 100);
    expect(plain.indexBase, 100);
    expect(plain.recordPrefix, 'triage/');
    expect(plain.artifactKey, 'triage');
    expect(plain.artifactKey, TriageStep.triageKey);
    expect(plain.finalGatesOnly, isFalse);

    final review = TriageStep(spec, fixIndexBase: 300, recordPrefix: 'review_triage/', finalGatesOnly: true);
    expect(review.indexBase, 300);
    expect(review.artifactKey, 'review_triage');
    expect(review.finalGatesOnly, isTrue);
  });
}
