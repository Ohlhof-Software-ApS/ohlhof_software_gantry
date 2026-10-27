@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_kernel/gantry_platform_kernel.dart';
import 'package:gantry_steps/gantry_steps.dart';
import 'package:gantry_steps/src/steps/implement/rescue.dart';
import 'package:ohlhof_software_ai_core/failures.dart';
import 'package:test/test.dart';

import 'support/fake_provider.dart';

const _src = 'hello_pkg/lib/src/greeting.dart';
const _test = 'hello_pkg/test/greeting_test.dart';
const _route = 'claude:claude-opus-5-5';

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

final String _spiral = 'let me reconsider the stream sink error semantics... ok\n' * 60;

final String _raw = 'START-MARKER\n${_spiral}END-MARKER';

ResponseParseException _truncated() => ResponseParseException(
  'output truncated at max_tokens with empty content',
  retryable: false,
  detailsCode: 'OUTPUT_TRUNCATED',
  finishReason: 'length',
  rawResponse: _raw,
);

Map<String, Object?> _diagnosis() => {'cause': 'too_large', 'stickingPoint': 'S' * 5000};

Map<String, Object?> _implemented() => {
  'files': [
    {'fileName': _src, 'code': "/// Greets.\nString greeting(String n) => 'Hi ' + n;\n"},
    {'fileName': _test, 'code': 'void main() {}\n'},
  ],
  'manualTasks': <Object?>[],
  'newDependencies': <Object?>[],
  'decisionNotes': <Object?>[],
  'deleteFiles': <Object?>[],
  'summary': 'wrote both files',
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
}

String _block(String input) {
  final label = handoverLabel(_route);
  final i = input.indexOf(label);
  expect(i, isNot(-1), reason: 'no handover block in the input');
  return input.substring(i);
}

