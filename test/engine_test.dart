import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ohlhof_software_ai_core/call.dart';
import 'package:ohlhof_software_ai_core/schema.dart';
import 'package:ohlhof_software_gantry/gantry.dart';
import 'package:test/test.dart';

import 'support/fake_provider.dart';

const _secret = 'sk-ant-test-SECRET-0042';
const _env = {'GANTRY_TEST_CLAUDE_KEY': _secret};

String _machine(String home) => '''
gantry: 0
name: test-mac
home: "$home"
providers:
  claude:
    kind: anthropic
    keyEnv: GANTRY_TEST_CLAUDE_KEY
toolchains:
  dart: fvm dart
prices:
  claude-opus-5-5: {in: 4, out: 20}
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

class _RecordingNotifier implements RunNotifier {
  final List<String> kinds = [];

  @override
  Future<void> notify(String kind, RunState state, String summary) async => kinds.add(kind);
}

RunEngine _engine(ConfigBundle bundle, List<RunStep> steps, {FakeProvider? provider, RunNotifier? notifier}) {
  return RunEngine(
    bundle: bundle,
    registry: _TestRegistry({for (final s in steps) s.type: s}),
    providers: {'claude': provider ?? FakeProvider('claude', const [])},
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

Future<Escalation> _answerNext(RunFolder folder, String escalationClass, String optionId) async {
  final store = EscalationStore(folder);
  final escalation = await _eventually(() {
    for (final e in store.list()) {
      if (e.escalationClass == escalationClass && store.readAnswer(e.id) == null) return e;
    }
    return null;
  });
  store.writeAnswer(EscalationAnswer(escalationId: escalation.id, optionId: optionId, text: 'test answer', at: DateTime.now()));
  return escalation;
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

    expect(folder.readArtifacts()['dossier'], 'ok');
    expect(File(folder.reportPath).readAsStringSync(), contains('Status: succeeded'));
    expect(notifier.kinds, ['done']);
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
}
