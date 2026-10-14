@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:ohlhof_software_ai_core/failures.dart';
import 'package:ohlhof_software_gantry/gantry.dart';
import 'package:ohlhof_software_gantry/src/steps/implement/rescue.dart';
import 'package:test/test.dart';

import 'support/fake_provider.dart';

const _src = 'hello_pkg/lib/src/greeting.dart';
const _test = 'hello_pkg/test/greeting_test.dart';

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

String _run(String rescue) => '''
gantry: 0
run: rescue test
intent: Add a greeting function.
workspace: hello
plan: ../plans/hello.plan.json
routing:
  default: "claude:claude-opus-5-5"
steps:
  - implement:
      rescue: $rescue
      fixAttempts: 1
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
      "goal": "Add greeting(name).",
      "files": ["hello_pkg/lib/src/greeting.dart", "hello_pkg/test/greeting_test.dart"]
    }
  ]
}
''';

final String _spiral = 'let me reconsider the stream sink error semantics... ok\n' * 400;

ResponseParseException _truncated() => ResponseParseException(
  'output truncated at max_tokens with empty content',
  retryable: false,
  detailsCode: 'OUTPUT_TRUNCATED',
  finishReason: 'length',
  rawResponse: _spiral,
);

Map<String, Object?> _diagnosis({List<String> scaffold = const [_src], List<String> remainder = const [_test]}) => {
  'cause': 'verification_spiral',
  'discovery': 'The model re-verified stream sink error semantics again and again.',
  'approach': 'Return a plain string from greeting(name); no streams.',
  'scaffold': {'files': scaffold, 'details': 'Write greeting(name).'},
  'remainder': {'files': remainder, 'details': 'Test greeting(name).'},
};

Map<String, Object?> _implemented(String file, String code) => {
  'files': [
    {'fileName': file, 'code': code},
  ],
  'manualTasks': <Object?>[],
  'newDependencies': <Object?>[],
  'decisionNotes': <Object?>[],
  'deleteFiles': <Object?>[],
  'summary': 'wrote $file',
};

class _Fx {
  _Fx(this.root);

  final String root;

  final List<String> commits = [];

  String get home => '$root/home';

  void write(String rel, String content) {
    final f = File('$root/$rel');
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(content);
  }

  Future<ConfigBundle> load(String rescue) {
    write('config/machine/machine.yaml', _machine(home));
    write('config/workspaces/hello/workspace.yaml', _workspace);
    write('config/workspaces/hello/runs/hello.run.yaml', _run(rescue));
    write('config/workspaces/hello/plans/hello.plan.json', _plan);
    write('ws/hello_pkg/pubspec.yaml', 'name: hello_pkg\n');
    write('ws/hello_pkg/lib/hello_pkg.dart', 'library;\n');
    return ConfigBundle.load(
      configRoot: '$root/config',
      runFile: '$root/config/workspaces/hello/runs/hello.run.yaml',
      environment: const {},
    );
  }

  Future<StepContext> context(ConfigBundle bundle, FakeProvider provider) async {
    final folder = await RunFolder.create(home: home, workspace: 'hello', run: 'rescue test');
    final resolver = RunStageResolver(bundle.run.routing, bundle.machine);
    final cost = CostTracker(estimateUsd: 0, multiplier: 3);
    late final StepContext ctx;
    ctx = StepContext(
      bundle: bundle,
      folder: folder,
      state: RunState.fresh(runId: folder.runId),
      blackboard: <String, Object?>{},
      services: ServiceRegistry(),
      cancel: CancelToken(),
      stopRules: StopRuleTracker(bundle.run.stopRules),
      cost: cost,
      escalations: EscalationStore(folder, pollInterval: const Duration(milliseconds: 10)),
      notifier: const NoOpRunNotifier(),
      clock: RunClock(0),
      runnerFactory: (role, step) => CallFailureStageRunner(
        runResolver: resolver,
        role: role,
        providers: {'claude': provider},
        callSink: EventCallLogSink(
          folder: folder,
          cost: cost,
          priceTable: bundle.machine.priceTable,
          step: step ?? '-',
          role: role,
        ),
        escalate: (e) => ctx.escalate(e),
        sleep: (_) async {},
      ),
    );
    ctx.currentStepSpec = bundle.run.stepsOf<ImplementSpec>().single;
    return ctx;
  }