void main() {
  late Directory tmp;
  late String root;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_rescue_');
    root = tmp.resolveSymbolicLinksSync();
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  test('the handover block is capped and keeps the start or, from a tail, the end', () {
    final body = 'BEGIN${'x' * 5000}FINISH';
    final head = buildHandoverBlock('p:m', body);
    expect(head, startsWith('Previous attempt (p:m) got stuck on:\n'));
    expect(head.length, kHandoverMaxChars);
    expect(head, contains('BEGIN'));
    expect(head, isNot(contains('FINISH')));
    final tail = buildHandoverBlock('p:m', body, fromTail: true);
    expect(tail.length, kHandoverMaxChars);
    expect(tail, endsWith('FINISH'));
    expect(tail, isNot(contains('BEGIN')));
    expect(buildHandoverBlock('p:m', 'short'), 'Previous attempt (p:m) got stuck on:\nshort');
  });

  test('a diagnosis parses cause and sticking point; an unknown cause becomes other', () {
    final d = RescueDiagnosis.parse({'cause': 'nonsense', 'stickingPoint': ' loops on X '});
    expect(d.cause, 'other');
    expect(d.stickingPoint, 'loops on X');
    expect(RescueDiagnosis.parse({'cause': 'verification_spiral'}).cause, 'verification_spiral');
    expect(diagnosisHandoverBody(d), 'cause: other\nloops on X');
    expect(const RescuePart().properties.map((p) => p.name), ['cause', 'stickingPoint']);
  });

  test('rescue auto: one diagnosis call, the next attempt gets the capped handover block', () async {
    final fx = _Fx(root);
    final bundle = await fx.load('auto');
    final provider = FakeProvider('claude', [_truncated(), _diagnosis(), _implemented()]);
    final ctx = await fx.context(bundle, provider);
    final result = await fx.executor(ctx).execute(bundle.plan!.workPackages.single, fixAttempts: 1);

    expect(result.red, isFalse, reason: result.stopReason);
    expect(provider.requests, hasLength(3));
    expect(provider.requests.where((r) => r.part is RescuePart), hasLength(1));
    expect(provider.requests[1].part, isA<RescuePart>());
    expect(provider.requests[1].input, contains('FAILED REASONING TAIL'));
    expect(provider.requests[1].input, contains('let me reconsider'));
    expect(provider.requests[0].input, isNot(contains(handoverLabel(_route))));
    final block = _block(provider.requests[2].input);
    expect(block.length, lessThanOrEqualTo(kHandoverMaxChars));
    expect(block, contains('cause: too_large'));
    expect(ctx.escalations.list(), isEmpty);
  });

  test('rescue ask (deprecated) behaves as auto: exactly one diagnosis', () async {
    final fx = _Fx(root);
    final bundle = await fx.load('ask');
    expect(bundle.run.stepsOf<ImplementSpec>().single.rescue, isNot(kRescueOff));
    final provider = FakeProvider('claude', [_truncated(), _diagnosis(), _implemented()]);
    final ctx = await fx.context(bundle, provider);
    final result = await fx.executor(ctx).execute(bundle.plan!.workPackages.single, fixAttempts: 1);

    expect(result.red, isFalse, reason: result.stopReason);
    expect(provider.requests.where((r) => r.part is RescuePart), hasLength(1));
    expect(ctx.escalations.list(), isEmpty);
  });

  test('rescue off: no diagnosis, the handover block carries the end of the failed tail', () async {
    final fx = _Fx(root);
    final bundle = await fx.load('off');
    final provider = FakeProvider('claude', [_truncated(), _implemented()]);
    final ctx = await fx.context(bundle, provider);
    final result = await fx.executor(ctx).execute(bundle.plan!.workPackages.single, fixAttempts: 1);

    expect(result.red, isFalse, reason: result.stopReason);
    expect(provider.requests, hasLength(2));
    expect(provider.requests.where((r) => r.part is RescuePart), isEmpty);
    final block = _block(provider.requests[1].input);
    expect(block.length, lessThanOrEqualTo(kHandoverMaxChars));
    expect(block, contains('END-MARKER'));
    expect(block, isNot(contains('START-MARKER')));
    expect(result.routeAttempts.first.cause, '');
    expect(ctx.escalations.list(), isEmpty);
  });

  test('no split traces: no part commits, no r decisions, no rescued flag in REPORT', () async {
    final fx = _Fx(root);
    final bundle = await fx.load('auto');
    final provider = FakeProvider('claude', [_truncated(), _diagnosis(), _implemented()]);
    final ctx = await fx.context(bundle, provider);
    final result = await fx.executor(ctx).execute(bundle.plan!.workPackages.single, fixAttempts: 1);

    expect(result.red, isFalse, reason: result.stopReason);
    expect(fx.commits, hasLength(1));
    expect(fx.commits.single, contains('WP 1 Greeting function'));
    expect(fx.commits.any((m) => m.contains('WP 1a') || m.contains('WP 1b')), isFalse);
    expect(ctx.state.decisions.any((d) => RegExp(r'^r\d+$').hasMatch(d.id)), isFalse);
    expect(ctx.state.decisions.any((d) => d.source == kRescueDecisionSource), isFalse);

    final md = await ReportBuilder.build(ctx);
    expect(md, isNot(contains('Rescued WPs')));
    expect(md, isNot(contains('[rescued]')));
  });

  test('WpResult JSON lists every attempt in order and the finishing route', () async {
    final fx = _Fx(root);
    final bundle = await fx.load('auto');
    final provider = FakeProvider('claude', [_truncated(), _diagnosis(), _implemented()]);
    final ctx = await fx.context(bundle, provider);
    final result = await fx.executor(ctx).execute(bundle.plan!.workPackages.single, fixAttempts: 1);

    expect(result.red, isFalse, reason: result.stopReason);
    final stored = (ctx.blackboard[WpExecutor.resultsKey] as List).single as Map;
    expect(stored.containsKey('rescued'), isFalse);
    expect(stored.containsKey('rescue'), isFalse);
    final attempts = [for (final a in stored['routeAttempts'] as List) a as Map];
    expect(attempts, hasLength(2));
    expect(attempts[0]['route'], _route);
    expect(attempts[0]['outcome'], 'failed');
    expect(attempts[0]['cause'], 'too_large');
    expect(attempts[0]['inputTokens'], isIn([0, 1000]));
    expect(attempts[1]['route'], _route);
    expect(attempts[1]['outcome'], 'finished');
    expect(attempts[1]['cause'], '');
    expect(attempts[1]['inputTokens'], 1000);
    expect(stored['finishingRoute'], _route);
    expect(stored['attempts'], 2);
  });
}
