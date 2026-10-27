import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_kernel/gantry_platform_kernel.dart';
import 'package:gantry_platform_upper/gantry_platform_upper.dart';
import 'package:gantry_steps/gantry_steps.dart';
import 'package:ohlhof_software_ai_core/call.dart';
import 'package:ohlhof_software_ai_core/failures.dart';
import 'package:ohlhof_software_ai_core/providers.dart'
    show OpenAiCompatibleProvider, StructuredProvider, kOutputDegenerateCode;
import 'package:ohlhof_software_ai_core/schema.dart';
import 'package:ohlhof_software_ai_core/usage.dart' show CallUsage;
import 'package:test/test.dart';

import 'support/fake_provider.dart';

const _secret = 'sk-ant-test-SECRET-0042';
const _env = {'GANTRY_TEST_CLAUDE_KEY': _secret};

String _machine(String home, {String extra = ''}) => '''
gantry: 0
name: test-mac
home: "$home"
providers:
  claude:
    kind: anthropic
    keyEnv: GANTRY_TEST_CLAUDE_KEY
  backup:
    kind: openai
    keyEnv: GANTRY_TEST_BACKUP_KEY
toolchains:
  dart: fvm dart
prices:
  claude-opus-5-5: {in: 4, out: 20}
$extra''';

const _profileModels = '''
models:
  "claude:claude-opus-5-5":
    maxOutputTokens: 64000
    extraBody:
      default: {temperature: 0.1}
''';

const _deriveModels = '''
models:
  "claude:claude-opus-5-5":
    extraBody:
      default: {temperature: 0.1}
      implement: {presence_penalty: 0.3}
      derive_skeleton: {top_p: 0.5}
      derive_details: {seed: 7}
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

const _run = '''
gantry: 0
run: engine test
intent: Exercise the engine.
workspace: eng
notify: [done, failed, needs_you]
routing:
  default: "claude:claude-opus-5-5"
steps:
  - investigate:
      question: What exists?
      maxRounds: 1
  - triage: {}
  - report
''';

const _runFuse3x = '${_run}stopRules: {costFuse: 3x_estimate}\n';

const _runFuseUsd = '${_run}stopRules: {costFuse: 2usd}\n';

const _runReview = '''
gantry: 0
run: engine review test
intent: Exercise the review wiring.
workspace: eng
routing:
  default: "claude:claude-opus-5-5"
steps:
  - review: {}
