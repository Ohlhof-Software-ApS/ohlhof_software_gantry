import 'dart:io';

import 'package:ohlhof_software_ai_core/call.dart';
import 'package:ohlhof_software_ai_core/routing.dart';
import 'package:ohlhof_software_ai_core/schema.dart';
import 'package:ohlhof_software_ai_core/usage.dart';
import 'package:ohlhof_software_gantry/gantry.dart';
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
prices:
  claude-opus-5-5: {in: 4, out: 20}
''';

const _workspace = '''
gantry: 0
workspace: hello
projects:
  - name: hello_pkg
    repo: /tmp/gantry-report-test.git
    stack: dart
    scopes:
      write: [lib, test]
manualFiles: [pubspec.yaml]
''';

const _run = '''
gantry: 0
run: report test
intent: Exercise the report.
workspace: hello
plan: ../plans/hello.plan.json
routing:
  default: "claude:claude-opus-5-5"
decisions:
  - id: d1
    text: Auth uses bearer tokens only
  - id: d2
    text: Keep the old response field
steps:
  - implement: {}
  - review: {}
  - report
''';

const _plan = '''
{
  "gantry": 0,
  "name": "Hello",
  "decisions": [{"id": "p1", "text": "Plan level decision"}],
  "workPackages": [
    {"index": 1, "title": "Auth", "files": ["hello_pkg/lib/src/auth.dart"], "covers": ["d1", "p1"]}
  ]
}
''';

class _Part implements StructuredCallPart {
  const _Part();

  @override
  String get systemInstructions => 'sys';

  @override
  List<JsonProperty> get properties => const <JsonProperty>[];

  @override
  String get outputName => 'out';

  @override
  String get outputDescription => 'out';
}

void _write(String root, String rel, String content) {
  final f = File('$root/$rel');
  f.parent.createSync(recursive: true);
  f.writeAsStringSync(content);
}

Future<StepContext> _context(String root) async {
  _write(root, 'config/machine/machine.yaml', _machine('$root/home'));
  _write(root, 'config/workspaces/hello/workspace.yaml', _workspace);
  _write(root, 'config/workspaces/hello/runs/report.run.yaml', _run);
  _write(root, 'config/workspaces/hello/plans/hello.plan.json', _plan);
  final bundle = await ConfigBundle.load(
    configRoot: '$root/config',
    runFile: '$root/config/workspaces/hello/runs/report.run.yaml',
    environment: const {},
  );
  final folder = await RunFolder.create(home: '$root/home', workspace: 'hello', run: 'report test');
  return StepContext(
    bundle: bundle,
    folder: folder,
    state: RunState.fresh(runId: folder.runId),
    blackboard: <String, Object?>{},
    services: ServiceRegistry(),
    cancel: CancelToken(),
    stopRules: StopRuleTracker(bundle.run.stopRules),
    cost: CostTracker(estimateUsd: 1, multiplier: 10),
    escalations: EscalationStore(folder),
    notifier: const NoOpRunNotifier(),
    clock: RunClock(0),
    runnerFactory: (role, step) => throw StateError('no AI calls in report tests'),
  );
}

String _section(String report, String heading) {
  final start = report.indexOf(heading);
  expect(start, isNot(-1), reason: 'missing $heading');
  final next = report.indexOf('\n## ', start + heading.length);
  return next < 0 ? report.substring(start) : report.substring(start, next);
}

String _row(String section, String id) => section.split('\n').firstWhere((l) => l.startsWith('| $id |'));

EventCallLogSink _sink(StepContext ctx, String role, String step) => EventCallLogSink(
  folder: ctx.folder,
  cost: ctx.cost,
  priceTable: ctx.bundle.machine.priceTable,
  step: step,
  role: role,
);

void _finish(
  EventCallLogSink sink, {
  required String stage,
  required String provider,
  required String model,
  required int inputTokens,
  Map<String, Object?> tags = const {},
}) {
  sink.onFinished(
    CallRecord(
      stage: stage,
      config: StageConfig(providerId: provider, model: model),
      request: StructuredRequest(part: const _Part(), input: 'in', model: model),
      result: StructuredResult(
        json: const <String, dynamic>{},
        usage: CallUsage(provider: provider, model: model, inputTokens: inputTokens, outputTokens: 10, durationMs: 1),
        rawResponse: '{}',
        providerId: provider,
      ),
      attempts: 1,
      tags: tags,
    ),
  );
}

void main() {
  late Directory tmp;
  late String root;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_report_');
    root = tmp.resolveSymbolicLinksSync();
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  test('report shows decisions, assumptions, failed calls, lessons only and needs_changes', () async {
    final ctx = await _context(root);
    final t = DateTime.now().toUtc();

    final e1 = ctx.escalations.write(
      const Escalation(escalationClass: EscalationClass.contractChange, question: 'May the response field change?'),
    );
    ctx.escalations.writeAnswer(
      EscalationAnswer(escalationId: e1.id, optionId: 'no', text: 'keep it as is', at: DateTime.now()),
    );
    ctx.state.recordAnswerDecision(
      escalationClass: e1.escalationClass,
      escalationId: e1.id,
      question: e1.question,
      optionId: 'no',
      text: 'keep it as is',
    );
    final e2 = ctx.escalations.write(
      const Escalation(escalationClass: EscalationClass.reviewRed, question: 'The review is NOT PASSED. Fix, accept or stop?'),
    );
    ctx.escalations.writeAnswer(EscalationAnswer(escalationId: e2.id, optionId: 'stop', at: DateTime.now()));
    final e3 = ctx.escalations.write(
      const Escalation(
        escalationClass: EscalationClass.unmeasuredExternalBehaviour,
        question: 'Does the provider report usage on failure?',
      ),
    );
    ctx.escalations.writeAnswer(EscalationAnswer(escalationId: e3.id, optionId: 'proceed', at: DateTime.now()));

    ctx.state
      ..putStepResult(StepResult(index: 0, type: 'implement', status: 'succeeded', startedAt: t, finishedAt: t, note: '1 WP'))
      ..putStepResult(StepResult(index: 1, type: 'review', status: 'red', startedAt: t, finishedAt: t, note: 'NOT PASSED'))
      ..putStepResult(StepResult(index: 2, type: 'report', status: 'running', startedAt: t));

    ctx.blackboard
      ..[ReviewStep.needsChangesKey] = true
      ..['finalGatesRed'] = false
      ..['dossier'] = {
        'summary': 'dossier summary',
        'assumptions': [
          {'behaviour': 'Provider truncation shape', 'coveredBy': 'design', 'reason': 'the parser tolerates both'},
        ],
        'unmeasured': [
          {'behaviour': 'Usage on failure', 'dependsOnAnswer': true, 'coveredBy': 'none', 'proceeded': true},
          {'behaviour': 'Still open behaviour', 'dependsOnAnswer': true, 'coveredBy': 'none'},
        ],
      }
      ..['findings'] = [
        {'source': 'investigate', 'severity': 'major', 'text': 'assumed: Provider truncation shape is unknown'},
        {'source': 'review', 'severity': 'major', 'text': 'real review finding'},
      ]
      ..['knowledgeProposals'] = [
        {'source': 'review', 'kind': 'lesson', 'text': 'Lesson A'},
        {'source': 'hello_pkg/lib/src/auth.dart:12', 'kind': 'fact', 'text': 'Code fact X'},
        {'source': 'GANTRY.md section 7', 'kind': 'fact', 'text': 'Doc fact Y'},
        {
          'source': 'investigate',
          'kind': 'candidate',
          'text': 'Code fact Z does not read stop_reason (source: other_pkg/lib/src/provider.dart:70-79)',
        },
        {'source': 'investigate', 'kind': 'candidate', 'text': 'Code fact W found by grep round 5'},
      ];

    ctx.folder.writeJson('review.json', {
      'passed': false,
      'coverage': [
        {'decisionId': 'd1', 'status': 'covered', 'evidence': ['hello_pkg/lib/src/auth.dart:3'], 'note': ''},
        {'decisionId': 'd2', 'status': 'uncovered', 'evidence': <Object?>[], 'note': 'nothing keeps the field'},
      ],
      'fixes': [
        {'round': 1, 'wp': 201, 'title': 'keep field', 'red': false, 'covers': ['d2']},
      ],
    });

    ctx.folder.append(RunEventType.callFinished, {
      'role': 'implement',
      'ok': true,
      'model': 'claude-opus-5-5',
      'inputTokens': 1000,
      'outputTokens': 100,
      'costUsd': 0.01,
    }, step: 'implement');
    final failed = ctx.folder.append(RunEventType.callFinished, {
      'role': 'implement',
      'ok': false,
      'model': 'claude-opus-5-5',
      'attempts': 3,
      'errorClass': 'AiApiException',
      'detailsCode': 'OUTPUT_TRUNCATED',
      'file': 'calls/0002_implement_implement_FAILED.json',
    }, step: 'implement');
    expect(failed.seq, 2);

    final report = await ReportBuilder.build(ctx);

    // Outcome: needs_changes, the review_red answer and the merge line.
    final outcome = _section(report, '## 2. Outcome');
    expect(outcome, contains('- Status: needs_changes'));
    expect(outcome, contains('`${e2.id}`: answered stop'));
    expect(outcome, contains('Merge: not merged - the run needs changes'));
    expect(report.indexOf('## 2a. Decisions'), greaterThan(report.indexOf('## 2. Outcome')));
    expect(report.indexOf('## 2a. Decisions'), lessThan(report.indexOf('## 3. Per-step summary')));

    // Decisions table.
    final decisions = _section(report, '## 2a. Decisions');
    final d1 = _row(decisions, 'd1');
    expect(d1, contains('run.yaml'));
    expect(d1, contains('WP 1'));
    expect(d1, contains('covered'));
    expect(d1, contains('hello_pkg/lib/src/auth.dart:3'));
    final d2 = _row(decisions, 'd2');
    expect(d2, contains('UNCOVERED'));
    expect(d2, contains('WP 201 (review fix)'));
    final p1 = _row(decisions, 'p1');
    expect(p1, contains('| plan |'));
    expect(p1, contains('not checked'));
    final a1 = _row(decisions, 'a1');
    expect(a1, contains('answer ${e1.id}'));

    // Assumptions and findings.
    final assumptions = _section(report, '## 6a. Assumptions');
    expect(assumptions, contains('Provider truncation shape — covered by design: the parser tolerates both'));
    expect(assumptions, contains('Usage on failure — proceeded by a human'));
    expect(assumptions, isNot(contains('Still open behaviour')));
    expect(assumptions, contains('`${e3.id}`'));
    final findings = _section(report, '## 6. Findings');
    expect(findings, isNot(contains('Provider truncation shape')));
    expect(findings, contains('real review finding'));

    // Failed-call rows.
    final cost = _section(report, '## 9. Cost and duration');
    expect(cost, contains('- AI calls: 1'));
    expect(cost, contains('1 failed'));
    expect(cost, contains('1 without reported usage, cost unknown'));
    expect(cost, isNot(contains('no usage known, counted as \$0')));
    expect(
      cost,
      contains('| implement | claude-opus-5-5 | false | 3 | OUTPUT_TRUNCATED | calls/0002_implement_implement_FAILED.json |'),
    );

    // Section 10: lessons and non-code facts only.
    final knowledge = _section(report, '## 10. Proposed knowledge updates');
    expect(knowledge, contains('Lesson A'));
    expect(knowledge, contains('Doc fact Y'));
    expect(knowledge, isNot(contains('Code fact X')));
    expect(knowledge, isNot(contains('Code fact Z')));
    expect(knowledge, isNot(contains('Code fact W')));
    expect(knowledge, contains('3 code fact(s)'));
  });

  test('section 9 prices a failed call that reports usage', () async {
    final ctx = await _context(root);
    ctx.folder.append(RunEventType.callFinished, {
      'role': 'implement',
      'ok': false,
      'model': 'claude-opus-5-5',
      'attempts': 1,
      'errorClass': 'ResponseParseException',
      'detailsCode': 'OUTPUT_TRUNCATED',
      'finishReason': 'length',
      'inputTokens': 2000,
      'outputTokens': 65000,
      'thoughtsTokens': 0,
      'costUsd': 1.308,
      'file': 'calls/0001_implement_implement_FAILED.json',
    }, step: 'implement');

    final report = await ReportBuilder.build(ctx);
    final cost = _section(report, '## 9. Cost and duration');
    final row = cost.split('\n').firstWhere((l) => l.startsWith('| implement | claude-opus-5-5 | 0'));
    expect(row, contains('(+1 failed)'));
    expect(row, contains('| 2000 |'));
    expect(row, contains('| 65000 |'));
    expect(row, contains('\$1.3080'));
    expect(cost, contains('1 failed (1 with reported usage, priced)'));
    expect(cost, contains('Failed calls whose usage the provider reported are priced'));
    expect(cost, isNot(contains('no usage known, counted as \$0')));
    expect(cost, contains('| implement | claude-opus-5-5 | false | 1 | OUTPUT_TRUNCATED |'));
  });

  test('models per WP: a failed primary and a finished fallback attempt show two rows in order', () async {
    final ctx = await _context(root);
    ctx.blackboard['wpResults'] = [
      {
        'index': 1,
        'title': 'Auth',
        'red': false,
        'attempts': 2,
        'attemptLog': [
          {'route': 'lyceum:cheap-model', 'outcome': 'failed', 'cause': 'verification_spiral', 'inputTokens': 12000},
          {'route': 'lyceum:moonshotai/kimi-k3', 'outcome': 'green', 'cause': '', 'inputTokens': 15000},
        ],
        'finishedRoute': 'lyceum:moonshotai/kimi-k3',
      },
    ];

    final report = await ReportBuilder.build(ctx);
    expect(report, contains('## Models per WP'));
    final models = _section(report, '## Models per WP');
    expect(models, contains('finished on `lyceum:moonshotai/kimi-k3`'));
    final row1 = _row(models, '1');
    expect(row1, contains('lyceum:cheap-model'));
    expect(row1, contains('failed'));
    expect(row1, contains('verification_spiral'));
    expect(row1, contains('12000'));
    final row2 = _row(models, '2');
    expect(row2, contains('lyceum:moonshotai/kimi-k3'));
    expect(row2, contains('green'));
    expect(row2, contains('15000'));
    expect(models.indexOf(row1), lessThan(models.indexOf(row2)));
    expect(report.indexOf('## Models per WP'), lessThan(report.indexOf('## 9. Cost and duration')));
    expect(models, isNot(contains('Fallback calls outside WPs')));
  });

  test('fallback calls outside WPs are classified from the real call log sink events', () async {
    final ctx = await _context(root);
    final review = _sink(ctx, 'review', 'review');
    final implement = _sink(ctx, 'implement', 'implement');

    // Non-WP review call on a fallback route: listed.
    _finish(review, stage: 'review', provider: 'claude', model: 'claude-opus', inputTokens: 9000, tags: {kFallbackTag: true});
    // Non-WP review call on its primary route: not listed.
    _finish(review, stage: 'review', provider: 'claude', model: 'plain-route', inputTokens: 100);
    // Derive details call carries a wp tag but is no WP call: listed.
    _finish(
      implement,
      stage: 'derive_details',
      provider: 'lyceum',
      model: 'derive-route',
      inputTokens: 700,
      tags: {'mode': 'derive', 'phase': 'details', 'wp': 2, kFallbackTag: true},
    );
    // WP implement attempt on a chain route: never listed.
    _finish(
      implement,
      stage: 'implement',
      provider: 'lyceum',
      model: 'wp-route',
      inputTokens: 500,
      tags: {'wp': 1, 'attempt': 2, kFallbackTag: true},
    );
    // Failed WP implement attempt on a chain route: never listed.
    implement.onFailed(
      'implement',
      const StageConfig(providerId: 'lyceum', model: 'wp-failed'),
      StateError('boom'),
      1,
      {'wp': 1, 'attempt': 1, kFallbackTag: true},
    );

    final finished = [
      for (final e in ctx.folder.readEvents())
        if (e.type == RunEventType.callFinished) e.data,
    ];
    final wpCall = finished.firstWhere((d) => d['route'] == 'lyceum:wp-route');
    expect(wpCall['wp'], 1);
    expect(wpCall['stage'], 'implement');
    final wpFailed = finished.firstWhere((d) => d['route'] == 'lyceum:wp-failed');
    expect(wpFailed['wp'], 1);
    expect(wpFailed['ok'], false);
    final derive = finished.firstWhere((d) => d['route'] == 'lyceum:derive-route');
    expect(derive.containsKey('wp'), isFalse);
    expect(derive['stage'], 'derive_details');

    final report = await ReportBuilder.build(ctx);
    final heading = report.indexOf('### Fallback calls outside WPs');
    expect(heading, isNot(-1));
    expect(heading, greaterThan(report.indexOf('## Models per WP')));
    final list = _section(report, '## Models per WP');
    expect(list, contains('review: `claude:claude-opus` ok, 9000 input tokens'));
    expect(list, contains('derive_details: `lyceum:derive-route` ok, 700 input tokens'));
    expect(list, isNot(contains('lyceum:wp-route')));
    expect(list, isNot(contains('lyceum:wp-failed')));
    expect(list, isNot(contains('claude:plain-route')));
  });

  test('a run without fallbacks and without attempt lists shows no models section', () async {
    final ctx = await _context(root);
    ctx.blackboard['wpResults'] = [
      {'index': 1, 'title': 'Auth', 'red': false, 'attempts': 1},
    ];
    ctx.folder.append(RunEventType.callFinished, {
      'role': 'implement',
      'ok': true,
      'model': 'claude-opus-5-5',
      'route': 'claude:claude-opus-5-5',
      'fallback': false,
      'inputTokens': 1000,
    }, step: 'implement');
    final report = await ReportBuilder.build(ctx);
    expect(report, isNot(contains('Fallback calls outside WPs')));
    expect(report, isNot(contains('## Models per WP')));
  });

  test('section 10 drops non-lesson code facts and keeps a plain lesson', () async {
    final ctx = await _context(root);
    ctx.blackboard['knowledgeProposals'] = [
      {'source': 'investigate', 'kind': 'candidate', 'text': 'hello_pkg sends bearer tokens on every call'},
      {'source': 'investigate', 'kind': 'fact', 'text': 'The parser lives in main.dart:12'},
      {'source': 'review', 'kind': 'lesson', 'text': 'Keep doc comments free of html-like text'},
    ];
    expect(
      ReportBuilder.isCodeFact('investigate\nhello_pkg sends bearer tokens on every call', projects: const ['hello_pkg']),
      isTrue,
    );
    expect(ReportBuilder.isCodeFact('investigate\nThe parser lives in main.dart:12'), isTrue);
    final report = await ReportBuilder.build(ctx);
    final knowledge = _section(report, '## 10. Proposed knowledge updates');
    expect(knowledge, contains('Keep doc comments free of html-like text'));
    expect(knowledge, isNot(contains('hello_pkg sends bearer tokens')));
    expect(knowledge, isNot(contains('main.dart:12')));
    expect(knowledge, contains('2 code fact(s)'));
  });

  test('code facts are recognized, lessons and doc facts are not', () {
    const projects = ['hello_pkg', 'ohlhof_software_ai_core'];
    expect(
      ReportBuilder.isCodeFact(
        'investigate\nClaude execute() does not read stop_reason '
        '(source: ohlhof_software_ai_core/lib/src/providers/claude_provider.dart:70-79)',
        projects: projects,
      ),
      isTrue,
    );
    expect(ReportBuilder.isCodeFact('found via grep round 5', projects: projects), isTrue);
    expect(ReportBuilder.isCodeFact('listed in the Surface Map', projects: projects), isTrue);
    expect(ReportBuilder.isCodeFact('see knowledge § 7', projects: projects), isTrue);
    expect(ReportBuilder.isCodeFact('covered by test/foo_test.dart', projects: projects), isTrue);
    expect(ReportBuilder.isCodeFact('main.dart:12 calls it', projects: projects), isTrue);
    expect(ReportBuilder.isCodeFact('hello_pkg sends bearer tokens', projects: projects), isTrue);
    expect(ReportBuilder.isCodeFact('GANTRY.md section 7: escalations pause the run', projects: projects), isFalse);
    expect(ReportBuilder.isCodeFact('Lyceum caps output at about 65k tokens', projects: projects), isFalse);
    expect(ReportBuilder.isCodeFact('', projects: projects), isFalse);
  });

  test('manual tasks dedupe: duplicates merged with combined WP lists, distinct targets kept', () {
    final tasks = ManualTasks.dedupe([
      ManualTask(kind: 'env', target: 'FOO_KEY', text: 'Set FOO_KEY in the environment', sources: [1]),
      ManualTask(kind: 'env', target: 'foo_key', text: 'set foo_key in the environment!', sources: [2]),
      ManualTask(kind: 'server', target: 'api server', text: 'Restart the API server after deploy', sources: [3]),
      ManualTask(kind: 'other', target: 'API server', text: 'Restart API server after the deploy completes', sources: [4]),
      ManualTask(kind: 'server', target: 'other server', text: 'Restart the API server after deploy', sources: [5]),
      ManualTask(kind: 'asset', target: 'api server', text: 'Rotate TLS certificates yearly', sources: [6]),
      ManualTask(kind: 'other', text: 'Run dart pub get', sources: [1]),
      ManualTask(kind: 'other', text: 'run dart pub get.', sources: [2]),
      ManualTask(kind: 'other', text: 'Set env A for the build', sources: [7]),
      ManualTask(kind: 'other', text: 'Set env B for the build', sources: [8]),
    ]);
    final lines = [for (final t in tasks) t.toLine()];
    expect(lines, [
      '- [env] FOO_KEY: Set FOO_KEY in the environment (WP 1, 2)',
      '- [server] api server: Restart API server after the deploy completes (WP 3, 4)',
      '- [server] other server: Restart the API server after deploy (WP 5)',
      '- [asset] api server: Rotate TLS certificates yearly (WP 6)',
      '- [other] Run dart pub get (WP 1, 2)',
      '- [other] Set env A for the build (WP 7)',
      '- [other] Set env B for the build (WP 8)',
    ]);
    expect(ManualTask.normalizeText('Step 1: Run `dart pub get`!'), 'step run dart pub get');
    expect(ManualTask.tokenOverlap('Restart the API server', 'restart api server now'), 1.0);
  });

  test('section 8 lists a task with the same target and normalized-equal text once', () async {
    final ctx = await _context(root);
    ctx.blackboard[ManualTasks.blackboardKey] = [
      ManualTask(kind: 'env', target: 'DEEPSEEK_KEY', text: 'Set DEEPSEEK_KEY in ~/.zshrc.', sources: [3]).toJson(),
      ManualTask(kind: 'other', target: 'deepseek_key', text: 'set deepseek_key in zshrc', sources: [5]).toJson(),
    ];
    final report = await ReportBuilder.build(ctx);
    final section = _section(report, '## 8. Parked manual tasks');
    final lines = section.split('\n').where((l) => l.startsWith('- [')).toList();
    expect(lines, hasLength(1));
    expect(lines.single, contains('DEEPSEEK_KEY'));
    expect(lines.single, contains('(WP 3, 5)'));
  });

  test('section 8 lists duplicate manual tasks once', () async {
    final ctx = await _context(root);
    ctx.blackboard[ManualTasks.blackboardKey] = [
      ManualTask(kind: 'env', target: 'API_KEY', text: 'Export API_KEY', sources: [1]).toJson(),
      ManualTask(kind: 'env', target: 'api_key', text: 'Export API_KEY in ~/.zshrc', sources: [2]).toJson(),
      ManualTask(kind: 'asset', target: 'hello_pkg/assets/logo.png', text: 'Add the logo', sources: [1]).toJson(),
    ];
    final report = await ReportBuilder.build(ctx);
    final section = _section(report, '## 8. Parked manual tasks');
    final lines = section.split('\n').where((l) => l.startsWith('- [')).toList();
    expect(lines, hasLength(2));
    expect(lines.first, contains('API_KEY'));
    expect(lines.first, contains('(WP 1, 2)'));
    expect(lines.last, contains('hello_pkg/assets/logo.png'));
  });

  test('provisional status matches the engine on skipped steps and needs_changes', () async {
    final ctx = await _context(root);
    final t = DateTime.now().toUtc();
    ctx.state
      ..putStepResult(StepResult(index: 0, type: 'implement', status: 'succeeded', startedAt: t, finishedAt: t))
      ..putStepResult(StepResult(index: 1, type: 'review', status: 'skipped', startedAt: t, finishedAt: t, note: 'nothing'))
      ..putStepResult(StepResult(index: 2, type: 'report', status: 'running', startedAt: t));
    expect(ReportBuilder.provisionalStatus(ctx), 'succeeded');

    ctx.state.putStepResult(const StepResult(index: 1, type: 'review', status: 'skipped', note: 'run aborted'));
    expect(ReportBuilder.provisionalStatus(ctx), 'failed');

    ctx.state.putStepResult(StepResult(index: 1, type: 'review', status: 'red', startedAt: t, finishedAt: t));
    expect(ReportBuilder.provisionalStatus(ctx), 'failed');
    ctx.blackboard[ReviewStep.needsChangesKey] = true;
    expect(ReportBuilder.provisionalStatus(ctx), 'needs_changes');
    ctx.blackboard['finalGatesRed'] = true;
    expect(ReportBuilder.provisionalStatus(ctx), 'failed');
  });

  test('workspace citation detection and the status line', () {
    expect(ReportBuilder.looksLikeWorkspacePath('hello_pkg/lib/src/auth.dart:12'), isTrue);
    expect(ReportBuilder.looksLikeWorkspacePath('see a/b.dart:3, c'), isTrue);
    expect(ReportBuilder.looksLikeWorkspacePath('GANTRY.md section 7'), isFalse);
    expect(ReportBuilder.looksLikeWorkspacePath('ohlhof_software_gantry/GANTRY.md'), isFalse);

    final waiting = RunState.fresh(runId: 'r1')
      ..status = RunStatus.waitingHuman
      ..waitingEscalationId = 'r1.e2';
    final line = formatStatusLine('r1', waiting, escalationClass: 'call_failure');
    expect(line, startsWith('r1  waiting_human'));
    expect(line, contains('waiting: r1.e2 (call_failure)'));

    final needs = RunState.fresh(runId: 'r2')..status = RunStatus.needsChanges;
    final needsLine = formatStatusLine('r2', needs);
    expect(needsLine, contains('needs_changes'));
    expect(needsLine, contains('review findings left open'));
    expect(needsLine, isNot(contains('waiting:')));
  });
}
