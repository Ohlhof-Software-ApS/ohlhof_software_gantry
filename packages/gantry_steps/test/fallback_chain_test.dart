import 'dart:async';
import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_kernel/gantry_platform_kernel.dart';
import 'package:gantry_steps/gantry_steps.dart';
import 'package:ohlhof_software_ai_core/call.dart';
import 'package:ohlhof_software_ai_core/failures.dart';
import 'package:ohlhof_software_ai_core/providers.dart' show StructuredProvider, kOutputDegenerateCode;
import 'package:ohlhof_software_ai_core/routing.dart' show StageRunner;
import 'package:ohlhof_software_ai_core/schema.dart';
import 'package:test/test.dart';

import 'support/fake_provider.dart';

const _env = {'GANTRY_TEST_CHEAP_KEY': 'k-cheap-1234567', 'GANTRY_TEST_BIG_KEY': 'k-big-1234567'};

String _machine(String home) => '''
gantry: 0
name: test-mac
home: "$home"
providers:
  cheap:
    kind: anthropic
    keyEnv: GANTRY_TEST_CHEAP_KEY
  big:
    kind: openai
    keyEnv: GANTRY_TEST_BIG_KEY
toolchains:
  dart: fvm dart
''';

const _workspace = '''
gantry: 0
workspace: eng
projects:
  - name: pkg
    repo: https://github.com/example/pkg.git
    stack: dart
    scopes:
      write: [lib]
''';

String _run({bool chain = true}) => '''
gantry: 0
run: chain test
intent: Exercise the fallback chain.
workspace: eng
routing:
  default: "cheap:m1"
${chain ? '  fallback:\n    implement: ["big:m2"]\n' : ''}steps:
  - investigate:
      question: What exists?
      maxRounds: 1
  - triage: {}
  - report
''';

class _Fixture {
  _Fixture(this.root);

  final Directory root;

  String get home => '${root.path}/home';

  String get runFile => '${root.path}/workspaces/eng/runs/chain.run.yaml';

  void write(String rel, String content) {
    final f = File('${root.path}/$rel');
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(content);
  }

  Future<ConfigBundle> load() => ConfigBundle.load(configRoot: root.path, runFile: runFile, environment: _env);
}

class _Part implements StructuredCallPart {
  @override
  String get systemInstructions => 'Answer briefly.';

  @override
  List<JsonProperty> get properties => [StringProperty('summary')];

  @override
  String get outputName => 'chain_test';

  @override
  String get outputDescription => 'Chain test output.';
}

class _FnStep implements RunStep {
  _FnStep(this.type, this.body);

  @override
  final String type;

  final Future<StepOutcome> Function(StepContext ctx) body;

  @override
  Future<StepOutcome> run(StepContext ctx) => body(ctx);
}

class _TestRegistry extends StepRegistry {
  _TestRegistry(this.steps);

  final Map<String, RunStep> steps;

  @override
  RunStep create(StepSpec spec) => steps[spec.type] ?? super.create(spec);
}

RunEngine _engine(ConfigBundle bundle, RunStep step, FakeProvider cheap, FakeProvider big) => RunEngine(
  bundle: bundle,
  registry: _TestRegistry({step.type: step, 'triage': _FnStep('triage', (_) async => const StepOutcome.succeeded())}),
  providers: <String, StructuredProvider>{'cheap': cheap, 'big': big},
  env: _env,
  escalationPollInterval: const Duration(milliseconds: 20),
  cancelPollInterval: const Duration(milliseconds: 20),
  retrySleep: (_) async {},
);

ResponseParseException _truncated() => ResponseParseException(
  'output truncated at max_tokens',
  retryable: false,
  detailsCode: 'OUTPUT_TRUNCATED',
  finishReason: 'length',
);

/// Runs one implement call of [wp]/[attempt] and records its outcome in [seen].
Future<void> _wpCall(StageRunner runner, int wp, int attempt, List<String> seen) async {
  try {
    final r = await runner.execute(
      stage: 'implement',
      part: _Part(),
      input: 'WP $wp attempt $attempt',
      tags: {'wp': wp, 'attempt': attempt},
    );
    seen.add('${r.json['summary']}');
  } on RescueRequested catch (request) {
    seen.add('next ${request.nextRoute?.label} after ${request.failedRoute?.label} (${request.cause})');
  } catch (_) {
    seen.add('failed');
  }
}

List<Map<String, Object?>> _okCalls(RunFolder folder) => [
  for (final e in folder.readEvents())
    if (e.type == RunEventType.callFinished && e.data['ok'] == true) e.data,
];