''';

class _Fixture {
  _Fixture(this.root);

  final Directory root;

  String get home => '${root.path}/home';

  String get runFile => '${root.path}/workspaces/eng/runs/engine.run.yaml';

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
  String get outputName => 'engine_test';

  @override
  String get outputDescription => 'Engine test output.';
}

class _FnStep implements RunStep {
  _FnStep(this.type, this.body);

  @override
  final String type;

  final Future<StepOutcome> Function(StepContext ctx) body;

  int runs = 0;

  @override
  Future<StepOutcome> run(StepContext ctx) {
    runs++;
    return body(ctx);
  }
}

class _TestRegistry extends StepRegistry {
  _TestRegistry(this.steps);

  final Map<String, RunStep> steps;

  @override
  RunStep create(StepSpec spec) => steps[spec.type] ?? super.create(spec);
}

/// A step factory that implements the platform interface directly (no StepRegistry) and records every step it ran.
class _DirectFactory implements StepFactory {
  final List<String> ran = [];

  @override
  RunStep create(StepSpec spec) => _FnStep(spec.type, (_) async {
    ran.add(spec.type);
    return const StepOutcome.succeeded(note: 'direct factory');
  });
}

class _RecordingNotifier implements RunNotifier {
  final List<String> kinds = [];

  @override
  Future<void> notify(String kind, RunState state, String summary) async => kinds.add(kind);
}

RunEngine _engine(
  ConfigBundle bundle,
  List<RunStep> steps, {
  FakeProvider? provider,
  RunNotifier? notifier,
  Map<String, StructuredProvider> extraProviders = const {},
  ServiceRegistry? services,
}) {
  return RunEngine(
    bundle: bundle,
    registry: _TestRegistry({for (final s in steps) s.type: s}),
    services: services,
    providers: {'claude': provider ?? FakeProvider('claude', const []), ...extraProviders},
    env: _env,
    notifier: notifier,
    escalationPollInterval: const Duration(milliseconds: 20),
    cancelPollInterval: const Duration(milliseconds: 20),
    retrySleep: (_) async {},
  );
}

_FnStep _aiStep(String type, {String input = 'What exists?'}) => _FnStep(type, (ctx) async {
  final result = await ctx.stageRunner(type).execute(stage: type, part: _Part(), input: input);
  return StepOutcome.succeeded(note: 'answered', artifacts: {'dossier': result.json['summary']});
});

_FnStep _okStep(String type) => _FnStep(type, (_) async => const StepOutcome.succeeded());

/// A step that runs implement calls tagged WP 1 attempt 1, WP 1 attempt 2 and WP 2 attempt 1, recording the answers.
_FnStep _wpCallsStep(List<String> seen) => _FnStep('investigate', (ctx) async {
  final runner = ctx.stageRunner('implement');
  for (final t in const [(1, 1), (1, 2), (2, 1)]) {
    final r = await runner.execute(
      stage: 'implement',
      part: _Part(),
      input: 'WP ${t.$1} attempt ${t.$2}',
      tags: {'wp': t.$1, 'attempt': t.$2},
    );
    seen.add('${r.json['summary']}');
  }
  return const StepOutcome.succeeded();
});

List<String> _types(RunFolder folder) => [
  for (final e in folder.readEvents())
    if (e.type != RunEventType.info && e.type != RunEventType.warning) e.type,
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

Future<Escalation> _answerNext(
  RunFolder folder,
  String escalationClass,
  String optionId, {
  String text = 'test answer',
}) async {
  final store = EscalationStore(folder);
  final escalation = await _eventually(() {
    for (final e in store.list()) {
      if (e.escalationClass == escalationClass && store.readAnswer(e.id) == null) return e;
    }
    return null;
  });
  store.writeAnswer(EscalationAnswer(escalationId: escalation.id, optionId: optionId, text: text, at: DateTime.now()));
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
    tmp = Directory.systemTemp.createTempSync('gantry_engine_');
    fx = _Fixture(tmp)
      ..write('machine/machine.yaml', _machine('${tmp.path}/home'))
      ..write('workspaces/eng/workspace.yaml', _workspace)
      ..write('workspaces/eng/runs/engine.run.yaml', _run);
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  test('events order, state transitions, call record, estimate and minimal report', () async {
    final bundle = await fx.load();
    final provider = FakeProvider('claude', [
      {'summary': 'ok'},
    ]);
    final notifier = _RecordingNotifier();
    RunStatus? statusDuringStep;
    final triage = _FnStep('triage', (ctx) async {
      statusDuringStep = ctx.folder.readState()!.status;
      return const StepOutcome.succeeded(note: 'nothing to triage');
    });
    final engine = _engine(bundle, [_aiStep('investigate'), triage], provider: provider, notifier: notifier);

    final folder = await engine.prepare(fx.home);
    expect(folder.readState()!.status, RunStatus.queued);
    expect(folder.readState()!.estimateUsd, closeTo(1.04, 1e-9));
    expect(File('${folder.path}/run.yaml').existsSync(), isTrue);
    expect(File('${folder.path}/workspace.yaml').existsSync(), isTrue);

    final status = await engine.execute(folder);
    expect(status, RunStatus.succeeded);
    expect(statusDuringStep, RunStatus.running);

    expect(_types(folder), [
      'run_started',
      'step_started',
      'call_started',
      'call_finished',
      'cost_update',
      'step_finished',
      'step_started',
      'step_finished',
      'step_started',
      'step_finished',
      'run_finished',
    ]);
    final events = folder.readEvents();
    expect([for (final e in events) e.seq], List.generate(events.length, (i) => i + 1));
    expect(File(folder.logPath).readAsLinesSync(), hasLength(events.length));

    final state = folder.readState()!;
    expect(state.status, RunStatus.succeeded);
    expect(state.currentStepIndex, 3);
    expect(state.stepResults.map((r) => r.status), ['succeeded', 'succeeded', 'succeeded']);
    expect(state.spentUsd, greaterThan(0));

    final callEvent = events.firstWhere((e) => e.type == RunEventType.callFinished);
    expect(callEvent.data['file'], 'calls/${callEvent.seq.toString().padLeft(4, '0')}_investigate_investigate.json');
    final record = jsonDecode(File('${folder.path}/${callEvent.data['file']}').readAsStringSync()) as Map<String, dynamic>;
    expect(record['model'], 'claude-opus-5-5');
    expect(record['input'], 'What exists?');
    expect(provider.requests.single.maxTokens, 128000);
    expect(provider.requests.single.extraBody, isNull);

    expect(folder.readArtifacts()['dossier'], 'ok');
    expect(File(folder.reportPath).readAsStringSync(), contains('Status: succeeded'));
    expect(notifier.kinds, ['done']);
  });

  test('the engine runs steps from a factory that implements StepFactory directly', () async {
    final bundle = await fx.load();
    final factory = _DirectFactory();
    expect(factory, isNot(isA<StepRegistry>()));
    final engine = RunEngine(
      bundle: bundle,
      registry: factory,
      providers: {'claude': FakeProvider('claude', const [])},
      env: _env,
      escalationPollInterval: const Duration(milliseconds: 20),
      cancelPollInterval: const Duration(milliseconds: 20),
      retrySleep: (_) async {},
    );
    final folder = await engine.prepare(fx.home);
    expect(await engine.execute(folder), RunStatus.succeeded);
    expect(factory.ran, ['investigate', 'triage', 'report']);
    final state = folder.readState()!;
    expect(state.stepResults.map((r) => r.note), ['direct factory', 'direct factory', 'direct factory']);
  });

  test('a models profile sends its maxOutputTokens and extraBody with the request', () async {
    fx.write('machine/machine.yaml', _machine('${tmp.path}/home', extra: _profileModels));
    final bundle = await fx.load();
    final provider = FakeProvider('claude', [
      {'summary': 'ok'},
    ]);
    final engine = _engine(bundle, [_aiStep('investigate'), _okStep('triage')], provider: provider);
    final folder = await engine.prepare(fx.home);
    expect(await engine.execute(folder), RunStatus.succeeded);

    final request = provider.requests.single;
    expect(request.maxTokens, 64000);
    expect(request.extraBody, {'temperature': 0.1});
    final started = folder.readEvents().firstWhere((e) => e.type == RunEventType.callStarted);
    expect(started.data['maxTokens'], 64000);
  });

  test('derive skeleton and details calls send their own profile extraBody, not the implement one', () async {
    fx.write('machine/machine.yaml', _machine('${tmp.path}/home', extra: _deriveModels));
    final bundle = await fx.load();
    final provider = FakeProvider('claude', [
      {'summary': 'a'},
      {'summary': 'b'},
      {'summary': 'c'},
    ]);
    final step = _FnStep('investigate', (ctx) async {
      final runner = ctx.stageRunner('implement');
      for (final stage in const ['derive_skeleton', 'derive_details', 'implement']) {
        await runner.execute(stage: stage, part: _Part(), input: stage);
      }
      return const StepOutcome.succeeded();
    });
    final engine = _engine(bundle, [step, _okStep('triage')], provider: provider);
    final folder = await engine.prepare(fx.home);
    expect(await engine.execute(folder), RunStatus.succeeded);

    expect(provider.requests, hasLength(3));
    expect(provider.requests[0].extraBody, {'temperature': 0.1, 'top_p': 0.5});
    expect(provider.requests[1].extraBody, {'temperature': 0.1, 'seed': 7});
    expect(provider.requests[2].extraBody, {'temperature': 0.1, 'presence_penalty': 0.3});
    expect(provider.requests.map((r) => r.model).toSet(), {'claude-opus-5-5'});

    final resolver = FixedRoleResolver(RunStageResolver(bundle.run.routing, bundle.machine), 'implement');
    final skeleton = await resolver.resolve('derive_skeleton');
    expect(skeleton.providerId, 'claude');
    expect(skeleton.extraBody, isNot(contains('presence_penalty')));
    expect((await resolver.resolve('derive_details')).extraBody, {'temperature': 0.1, 'seed': 7});
    expect((await resolver.resolve('implement')).extraBody, {'temperature': 0.1, 'presence_penalty': 0.3});
  });

  test('buildProviders passes the provider-default profile watchdog to createProvider', () {
    final machine = MachineConfig(
      file: 'machine.yaml',
      name: 'm',
      home: '/tmp/gantry-home',
      providers: const {
        'lyceum': ProviderSpec(
          id: 'lyceum',
          kind: 'openai_compatible',
          keyEnv: 'GANTRY_TEST_LYCEUM_KEY',
          baseUrl: 'https://example.invalid/v1',
        ),
        'plain': ProviderSpec(
          id: 'plain',
          kind: 'openai_compatible',
          keyEnv: 'GANTRY_TEST_LYCEUM_KEY',
          baseUrl: 'https://example.invalid/v1',
        ),
      },
      models: const {'lyceum': ModelProfile(key: 'lyceum', watchdog: WatchdogProfile(enabled: false))},
    );
    final built = buildProviders(machine, {'GANTRY_TEST_LYCEUM_KEY': 'k-1234567890'});
    expect(built.warnings, isEmpty);
    final lyceum = built.providers['lyceum'] as OpenAiCompatibleProvider;
    expect(lyceum.watchdog, isNotNull);
    expect(lyceum.watchdog!.enabled, isFalse);
    final plain = built.providers['plain'] as OpenAiCompatibleProvider;
    expect(plain.watchdog, isNull);
  });

  test('an exact-route watchdog gets its own provider instance and the route resolves to it', () {
    final machine = MachineConfig(
      file: 'machine.yaml',
      name: 'm',
      home: '/tmp/gantry-home',
      providers: const {
        'lyceum': ProviderSpec(
          id: 'lyceum',
          kind: 'openai_compatible',
          keyEnv: 'GANTRY_TEST_LYCEUM_KEY',
          baseUrl: 'https://example.invalid/v1',
        ),
      },
      models: const {
        'lyceum': ModelProfile(key: 'lyceum', watchdog: WatchdogProfile(minRepeats: 30)),
        'lyceum:quiet': ModelProfile(key: 'lyceum:quiet', watchdog: WatchdogProfile(enabled: false)),
      },
    );
    final built = buildProviders(machine, {'GANTRY_TEST_LYCEUM_KEY': 'k-1234567890'});
    expect(built.warnings, isEmpty);
    final base = built.providers['lyceum'] as OpenAiCompatibleProvider;
    expect(base.watchdog!.enabled, isTrue);
    expect(base.watchdog!.minRepeats, 30);
    final quietKey = routeProviderKey('lyceum', 'quiet');
    final quiet = built.providers[quietKey] as OpenAiCompatibleProvider;
    expect(quiet.watchdog!.enabled, isFalse);
    expect(quiet.providerId, 'lyceum');
    expect(baseProviderIdOf(quietKey), 'lyceum');

    final resolver = RunStageResolver({
      'default': const RouteSpec(role: 'default', providerId: 'lyceum', model: 'quiet'),
      'review': const RouteSpec(role: 'review', providerId: 'lyceum', model: 'loud'),
    }, machine);
    expect(resolver.configFor('implement').providerId, quietKey);
    expect(resolver.configFor('implement').model, 'quiet');
    expect(resolver.configFor('review').providerId, 'lyceum');

    final fake = FakeProvider('lyceum', const []);
    final aliased = withRouteProviderAliases({'lyceum': fake}, machine);
    expect(aliased[quietKey], same(fake));
    expect(aliased['lyceum'], same(fake));
  });

  test('a missing step fails the run; resume continues at currentStepIndex with monotonic seq', () async {
    final bundle = await fx.load();
    final investigate = _okStep('investigate');
    final first = _engine(bundle, [investigate, const NotAvailableStep('triage')]);
    final folder = await first.prepare(fx.home);
    expect(await first.execute(folder), RunStatus.failed);

    final failedState = folder.readState()!;
    expect(failedState.stepResults[1].status, 'failed');
    expect(failedState.stepResults[1].note, contains('not available'));
    expect(failedState.stepResults[2].status, 'succeeded');

    failedState.currentStepIndex = 1;
    failedState.stepResults.removeWhere((r) => r.index >= 1);
    failedState.status = RunStatus.interrupted;
    folder.writeState(failedState);

    final reopened = await RunFolder.open(fx.home, folder.runId);
    expect(reopened.lastSeq, folder.lastSeq);
    final triage = _okStep('triage');
    final second = _engine(bundle, [investigate, triage]);
    expect(await second.execute(reopened), RunStatus.succeeded);
    expect(investigate.runs, 1);
    expect(triage.runs, 1);

    final events = reopened.readEvents();
    expect([for (final e in events) e.seq], List.generate(events.length, (i) => i + 1));
    final starts = events.where((e) => e.type == RunEventType.runStarted).toList();
    expect(starts, hasLength(2));
    expect(starts.last.data['resumed'], isTrue);
    expect(starts.last.data['fromStep'], 1);
    expect(reopened.readState()!.stepResults.map((r) => r.status), ['succeeded', 'succeeded', 'succeeded']);
  });

  test('cancel via cancel.request skips the remaining steps but runs the report step', () async {
    final bundle = await fx.load();
    final notifier = _RecordingNotifier();
    final investigate = _FnStep('investigate', (ctx) async {
      Timer(const Duration(milliseconds: 100), () => ctx.folder.requestCancel('test cancel'));
      await ctx.cancel.whenCancelled.timeout(const Duration(seconds: 5));
      return const StepOutcome.succeeded();
    });
    final triage = _okStep('triage');
    final engine = _engine(bundle, [investigate, triage], notifier: notifier);
    final folder = await engine.prepare(fx.home);

    expect(await engine.execute(folder), RunStatus.cancelled);
    expect(triage.runs, 0);
    final events = folder.readEvents();
    expect(events.where((e) => e.type == RunEventType.cancelRequested), hasLength(1));
    final triageFinished = events.firstWhere((e) => e.type == RunEventType.stepFinished && e.data['type'] == 'triage');
    expect(triageFinished.data['status'], 'skipped');
    final reportFinished = events.firstWhere((e) => e.type == RunEventType.stepFinished && e.data['type'] == 'report');
    expect(reportFinished.data['status'], 'succeeded');
    expect(folder.readState()!.status, RunStatus.cancelled);
    expect(File(folder.reportPath).readAsStringSync(), contains('Status: cancelled'));
    expect(notifier.kinds, isEmpty);
  });

  test('escalation waits in waiting_human, is answered via file and reused by signature', () async {
    final bundle = await fx.load();
    final notifier = _RecordingNotifier();
    Escalation question() => const Escalation(
      escalationClass: EscalationClass.contractChange,
      question: 'May the API contract change?',
      context: 'The plan needs a new field.',
      options: [
        EscalationOption(id: 'yes', label: 'Yes', consequence: 'the API changes'),
        EscalationOption(id: 'no', label: 'No', consequence: 'the WP is re-scoped'),
      ],
      recommendation: 'no',
      signature: 'contract:api',
    );
    final answers = <String?>[];
    final investigate = _FnStep('investigate', (ctx) async {
      answers.add((await ctx.escalate(question())).optionId);
      answers.add((await ctx.escalate(question())).optionId);
      return const StepOutcome.succeeded();
    });
    final engine = _engine(bundle, [investigate, _okStep('triage')], notifier: notifier);
    final folder = await engine.prepare(fx.home);
    final running = engine.execute(folder);

    final store = EscalationStore(folder);
    final pending = await _eventually(() => store.list().isEmpty ? null : store.list().first);
    await _eventually(() => folder.readState()?.status == RunStatus.waitingHuman ? true : null);
    expect(folder.readState()!.waitingEscalationId, pending.id);
    expect(pending.id, '${folder.runId}.e1');
    expect(File('${folder.escalationsDir}/${pending.id}.md').readAsStringSync(), contains('May the API contract change?'));
    expect(EscalationStore.locate(fx.home, pending.id), folder.path);

    store.writeAnswer(EscalationAnswer(escalationId: pending.id, optionId: 'yes', text: 'go ahead', at: DateTime.now()));
    expect(await running, RunStatus.succeeded);
    expect(answers, ['yes', 'yes']);
    expect(store.list(), hasLength(1));

    final events = folder.readEvents();
    expect(events.where((e) => e.type == RunEventType.escalation), hasLength(1));
    final answerEvents = events.where((e) => e.type == RunEventType.answer).toList();
    expect(answerEvents.map((e) => e.data['reused']), [false, true]);
    expect(notifier.kinds, ['needs_you', 'done']);
    expect(folder.readState()!.waitingEscalationId, isNull);
  });

  test('an answer with text becomes decision a1 in later prompts and the report, once across a resume', () async {
    final bundle = await fx.load();
    const answerText = 'keep the public API stable';
    Escalation question() => const Escalation(
      escalationClass: EscalationClass.contractChange,
      question: 'May the public API change?',
      options: [
        EscalationOption(id: 'yes', label: 'Yes', consequence: 'the API changes'),
        EscalationOption(id: 'no', label: 'No', consequence: 'the WP is re-scoped'),
      ],
      recommendation: 'no',
      signature: 'contract:public-api',
    );
    _FnStep escalating() => _FnStep('investigate', (ctx) async {
      await ctx.escalate(question());
      return const StepOutcome.succeeded();
    });
    _FnStep prompting() => _FnStep('triage', (ctx) async {
      final input = 'Decide what to do.\n${renderDecisionBlock(ctx.decisions)}';
      await ctx.stageRunner('triage').execute(stage: 'triage', part: _Part(), input: input);
      return const StepOutcome.succeeded();
    });

    final provider = FakeProvider('claude', [
      {'summary': 'ok'},
    ]);
    final engine = _engine(bundle, [escalating(), prompting()], provider: provider);
    final folder = await engine.prepare(fx.home);
    final running = engine.execute(folder);
    final escalation = await _answerNext(folder, EscalationClass.contractChange, 'yes', text: answerText);
    expect(await running, RunStatus.succeeded);

    final input = provider.requests.single.input;
    expect(input, contains('[a1]'));
    expect(input, contains(answerText));

    final state = folder.readState()!;
    final recorded = state.decisions.where((d) => d.fromAnswer).toList();
    expect(recorded, hasLength(1));
    expect(recorded.single.id, 'a1');
    expect(recorded.single.source, escalation.id);
    expect(recorded.single.text, contains(answerText));
    expect(File(folder.reportPath).readAsStringSync(), contains(answerText));

    state.currentStepIndex = 0;
    state.stepResults.clear();
    state.status = RunStatus.interrupted;
    folder.writeState(state);

    final reopened = await RunFolder.open(fx.home, folder.runId);
    final provider2 = FakeProvider('claude', [
      {'summary': 'again'},
    ]);
    final resumed = _engine(bundle, [escalating(), prompting()], provider: provider2);
    expect(await resumed.execute(reopened), RunStatus.succeeded);

    final resumedInput = provider2.requests.single.input;
    expect('[a1]'.allMatches(resumedInput), hasLength(1));
    expect(resumedInput, isNot(contains('[a2]')));
    expect(resumedInput, contains(answerText));
    final after = reopened.readState()!.decisions.where((d) => d.fromAnswer).toList();
    expect(after.map((d) => d.id), ['a1']);
    expect(EscalationStore(reopened).list(), hasLength(1));
  });

  test('cost fuse escalates; continue raises the fuse to the next multiple', () async {
    fx.write('workspaces/eng/runs/engine.run.yaml', _runFuse3x);
    final bundle = await fx.load();
    final provider = FakeProvider('claude', [
      {'summary': 'expensive'},
    ], inputTokens: 1000000, outputTokens: 0);
    final engine = _engine(bundle, [_aiStep('investigate'), _okStep('triage')], provider: provider);
    final folder = await engine.prepare(fx.home);
    final running = engine.execute(folder);

    final escalation = await _answerNext(folder, EscalationClass.costFuse, 'continue');
    expect(escalation.signature, 'cost_fuse:3.0');
    expect(await running, RunStatus.succeeded);

    final state = folder.readState()!;
    expect(state.spentUsd, closeTo(4.0, 1e-9));
    expect(state.fuseMultiplier, 4);
    final decisions = [
      for (final e in folder.readEvents())
        if (e.type == RunEventType.stopRule) e.data['decision'],
    ];
    expect(decisions, ['escalate', 'continue']);
  });

  test('cost fuse escalation answered with stop fails the run', () async {
    fx.write('workspaces/eng/runs/engine.run.yaml', _runFuse3x);
    final bundle = await fx.load();
    final notifier = _RecordingNotifier();
    final provider = FakeProvider('claude', [
      {'summary': 'expensive'},
    ], inputTokens: 1000000, outputTokens: 0);
    final triage = _okStep('triage');
    final engine = _engine(bundle, [_aiStep('investigate'), triage], provider: provider, notifier: notifier);
    final folder = await engine.prepare(fx.home);
    final running = engine.execute(folder);

    await _answerNext(folder, EscalationClass.costFuse, 'stop');
    expect(await running, RunStatus.failed);
    expect(triage.runs, 0);
    final decisions = [
      for (final e in folder.readEvents())
        if (e.type == RunEventType.stopRule) e.data['decision'],
    ];
    expect(decisions, ['escalate', 'stop']);
    expect(File(folder.reportPath).readAsStringSync(), contains('Status: failed'));
    expect(notifier.kinds, ['needs_you', 'failed']);
  });

  test('an absolute USD cost fuse trips independent of the estimate', () async {
    fx.write('workspaces/eng/runs/engine.run.yaml', _runFuseUsd);
    final bundle = await fx.load();
    expect(bundle.run.stopRules.costFuse, const CostFuse.usd(2));
    final provider = FakeProvider('claude', [
      {'summary': 'expensive'},
    ], inputTokens: 1000000, outputTokens: 0);
    final triage = _okStep('triage');
    final engine = _engine(bundle, [_aiStep('investigate'), triage], provider: provider);
    final folder = await engine.prepare(fx.home);
    expect(folder.readState()!.fuseMultiplier, 1);
    final running = engine.execute(folder);

    final escalation = await _answerNext(folder, EscalationClass.costFuse, 'stop');
    expect(escalation.signature, 'cost_fuse_usd:2.00');
    expect(escalation.question, contains('cost cap'));
    expect(await running, RunStatus.failed);
    expect(triage.runs, 0);
    final tripped = folder.readEvents().firstWhere((e) => e.type == RunEventType.stopRule);
    expect(tripped.data['limitUsd'], 2.0);
  });

  test('a truncated call with usage is recorded as FAILED with usage and cost and recommends reroute', () async {
    final bundle = await fx.load();
    final raw = '${'x' * 5000}{"stop_reason":"max_tokens"}';
    final provider = FakeProvider('claude', [
      AiApiException(
        200,
        'output truncated at max_tokens',
        rawResponse: raw,
        failureCategory: AiFailureCategory.parseFailure,
        phase: 'response_parse',
        detailsCode: 'OUTPUT_TRUNCATED',
        finishReason: 'max_tokens',
        usage: const CallUsage(
          provider: 'claude',
          model: 'claude-opus-5-5',
          inputTokens: 1000,
          outputTokens: 128000,
          durationMs: 5,
        ),
      ),
    ]);
    final triage = _okStep('triage');
    final engine = _engine(bundle, [_aiStep('investigate'), triage], provider: provider);
    final folder = await engine.prepare(fx.home);
    final running = engine.execute(folder);

    final escalation = await _answerNext(folder, EscalationClass.callFailure, 'abort');
    expect(escalation.recommendation, 'reroute');
    expect(escalation.options.map((o) => o.id), ['retry', 'reroute', 'reroute_wp', 'abort']);
    expect(escalation.step, 'investigate');
    expect(escalation.context, contains('input 1000, output 128000'));
    expect(escalation.context, isNot(contains('v0.1.')));
    expect(await running, RunStatus.failed);
    expect(triage.runs, 0);
    expect(provider.requests, hasLength(1));
    expect(folder.readState()!.stepResults.first.status, 'failed');

    final failedEvent = folder.readEvents().firstWhere(
      (e) => e.type == RunEventType.callFinished && e.data['ok'] == false,
    );
    final file = failedEvent.data['file'] as String;
    expect(file, 'calls/${failedEvent.seq.toString().padLeft(4, '0')}_investigate_investigate_FAILED.json');
    expect(failedEvent.data['costUsd'], closeTo(2.564, 1e-9));
    expect(failedEvent.data['finishReason'], 'max_tokens');
    expect(escalation.question, contains(file));
    expect(escalation.context, contains('OUTPUT_TRUNCATED'));

    final record = jsonDecode(File('${folder.path}/$file').readAsStringSync()) as Map<String, dynamic>;
    expect(record['step'], 'investigate');
    expect(record['role'], 'investigate');
    expect(record['provider'], 'claude');
    expect(record['model'], 'claude-opus-5-5');
    expect(record['attempts'], 1);
    final error = record['error'] as Map<String, dynamic>;
    expect(error['class'], 'AiApiException');
    expect(error['detailsCode'], 'OUTPUT_TRUNCATED');
    expect(error['finishReason'], 'max_tokens');
    expect(error['phase'], 'response_parse');
    expect(error['retryable'], isFalse);
    expect(error['failureCategory'], 'parseFailure');
    expect(error['message'], 'output truncated at max_tokens');
    final request = record['request'] as Map<String, dynamic>;
    expect(request['schemaName'], 'engine_test');
    expect(request['maxOutputTokens'], 128000);
    expect(request['inputChars'], 'What exists?'.length);
    expect(request['systemChars'], 'Answer briefly.'.length);
    expect(request['userTokensEstimate'], greaterThan(0));
    expect((record['rawResponseTail'] as String).length, 4000);
    expect(record['rawResponseTail'], endsWith('"max_tokens"}'));
    final usage = record['usage'] as Map<String, dynamic>;
    expect(usage['inputTokens'], 1000);
    expect(usage['outputTokens'], 128000);
    expect(record['usageNote'], isNull);
    expect(record['costUsd'], closeTo(2.564, 1e-9));
    expect(folder.readState()!.spentUsd, closeTo(2.564, 1e-9));
  });

  test('a degenerate stream without usage recommends retry and notes the missing usage', () async {
    final bundle = await fx.load();
    ResponseParseException degenerate() => ResponseParseException(
      'output degenerated into a repetition loop (stream aborted early)',
      retryable: true,
      detailsCode: kOutputDegenerateCode,
    );
    final provider = FakeProvider('claude', [degenerate(), degenerate(), degenerate()]);
    final engine = _engine(bundle, [_aiStep('investigate'), _okStep('triage')], provider: provider);
    final folder = await engine.prepare(fx.home);
    final running = engine.execute(folder);

    final escalation = await _answerNext(folder, EscalationClass.callFailure, 'abort');
    expect(escalation.recommendation, 'retry');
    expect(escalation.context, contains('Usage on failure: not reported by the provider'));
    expect(await running, RunStatus.failed);
    expect(provider.requests, hasLength(3));

    final failedEvent = folder.readEvents().firstWhere(
      (e) => e.type == RunEventType.callFinished && e.data['ok'] == false,
    );
    final record =
        jsonDecode(File('${folder.path}/${failedEvent.data['file']}').readAsStringSync()) as Map<String, dynamic>;
    expect(record['attempts'], 3);
    expect((record['error'] as Map)['detailsCode'], kOutputDegenerateCode);
    expect(record['usage'], isNull);
    expect(record['usageNote'], 'not reported by the provider');
    expect(record['costUsd'], isNull);
    expect(folder.readState()!.spentUsd, 0);
  });

  test('recommendationFor follows the core codes', () {
    String rec(Object e) => CallFailureStageRunner.recommendationFor(e);
    expect(
      rec(ResponseParseException('loop - max_tokens truncated text', detailsCode: kOutputDegenerateCode)),
      'retry',
    );
    expect(rec(ResponseParseException('cut', retryable: false, detailsCode: 'OUTPUT_TRUNCATED')), 'reroute');
    expect(rec(AiApiException(200, 'stopped', finishReason: 'length')), 'reroute');
    expect(rec(AiApiException(200, 'stopped', finishReason: 'MAX_TOKENS')), 'reroute');
    expect(rec(BadRequestException('maximum context length exceeded')), 'reroute');
    expect(rec(NetworkException('socket closed')), 'retry');
    expect(rec(UnexpectedResponseException(502, 'bad gateway')), 'retry');
    expect(rec(TimeoutException('slow')), 'retry');
    expect(rec(BadRequestException('invalid request')), 'abort');
    expect(rec(UnauthorizedException('nope')), 'abort');
  });

  test('retry repeats the same call after a final 5xx failure', () async {
    final bundle = await fx.load();
    final provider = FakeProvider('claude', [
      UnexpectedResponseException(503, 'overloaded', retryable: false),
      {'summary': 'second time'},
    ]);
    final engine = _engine(bundle, [_aiStep('investigate'), _okStep('triage')], provider: provider);
    final folder = await engine.prepare(fx.home);
    final running = engine.execute(folder);

    final escalation = await _answerNext(folder, EscalationClass.callFailure, 'retry');
    expect(escalation.recommendation, 'retry');
    expect(await running, RunStatus.succeeded);
    expect(provider.requests, hasLength(2));
    expect(folder.readArtifacts()['dossier'], 'second time');
    final calls = Directory(folder.callsDir).listSync().map((f) => f.uri.pathSegments.last).toList();
    expect(calls.where((n) => n.endsWith('_FAILED.json')), hasLength(1));
    expect(calls, hasLength(2));
  });

  test('reroute validates the provider, switches the role for the run and survives a resume', () async {
    final bundle = await fx.load();
    final claude = FakeProvider('claude', [
      BadRequestException('prompt is too long: context length exceeded'),
    ]);
    final backup = FakeProvider('backup', [
      {'summary': 'rerouted'},
    ]);
    final engine = _engine(
      bundle,
      [_aiStep('investigate'), _okStep('triage')],
      provider: claude,
      extraProviders: {'backup': backup},
    );
    final folder = await engine.prepare(fx.home);
    final running = engine.execute(folder);

    final first = await _answerNext(folder, EscalationClass.callFailure, 'reroute', text: 'nope:some-model');
    expect(first.recommendation, 'reroute');
    final second = await _answerNext(folder, EscalationClass.callFailure, 'reroute', text: 'backup:gpt-5');
    expect(second.context, contains('nope'));
    expect(await running, RunStatus.succeeded);

    expect(claude.requests, hasLength(1));
    expect(backup.requests.single.model, 'gpt-5');
    expect(backup.requests.single.maxTokens, 128000);
    expect(folder.readArtifacts()['dossier'], 'rerouted');
    expect(folder.readRoutingOverrides(), {'investigate': 'backup:gpt-5'});
    expect(folder.readState()!.routeOverrides, {'investigate': 'backup:gpt-5'});
    expect(folder.readState()!.wpRouteOverrides, isEmpty);

    _resetForResume(folder);

    final reopened = await RunFolder.open(fx.home, folder.runId);
    final claude2 = FakeProvider('claude', const []);
    final backup2 = FakeProvider('backup', [
      {'summary': 'again'},
    ]);
    final resumedEngine = _engine(
      bundle,
      [_aiStep('investigate'), _okStep('triage')],
      provider: claude2,
      extraProviders: {'backup': backup2},
    );
    expect(await resumedEngine.execute(reopened), RunStatus.succeeded);
    expect(claude2.requests, isEmpty);
    expect(backup2.requests.single.model, 'gpt-5');
    expect(reopened.readArtifacts()['dossier'], 'again');
  });

  test('reroute_wp moves only the failing WP (all its attempts), the next WP keeps its route, also after resume', () async {
    final bundle = await fx.load();
    final claude = FakeProvider('claude', [
      BadRequestException('invalid request'),
      {'summary': 'wp2 on claude'},
    ]);
    final backup = FakeProvider('backup', [
      {'summary': 'wp1 a1 on backup'},
      {'summary': 'wp1 a2 on backup'},
    ]);
    final seen = <String>[];
    final engine = _engine(
      bundle,
      [_wpCallsStep(seen), _okStep('triage')],
      provider: claude,
      extraProviders: {'backup': backup},
    );
    final folder = await engine.prepare(fx.home);
    final running = engine.execute(folder);

    final escalation = await _answerNext(folder, EscalationClass.callFailure, 'reroute_wp', text: 'backup:gpt-5');
    expect(escalation.options.map((o) => o.id), contains('reroute_wp'));
    expect(escalation.context, contains('Work package: 1'));
    expect(escalation.context, contains('reroute_wp'));
    expect(escalation.question, contains('WP 1'));
    expect(await running, RunStatus.succeeded);

    expect(seen, ['wp1 a1 on backup', 'wp1 a2 on backup', 'wp2 on claude']);
    expect(claude.requests, hasLength(2));
    expect(backup.requests.map((r) => r.model), ['gpt-5', 'gpt-5']);
    expect(folder.readRoutingOverrides(), isEmpty);
    final state = folder.readState()!;
    expect(state.routeOverrides, isEmpty);
    expect(state.wpRouteOverrides, {'implement#1': 'backup:gpt-5'});

    _resetForResume(folder);
    final reopened = await RunFolder.open(fx.home, folder.runId);
    final claude2 = FakeProvider('claude', [
      {'summary': 'wp2 again on claude'},
    ]);
    final backup2 = FakeProvider('backup', [
      {'summary': 'wp1 a1 again'},
      {'summary': 'wp1 a2 again'},
    ]);
    final seen2 = <String>[];
    final resumed = _engine(
      bundle,
      [_wpCallsStep(seen2), _okStep('triage')],
      provider: claude2,
      extraProviders: {'backup': backup2},
    );
    expect(await resumed.execute(reopened), RunStatus.succeeded);
    expect(seen2, ['wp1 a1 again', 'wp1 a2 again', 'wp2 again on claude']);
    expect(claude2.requests, hasLength(1));
    expect(backup2.requests, hasLength(2));
    expect(EscalationStore(reopened).list(), hasLength(1));
  });

  test('reroute_wp outside a work package reroutes the repeated call only', () async {
    final bundle = await fx.load();
    final claude = FakeProvider('claude', [
      BadRequestException('invalid request'),
      {'summary': 'second on claude'},
    ]);
    final backup = FakeProvider('backup', [
      {'summary': 'first on backup'},
    ]);
    final seen = <String>[];
    final step = _FnStep('investigate', (ctx) async {
      for (var i = 0; i < 2; i++) {
        final r = await ctx.stageRunner('investigate').execute(stage: 'investigate', part: _Part(), input: 'call $i');
        seen.add('${r.json['summary']}');
      }
      return const StepOutcome.succeeded();
    });
    final engine = _engine(bundle, [step, _okStep('triage')], provider: claude, extraProviders: {'backup': backup});
    final folder = await engine.prepare(fx.home);
    final running = engine.execute(folder);

    final escalation = await _answerNext(folder, EscalationClass.callFailure, 'reroute_wp', text: 'backup:gpt-5');
    expect(escalation.context, contains('repeated call only'));
    expect(await running, RunStatus.succeeded);

    expect(seen, ['first on backup', 'second on claude']);
    expect(backup.requests.single.model, 'gpt-5');
    expect(folder.readRoutingOverrides(), isEmpty);
    expect(folder.readState()!.wpRouteOverrides, isEmpty);
    expect(folder.readState()!.routeOverrides, isEmpty);
  });

  test('RunStageResolver looks up the WP override, then the run override, then the routing', () async {
    final bundle = await fx.load();
    final resolver = RunStageResolver(bundle.run.routing, bundle.machine);
    resolver.setWpOverride(const RouteSpec(role: 'implement', providerId: 'backup', model: 'gpt-5'), 2);
    expect(resolver.routeFor('implement', wp: 2)!.label, 'backup:gpt-5');
    expect(resolver.routeFor('implement', wp: 3)!.label, 'claude:claude-opus-5-5');
    expect(resolver.routeFor('implement')!.label, 'claude:claude-opus-5-5');
    expect(resolver.routeFor('review', wp: 2)!.label, 'claude:claude-opus-5-5');
    expect(resolver.configFor('implement', wp: 2).providerId, 'backup');

    resolver.setOverride(const RouteSpec(role: 'implement', providerId: 'backup', model: 'gpt-4'));
    expect(resolver.routeFor('implement', wp: 3)!.label, 'backup:gpt-4');
    expect(resolver.routeFor('implement', wp: 2)!.label, 'backup:gpt-5');
    expect(resolver.wpOverrideLabels, {'implement#2': 'backup:gpt-5'});

    final restored = RunStageResolver.wpOverridesFromLabels({
      'implement#2': 'backup:gpt-5',
      'broken': 'backup:gpt-5',
      'implement#x': 'backup:gpt-5',
    });
    expect(restored.keys, ['implement#2']);
    expect(restored['implement#2']!.role, 'implement');

    final seeded = RunStageResolver(bundle.run.routing, bundle.machine)
      ..seedLabels(run: {'review': 'backup:gpt-4'}, wp: {'implement#1': 'backup:gpt-5'});
    expect(seeded.routeFor('review')!.label, 'backup:gpt-4');
    expect(seeded.routeFor('implement', wp: 1)!.label, 'backup:gpt-5');
  });

  test('a failing review-mapper call escalates call_failure instead of failing directly', () async {
    fx.write('workspaces/eng/runs/engine.run.yaml', _runReview);
    final root = tmp.resolveSymbolicLinksSync();
    fx
      ..write('ws/pkg/pubspec.yaml', 'name: pkg\n')
      ..write('ws/pkg/lib/pkg.dart', '/// The answer.\nint answer = 42;\n');
    final bundle = await fx.load();
    final provider = FakeProvider('claude', [BadRequestException('invalid request')]);
    final services = ServiceRegistry()..register<WpExecutor>(WpExecutor(projectRootOf: (p) => '$root/ws/$p'));
    final engine = _engine(bundle, const [], provider: provider, services: services);
    final folder = await engine.prepare(fx.home);
    folder.writeArtifacts({
      'touchedProjects': ['pkg'],
    });
    final running = engine.execute(folder);

    final escalation = await _answerNext(folder, EscalationClass.callFailure, 'abort');
    expect(escalation.step, 'review');
    expect(escalation.recommendation, 'abort');
    expect(await running, RunStatus.failed);

    final result = folder.readState()!.stepResults.single;
    expect(result.status, 'failed');
    expect(result.note, contains('review mapper for pkg failed'));
    expect(provider.requests, hasLength(1));
    final failedEvent = folder.readEvents().firstWhere(
      (e) => e.type == RunEventType.callFinished && e.data['ok'] == false,
    );
    expect(failedEvent.data['file'], endsWith('_review_review_FAILED.json'));
    expect(File('${folder.path}/${failedEvent.data['file']}').existsSync(), isTrue);
  });

  test('secrets and auth header values never reach the run folder', () async {
    final bundle = await fx.load();
    final provider = FakeProvider('claude', [
      {'summary': 'ok'},
    ]);
    final investigate = _FnStep('investigate', (ctx) async {
      ctx.emit(RunEventType.info, {
        'message': 'the key is $_secret',
        'header': 'Authorization: Bearer abcdefghijkl',
        'raw': 'x-api-key: zz-top-secret-9',
        'authorization': 'whatever-1234',
      });
      await ctx.stageRunner('investigate').execute(stage: 'investigate', part: _Part(), input: 'use $_secret please');
      return const StepOutcome.succeeded();
    });
    final engine = _engine(bundle, [investigate, _okStep('triage')], provider: provider);
    final folder = await engine.prepare(fx.home);
    expect(await engine.execute(folder), RunStatus.succeeded);

    final everything = StringBuffer();
    for (final entity in Directory(folder.path).listSync(recursive: true)) {
      if (entity is File) everything.writeln(entity.readAsStringSync());
    }
    final text = everything.toString();
    expect(text, isNot(contains(_secret)));
    expect(text, isNot(contains('abcdefghijkl')));
    expect(text, isNot(contains('zz-top-secret-9')));
    expect(text, isNot(contains('whatever-1234')));
    expect(text, contains(Redactor.mask));
    expect(provider.requests.single.input, contains(_secret));
  });

  test('redactor masks env secrets and header values', () {
    final redactor = Redactor(['abcdefgh', 'short']);
    expect(redactor.secretCount, 1);
    expect(
      redactor.redact('x abcdefgh Bearer qwe.rty x-goog-api-key: k123'),
      'x [REDACTED] Bearer [REDACTED] x-goog-api-key: [REDACTED]',
    );
  });

  group('StopRuleTracker', () {
    test('no progress stops after noProgressRounds', () {
      final tracker = StopRuleTracker(const StopRules(noProgressRounds: 2));
      expect(tracker.recordFixRound({'a', 'b'}), StopDecision.proceed);
      expect(tracker.recordFixRound({'a', 'c'}), StopDecision.proceed);
      expect(tracker.recordFixRound({'a', 'd'}), StopDecision.stopNoProgress);
    });

    test('same error twice and progress', () {
      final same = StopRuleTracker(const StopRules());
      expect(same.recordFixRound({'a'}), StopDecision.proceed);
      expect(same.recordFixRound({'a'}), StopDecision.stopSameErrorTwice);

      final progress = StopRuleTracker(const StopRules());
      expect(progress.recordFixRound({'a', 'b'}), StopDecision.proceed);
      expect(progress.recordFixRound({'a'}), StopDecision.proceed);
      expect(progress.recordFixRound(<String>{}), StopDecision.proceed);
    });

    test('env escalation only once per signature', () {
      final tracker = StopRuleTracker(const StopRules());
      expect(tracker.shouldEscalateEnv('sdk'), isTrue);
      expect(tracker.shouldEscalateEnv('sdk'), isFalse);
      expect(tracker.shouldEscalateEnv('net'), isTrue);
    });
  });

  test('CostTracker trips and raises the fuse', () {
    final cost = CostTracker(estimateUsd: 1, multiplier: 3);
    cost.add(2);
    expect(cost.isFuseTripped, isFalse);
    cost.add(1.5);
    expect(cost.isFuseTripped, isTrue);
    expect(cost.raiseFuse(), 4);
    expect(cost.isFuseTripped, isFalse);
    final unknown = CostTracker(estimateUsd: 0, multiplier: 3)..add(100);
    expect(unknown.isFuseTripped, isFalse);
  });

  test('CostTracker with a USD cap trips on the cap and raises in multiples of it', () {
    final cost = CostTracker.forFuse(const CostFuse.usd(5), estimateUsd: 100);
    expect(cost.isUsdCap, isTrue);
    expect(cost.fuseLimitUsd, 5);
    cost.add(4);
    expect(cost.isFuseTripped, isFalse);
    cost.add(2);
    expect(cost.isFuseTripped, isTrue);
    expect(cost.raiseFuse(), 2);
    expect(cost.fuseLimitUsd, 10);
    expect(cost.isFuseTripped, isFalse);
    final noEstimate = CostTracker.forFuse(const CostFuse.usd(1), estimateUsd: 0)..add(2);
    expect(noEstimate.isFuseTripped, isTrue);
    final multiple = CostTracker.forFuse(const CostFuse.multiple(10), estimateUsd: 1);
    expect(multiple.fuseLimitUsd, 10);
    expect(multiple.isUsdCap, isFalse);
  });
}