  WpExecutor executor(StepContext ctx) => WpExecutor(
    projectRootOf: (p) => '$root/ws/$p',
    commit: (p, m) async {
      commits.add(m);
      return true;
    },
  )..attach(ctx);

  void answer(StepContext ctx, int n, String option) => EscalationStore(ctx.folder).writeAnswer(
    EscalationAnswer(escalationId: '${ctx.folder.runId}.e$n', optionId: option, at: DateTime.now()),
  );
}

void main() {
  late Directory tmp;
  late String root;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_rescue_');
    root = tmp.resolveSymbolicLinksSync();
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  test('rescue defaults to ask', () {
    expect(const ImplementSpec(0).rescue, 'ask');
    expect(kRescueModes, ['ask', 'auto', 'off']);
  });

  test('a diagnosis partition must cover the owned files exactly', () {
    expect(RescueDiagnosis.parse(_diagnosis()).partitionOf(const [_src, _test])!.scaffold, [_src]);
    expect(RescueDiagnosis.parse(_diagnosis(scaffold: const [_src, _test])).partitionOf(const [_src, _test]), isNull);
    expect(RescueDiagnosis.parse(_diagnosis(remainder: const [])).partitionOf(const [_src, _test]), isNull);
    expect(RescueDiagnosis.parse(_diagnosis(scaffold: const [])).partitionOf(const [_src, _test]), isNull);
  });

  test('rescue auto: diagnosis, constraint decision, scaffold and remainder parts, report flag', () async {
    final fx = _Fx(root);
    final bundle = await fx.load('auto');
    expect(bundle.run.stepsOf<ImplementSpec>().single.rescue, 'auto');
    final provider = FakeProvider('claude', [
      _truncated(),
      _diagnosis(),
      _implemented(_src, "/// Greets.\nString greeting(String n) => 'Hello, \$n!';\n"),
      _implemented(_test, 'void main() {}\n'),
    ]);
    final ctx = await fx.context(bundle, provider);
    final result = await fx.executor(ctx).execute(bundle.plan!.workPackages.single, fixAttempts: 1);

    expect(result.red, isFalse, reason: result.stopReason);
    expect(provider.requests, hasLength(4));
    expect(provider.requests[1].part, isA<RescuePart>());
    expect(provider.requests[1].input, contains('let me reconsider'));
    expect(provider.requests[1].input, contains('FAILED REASONING TAIL'));
    final scaffoldInput = provider.requests[2].input;
    expect(scaffoldInput, contains(kRescuePartInstruction));
    expect(scaffoldInput, contains('(rescue scaffold)'));
    expect(scaffoldInput, contains('[r1] WP 1 approach: Return a plain string'));
    final remainderInput = provider.requests[3].input;
    expect(remainderInput, contains(rescueRemainderLead(1)));
    expect(remainderInput, contains('(rescue remainder)'));
    expect(ctx.escalations.list(), isEmpty);

    expect(result.rescue, isNotNull);
    expect(result.rescue!.cause, 'verification_spiral');
    expect(result.rescue!.fallback, isFalse);
    expect(result.applied.map((a) => a.path), [_src, _test]);
    expect(fx.commits, hasLength(2));
    expect(fx.commits.first, contains('WP 1a'));
    expect(fx.commits.last, contains('WP 1b'));

    final r1 = ctx.state.decisions.singleWhere((d) => d.id == 'r1');
    expect(r1.source, kRescueDecisionSource);
    expect(r1.isConstraint, isTrue);

    final stored = (ctx.blackboard[WpExecutor.resultsKey] as List).single as Map;
    expect(stored['rescued'], isTrue);
    expect((stored['rescue'] as Map)['cause'], 'verification_spiral');

    final failed = Directory(ctx.folder.callsDir)
        .listSync()
        .map((f) => f.uri.pathSegments.last)
        .where((n) => n.endsWith('_FAILED.json'))
        .single;
    final record = ctx.folder.readJson('calls/$failed') as Map;
    expect((record['rawResponseTail'] as String).length, kImplementFailedRawTailChars);

    final md = await ReportBuilder.build(ctx);
    expect(md, contains('[rescued]'));
    expect(md, contains('Rescued WPs: look at them before merging'));
    expect(md, contains('verification_spiral'));
    expect(md, contains('| r1 |'));
  });

  test('rescue ask: call_failure offers and recommends rescue and honours it', () async {
    final fx = _Fx(root);
    final bundle = await fx.load('ask');
    final provider = FakeProvider('claude', [
      _truncated(),
      _diagnosis(),
      _implemented(_src, "/// Greets.\nString greeting(String n) => 'Hi \$n';\n"),
      _implemented(_test, 'void main() {}\n'),
    ]);
    final ctx = await fx.context(bundle, provider);
    fx.answer(ctx, 1, 'rescue');
    final result = await fx.executor(ctx).execute(bundle.plan!.workPackages.single, fixAttempts: 1);

    final escalation = ctx.escalations.list().single;
    expect(escalation.escalationClass, EscalationClass.callFailure);
    expect(escalation.options.map((o) => o.id), contains('rescue'));
    expect(escalation.recommendation, 'rescue');
    expect(result.red, isFalse, reason: result.stopReason);
    expect(result.rescue, isNotNull);
    expect(provider.requests, hasLength(4));
  });

  test('an invalid diagnosis partition falls back to the estimate split', () async {
    final fx = _Fx(root);
    final bundle = await fx.load('auto');
    final provider = FakeProvider('claude', [
      _truncated(),
      _diagnosis(scaffold: const ['hello_pkg/lib/src/other.dart']),
      _implemented(_src, "/// Greets.\nString greeting(String n) => 'Hi \$n';\n"),
      _implemented(_test, 'void main() {}\n'),
    ]);
    final ctx = await fx.context(bundle, provider);
    final result = await fx.executor(ctx).execute(bundle.plan!.workPackages.single, fixAttempts: 1);

    expect(result.red, isFalse, reason: result.stopReason);
    expect(result.rescue!.fallback, isTrue);
    expect(result.rescue!.scaffoldFiles, [_src]);
    expect(result.rescue!.remainderFiles, [_test]);
    expect(
      ctx.folder.readEvents().any((e) => e.type == RunEventType.warning && '${e.data['message']}'.contains('fallback')),
      isTrue,
    );
  });

  test('a second failure inside a rescued part escalates without the rescue option', () async {
    final fx = _Fx(root);
    final bundle = await fx.load('auto');
    final provider = FakeProvider('claude', [_truncated(), _diagnosis(), _truncated()]);
    final ctx = await fx.context(bundle, provider);
    fx.answer(ctx, 1, 'abort');
    final result = await fx.executor(ctx).execute(bundle.plan!.workPackages.single, fixAttempts: 1);

    final escalation = ctx.escalations.list().single;
    expect(escalation.options.map((o) => o.id), isNot(contains('rescue')));
    expect(result.red, isTrue);
    expect(result.stopReason, contains('rescue scaffold WP 1a'));
    expect(provider.requests, hasLength(3));
    expect(result.rescue, isNotNull);
  });

  test('rescue off keeps the plain call_failure escalation', () async {
    final fx = _Fx(root);
    final bundle = await fx.load('off');
    final provider = FakeProvider('claude', [_truncated()]);
    final ctx = await fx.context(bundle, provider);
    fx.answer(ctx, 1, 'abort');
    final result = await fx.executor(ctx).execute(bundle.plan!.workPackages.single, fixAttempts: 1);

    final escalation = ctx.escalations.list().single;
    expect(escalation.options.map((o) => o.id), ['retry', 'reroute', 'reroute_wp', 'abort']);
    expect(result.red, isTrue);
    expect(result.rescue, isNull);
    expect(result.stopReason, contains('implement call failed'));
    expect(provider.requests, hasLength(1));
  });
}