Future<T> _eventually<T extends Object>(T? Function() probe, {Duration timeout = const Duration(seconds: 10)}) async {
  final deadline = DateTime.now().add(timeout);
  while (true) {
    final value = probe();
    if (value != null) return value;
    if (DateTime.now().isAfter(deadline)) fail('condition not reached within $timeout');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

Future<Escalation> _answerNext(RunFolder folder, String escalationClass, String optionId) async {
  final store = EscalationStore(folder);
  final escalation = await _eventually(() {
    for (final e in store.list()) {
      if (e.escalationClass == escalationClass && store.readAnswer(e.id) == null) return e;
    }
    return null;
  });
  store.writeAnswer(EscalationAnswer(escalationId: escalation.id, optionId: optionId, at: DateTime.now()));
  return escalation;
}

void _resetForResume(RunFolder folder) {
  final state = folder.readState()!;
  state.currentStepIndex = 0;
  state.stepResults.clear();
  state.status = RunStatus.interrupted;
  folder.writeState(state);
}

void main() {
  late Directory tmp;
  late _Fixture fx;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_chain_');
    fx = _Fixture(tmp)
      ..write('machine/machine.yaml', _machine('${tmp.path}/home'))
      ..write('workspaces/eng/workspace.yaml', _workspace)
      ..write('workspaces/eng/runs/chain.run.yaml', _run());
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  test('a truncated WP call moves only that WP to the next chain route, sticky across fix attempts and resume', () async {
    final bundle = await fx.load();
    expect(bundle.run.fallback['implement']!.single.label, 'big:m2');
    final cheap = FakeProvider('cheap', [
      _truncated(),
      {'summary': 'wp3 on cheap'},
    ]);
    final big = FakeProvider('big', [
      {'summary': 'wp2 a2 on big'},
      {'summary': 'wp2 fix on big'},
    ]);
    final seen = <String>[];
    final step = _FnStep('investigate', (ctx) async {
      final runner = ctx.stageRunner('implement');
      await _wpCall(runner, 2, 1, seen);
      await _wpCall(runner, 2, 2, seen);
      await _wpCall(runner, 2, 3, seen);
      await _wpCall(runner, 3, 1, seen);
      return const StepOutcome.succeeded();
    });
    final engine = _engine(bundle, step, cheap, big);
    final folder = await engine.prepare(fx.home);
    expect(await engine.execute(folder), RunStatus.succeeded);

    expect(seen, ['next big:m2 after cheap:m1 (OUTPUT_TRUNCATED)', 'wp2 a2 on big', 'wp2 fix on big', 'wp3 on cheap']);
    expect(cheap.requests.map((r) => r.model), ['m1', 'm1']);
    expect(big.requests.map((r) => r.model), ['m2', 'm2']);
    expect(EscalationStore(folder).list(), isEmpty);
    expect(folder.readState()!.wpRouteOverrides, {'implement#2': 'big:m2'});
    expect(folder.readRoutingOverrides(), isEmpty);
    final causes = folder.readArtifacts()[kWpRouteCausesKey] as Map;
    expect((causes['2'] as Map)['cheap:m1'], 'OUTPUT_TRUNCATED');

    final ok = _okCalls(folder);
    expect(ok.map((e) => e['route']), ['big:m2', 'big:m2', 'cheap:m1']);
    expect(ok.map((e) => e['fallback']), [true, true, false]);
    final failedEvent = folder.readEvents().firstWhere(
      (e) => e.type == RunEventType.callFinished && e.data['ok'] == false,
    );
    expect(failedEvent.data['route'], 'cheap:m1');
    expect(failedEvent.data['fallback'], false);

    _resetForResume(folder);
    final reopened = await RunFolder.open(fx.home, folder.runId);
    final cheap2 = FakeProvider('cheap', const []);
    final big2 = FakeProvider('big', [
      {'summary': 'wp2 again on big'},
    ]);
    final seen2 = <String>[];
    final resumedStep = _FnStep('investigate', (ctx) async {
      await _wpCall(ctx.stageRunner('implement'), 2, 1, seen2);
      return const StepOutcome.succeeded();
    });
    final resumed = _engine(bundle, resumedStep, cheap2, big2);
    expect(await resumed.execute(reopened), RunStatus.succeeded);
    expect(seen2, ['wp2 again on big']);
    expect(cheap2.requests, isEmpty);
    expect(big2.requests.single.model, 'm2');
  });

  test('a failed non-WP call is retried once on the next chain route; the next call is back on the primary', () async {
    final bundle = await fx.load();
    final cheap = FakeProvider('cheap', [
      BadRequestException('invalid request'),
      {'summary': 'second on cheap'},
    ]);
    final big = FakeProvider('big', [
      {'summary': 'first on big'},
    ]);
    final seen = <String>[];
    final step = _FnStep('investigate', (ctx) async {
      final runner = ctx.stageRunner('implement');
      for (var i = 0; i < 2; i++) {
        final r = await runner.execute(
          stage: 'derive_skeleton',
          part: _Part(),
          input: 'skeleton $i',
          tags: const {'mode': 'derive', 'phase': 'skeleton'},
        );
        seen.add('${r.json['summary']}');
      }
      return const StepOutcome.succeeded();
    });
    final engine = _engine(bundle, step, cheap, big);
    final folder = await engine.prepare(fx.home);
    expect(await engine.execute(folder), RunStatus.succeeded);

    expect(seen, ['first on big', 'second on cheap']);
    expect(cheap.requests.map((r) => r.model), ['m1', 'm1']);
    expect(big.requests.single.model, 'm2');
    expect(EscalationStore(folder).list(), isEmpty);
    final ok = _okCalls(folder);
    expect(ok.map((e) => e['route']), ['big:m2', 'cheap:m1']);
    expect(ok.map((e) => e['fallback']), [true, false]);
    final state = folder.readState()!;
    expect(state.wpRouteOverrides, isEmpty);
    expect(state.routeOverrides, isEmpty);
  });

  test('when the last chain route fails on a WP the escalation states the lastrung summary with every route', () async {
    final bundle = await fx.load();
    final cheap = FakeProvider('cheap', [_truncated()]);
    final big = FakeProvider('big', [_truncated()]);
    final seen = <String>[];
    final step = _FnStep('investigate', (ctx) async {
      final runner = ctx.stageRunner('implement');
      await _wpCall(runner, 2, 1, seen);
      await _wpCall(runner, 2, 2, seen);
      return const StepOutcome.succeeded();
    });
    final engine = _engine(bundle, step, cheap, big);
    final folder = await engine.prepare(fx.home);
    final running = engine.execute(folder);

    final escalation = await _answerNext(folder, EscalationClass.callFailure, 'abort');
    expect(await running, RunStatus.succeeded);
    expect(seen, ['next big:m2 after cheap:m1 (OUTPUT_TRUNCATED)', 'failed']);
    expect(escalation.question, startsWith(kAllRoutesFailedSummary));
    expect(escalation.question, contains('all routes failed: likely a scoping problem (WP too large or under-specified)'));
    expect(escalation.context, contains('- cheap:m1: OUTPUT_TRUNCATED'));
    expect(escalation.context, contains('- big:m2: OUTPUT_TRUNCATED'));
    expect(escalation.recommendation, 'reroute_wp');
    expect(escalation.options.map((o) => o.id), isNot(contains('rescue')));
    expect(EscalationStore(folder).list(), hasLength(1));
  });

  test('the last chain route is diagnosed before the lastrung escalation; every route shows its diagnosed cause', () async {
    final bundle = await fx.load();
    final cheap = FakeProvider('cheap', [_truncated()]);
    final big = FakeProvider('big', [_truncated()]);
    final seen = <String>[];
    final diagnosed = <String>[];
    final step = _FnStep('investigate', (ctx) async {
      final runner = ctx.stageRunner('implement') as CallFailureStageRunner;
      runner.diagnoseExhausted = (request) async {
        diagnosed.add('${request.failedRoute?.label} ${request.cause} next=${request.nextRoute?.label}');
        return 'too_large';
      };
      await _wpCall(runner, 2, 1, seen);
      runner.recordDiagnosis(2, 'cheap:m1', 'open_decision');
      await _wpCall(runner, 2, 2, seen);
      return const StepOutcome.succeeded();
    });
    final engine = _engine(bundle, step, cheap, big);
    final folder = await engine.prepare(fx.home);
    final running = engine.execute(folder);

    final escalation = await _answerNext(folder, EscalationClass.callFailure, 'abort');
    expect(await running, RunStatus.succeeded);
    expect(seen, ['next big:m2 after cheap:m1 (OUTPUT_TRUNCATED)', 'failed']);
    expect(diagnosed, ['big:m2 OUTPUT_TRUNCATED next=null']);
    expect(escalation.question, startsWith(kAllRoutesFailedSummary));
    expect(escalation.context, contains('- cheap:m1: open_decision'));
    expect(escalation.context, contains('- big:m2: too_large'));
    expect(escalation.context, isNot(contains('- big:m2: OUTPUT_TRUNCATED')));
    expect(escalation.context, contains('_FAILED.json'));
    final causes = folder.readArtifacts()[kWpRouteCausesKey] as Map;
    expect((causes['2'] as Map)['big:m2'], 'too_large');
  });

  test('a failing diagnosis of the last route never blocks the escalation and keeps the raw cause', () async {
    final bundle = await fx.load();
    final cheap = FakeProvider('cheap', [_truncated()]);
    final big = FakeProvider('big', [_truncated()]);
    final seen = <String>[];
    var calls = 0;
    final step = _FnStep('investigate', (ctx) async {
      final runner = ctx.stageRunner('implement') as CallFailureStageRunner;
      runner.diagnoseExhausted = (request) async {
        calls++;
        throw StateError('diagnosis down');
      };
      await _wpCall(runner, 2, 1, seen);
      await _wpCall(runner, 2, 2, seen);
      return const StepOutcome.succeeded();
    });
    final engine = _engine(bundle, step, cheap, big);
    final folder = await engine.prepare(fx.home);
    final running = engine.execute(folder);

    final escalation = await _answerNext(folder, EscalationClass.callFailure, 'abort');
    expect(await running, RunStatus.succeeded);
    expect(calls, 1);
    expect(escalation.question, startsWith(kAllRoutesFailedSummary));
    expect(escalation.context, contains('- big:m2: OUTPUT_TRUNCATED'));
  });

  test('without a chain a truncated WP call escalates with reroute_wp and no rescue option', () async {
    fx.write('workspaces/eng/runs/chain.run.yaml', _run(chain: false));
    final bundle = await fx.load();
    expect(bundle.run.fallback, isEmpty);
    final cheap = FakeProvider('cheap', [_truncated()]);
    final big = FakeProvider('big', const []);
    final seen = <String>[];
    final step = _FnStep('investigate', (ctx) async {
      await _wpCall(ctx.stageRunner('implement'), 2, 1, seen);
      return const StepOutcome.succeeded();
    });
    final engine = _engine(bundle, step, cheap, big);
    final folder = await engine.prepare(fx.home);
    final running = engine.execute(folder);

    final escalation = await _answerNext(folder, EscalationClass.callFailure, 'abort');
    expect(await running, RunStatus.succeeded);
    expect(seen, ['failed']);
    expect(escalation.recommendation, 'reroute_wp');
    expect(escalation.options.map((o) => o.id), ['retry', 'reroute', 'reroute_wp', 'abort']);
    expect(escalation.question, isNot(contains(kAllRoutesFailedSummary)));
    expect(big.requests, isEmpty);
  });

  test('chainFor follows the inheritance rules and nextInChain walks the list', () {
    const machine = MachineConfig(file: 'machine.yaml', name: 'm', home: '/tmp/gantry-home');
    final resolver = RunStageResolver(
      {
        'default': const RouteSpec(role: 'default', providerId: 'cheap', model: 'm1'),
        'review': const RouteSpec(role: 'review', providerId: 'claude', model: 'opus'),
      },
      machine,
      fallback: {
        'default': const [
          RouteSpec(role: 'default', providerId: 'cheap', model: 'm1'),
          RouteSpec(role: 'default', providerId: 'big', model: 'm3'),
          RouteSpec(role: 'default', providerId: 'big', model: 'm3'),
        ],
      },
    );
    expect(resolver.chainFor('review').map((r) => r.label), ['claude:opus']);
    final implement = resolver.chainFor('implement');
    expect(implement.map((r) => r.label), ['cheap:m1', 'big:m3']);
    expect(implement.every((r) => r.role == 'implement'), isTrue);
    final first = implement.first;
    expect(resolver.nextInChain('implement', first)!.label, 'big:m3');
    expect(resolver.nextInChain('implement', implement.last), isNull);
    expect(resolver.nextInChain('implement', const RouteSpec(role: 'implement', providerId: 'x', model: 'y')), isNull);
    expect(resolver.nextInChain('review', resolver.chainFor('review').single), isNull);
  });

  test('chainCauseOf classifies truncation, degeneration and exhausted retries', () {
    String? cause(Object e) => CallFailureStageRunner.chainCauseOf(e);
    expect(cause(ResponseParseException('cut', retryable: false, detailsCode: 'OUTPUT_TRUNCATED')), 'OUTPUT_TRUNCATED');
    expect(cause(AiApiException(200, 'stopped', finishReason: 'length')), 'OUTPUT_TRUNCATED');
    expect(cause(ResponseParseException('loop', detailsCode: kOutputDegenerateCode)), 'OUTPUT_DEGENERATE');
    expect(cause(UnexpectedResponseException(503, 'overloaded')), 'provider_failure');
    expect(cause(TimeoutException('slow')), 'provider_failure');
    expect(cause(BadRequestException('invalid request')), isNull);
    expect(cause(StateError('boom')), isNull);
    expect(
      CallFailureStageRunner.recommendationFor(
        ResponseParseException('cut', retryable: false, detailsCode: 'OUTPUT_TRUNCATED'),
        inWp: true,
      ),
      'reroute_wp',
    );
  });
}
