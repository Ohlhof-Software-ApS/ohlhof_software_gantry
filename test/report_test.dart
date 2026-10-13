import 'dart:io';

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
    expect(
      cost,
      contains('| implement | claude-opus-5-5 | false | 3 | OUTPUT_TRUNCATED | calls/0002_implement_implement_FAILED.json |'),
    );

    // Section 10: lessons and non-code facts only.
    final knowledge = _section(report, '## 10. Proposed knowledge updates');
    expect(knowledge, contains('Lesson A'));
    expect(knowledge, contains('Doc fact Y'));
    expect(knowledge, isNot(contains('Code fact X')));
    expect(knowledge, contains('1 code fact(s)'));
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
