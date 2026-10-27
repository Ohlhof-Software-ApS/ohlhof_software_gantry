import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_kernel/gantry_platform_kernel.dart';
import 'package:gantry_platform_upper/gantry_platform_upper.dart';
import 'package:gantry_steps/gantry_steps.dart';
import 'package:ohlhof_software_ai_core/routing.dart' show StageRunner;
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
''';

String _workspace(String units) => '''
gantry: 0
workspace: units
projects:
  - name: app
    repo: /tmp/gantry-unit-review-test.git
    stack: dart
    scopes:
      write: [lib, test]
$units
manualFiles: [pubspec.yaml]
''';

String _run(String review) => '''
gantry: 0
run: unit review test
intent: Review by units.
workspace: units
routing:
  default: "claude:claude-opus-5-5"
steps:
  - review: $review
''';

const _abUnits = '''
    units:
      - name: a
        paths: ["lib/a/**"]
      - name: b
        paths: ["lib/b/**"]''';

const _overlapUnits = '''
    units:
      - name: a
        paths: ["lib/**"]
      - name: b
        paths: ["lib/b/**"]''';

String _diffOf(List<String> paths) => [
  for (final p in paths) 'diff --git a/$p b/$p\nindex 1111111..2222222 100644\n--- a/$p\n+++ b/$p\n@@ -1 +1 @@\n-old\n+new\n',
].join();

Map<String, Object?> _mapper() => {
  'findings': <Object?>[],
  'assumptionsAboutOtherModules': <Object?>[],
  'decisionContributions': <Object?>[],
  'summary': 'reviewed',
};

Map<String, Object?> _reducer() => {
  'verdict': 'all good',
  'passed': 1,
  'seamConflicts': <Object?>[],
  'coverage': <Object?>[],
  'followUpStatus': <Object?>[],
  'followUpWorkPackages': <Object?>[],
  'manualTasksToVerify': <Object?>[],
  'lessonCandidates': <Object?>[],
};

class _Fx {
  _Fx(this.root);

  final String root;

  void write(String rel, String content) {
    final f = File('$root/$rel');
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(content);
  }

  Future<({ConfigBundle bundle, StepContext ctx})> setup(
    FakeProvider provider, {
    String units = '',
    String review = '{}',
  }) async {
    write('config/machine/machine.yaml', _machine('$root/home'));
    write('config/workspaces/units/workspace.yaml', _workspace(units));
    write('config/workspaces/units/runs/u.run.yaml', _run(review));
    final bundle = await ConfigBundle.load(
      configRoot: '$root/config',
      runFile: '$root/config/workspaces/units/runs/u.run.yaml',
      environment: const {},
    );
    final folder = await RunFolder.create(home: '$root/home', workspace: 'units', run: 'unit review test');
    final resolver = RunStageResolver(bundle.run.routing, bundle.machine);
    final ctx = StepContext(
      bundle: bundle,
      folder: folder,
      state: RunState.fresh(runId: folder.runId),
      blackboard: <String, Object?>{
        'touchedProjects': ['app'],
      },
      services: ServiceRegistry(),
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
    return (bundle: bundle, ctx: ctx);
  }

  Future<StepOutcome> review(ConfigBundle bundle, StepContext ctx, String diff) => ReviewStep(
    bundle.run.stepsOf<ReviewSpec>().single,
    diffOf: (p) async => diff,
    projectRootOf: (p) => '$root/ws/$p',
  ).run(ctx);
}

void main() {
  late Directory tmp;
  late _Fx fx;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_unit_review_');
    fx = _Fx(tmp.resolveSymbolicLinksSync())
      ..write('ws/app/pubspec.yaml', 'name: app\n')
      ..write('ws/app/lib/a/x.dart', '/// X.\nint x() => 1;\n')
      ..write('ws/app/lib/b/y.dart', '/// Y.\nint y() => 2;\n')
      ..write('ws/app/lib/c/z.dart', '/// Z.\nint z() => 3;\n');
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  test('a project without units gives exactly the mapper input of before', () async {
    final provider = FakeProvider('claude', [_mapper(), _reducer()]);
    final s = await fx.setup(provider);
    final diff = _diffOf(['lib/a/x.dart']);
    final outcome = await fx.review(s.bundle, s.ctx, diff);

    expect(outcome.status, StepStatus.succeeded, reason: outcome.note);
    expect(provider.requests, hasLength(2));
    final req = provider.requests.first;
    expect(req.input, contains('REVIEW MAP — project app'));
    expect(req.input, contains('Every file of it is attached in full'));
    expect(req.input, isNot(contains('You review ONLY unit')));
    expect(req.input, isNot(contains(kReviewSurfaceOnlyInstruction)));

    final executor = WpExecutor(projectRootOf: (p) => '${fx.root}/ws/$p')..attach(s.ctx);
    final snap = executor.snapshot();
    final expected = ContextSelector.forProject(snap.files, snap.map, 'app');
    expect(req.files.map((f) => f.path).toList(), expected.attachments.map((f) => f.path).toList());
    expect(req.files.map((f) => f.path), containsAll(['app/lib/a/x.dart', 'app/lib/b/y.dart', 'app/lib/c/z.dart']));
    expect(req.contextSections, expected.contextSections);
    expect(
      req.input,
      ReviewMapPart.buildInput(
        intent: s.bundle.run.intent,
        project: 'app',
        planOverview: ReviewMapPart.planOverview(null),
        diff: diff,
        gateLines: '',
        contextExplanation: expected.explanation,
        dossierSummary: WpExecutor.dossierSummary(s.ctx.blackboard),
        decisions: s.ctx.decisions,
      ),
    );
    final record = s.ctx.blackboard[ReviewStep.reviewKey] as Map;
    final coverage = record[ReviewStep.unitCoverageKey] as List;
    expect(coverage, hasLength(1));
    expect((coverage.single as Map)['unit'], kWholeProjectUnitName);
  });

  test('a change in unit a gives one mapper with unit a in full and unit b as surface', () async {
    final provider = FakeProvider('claude', [_mapper(), _reducer()]);
    final s = await fx.setup(provider, units: _abUnits);
    final outcome = await fx.review(s.bundle, s.ctx, _diffOf(['lib/a/x.dart']));

    expect(outcome.status, StepStatus.succeeded, reason: outcome.note);
    expect(provider.requests, hasLength(2));
    final req = provider.requests.first;
    expect(req.part, isA<ReviewMapPart>());
    expect(req.files.map((f) => f.path).toList(), ['app/lib/a/x.dart']);
    expect(req.contextSections.join('\n'), contains('app/lib/b/y.dart'));
    expect(req.input, contains('REVIEW MAP — project app, unit a'));
    expect(req.input, contains('unit a attached in full'));
    expect(req.input, contains('surface (SURFACE MAP): b, $kRestUnitName'));
    expect(req.input, contains(kReviewSurfaceOnlyInstruction));
    expect(req.input, contains('lib/a/x.dart'));
    expect(req.input, isNot(contains('diff --git a/lib/b/y.dart')));
  });

  test('a change in both units gives two mappers, unit seams for the reducer and coverage lines', () async {
    final provider = FakeProvider('claude', [_mapper(), _mapper(), _reducer()]);
    final s = await fx.setup(provider, units: _abUnits);
    final outcome = await fx.review(s.bundle, s.ctx, _diffOf(['lib/a/x.dart', 'lib/b/y.dart']));

    expect(outcome.status, StepStatus.succeeded, reason: outcome.note);
    expect(provider.requests, hasLength(3));
    expect(provider.requests.where((r) => r.part is ReviewMapPart), hasLength(2));
    expect(provider.requests[0].files.map((f) => f.path).toList(), ['app/lib/a/x.dart']);
    expect(provider.requests[1].files.map((f) => f.path).toList(), ['app/lib/b/y.dart']);
    expect(provider.requests.last.input, contains(kReviewUnitSeamsHeading));

    final md = File('${s.ctx.folder.path}/review.md').readAsStringSync();
    expect(md, contains('## Coverage'));
    expect(md, contains('- Mappers: app/a, app/b'));
    expect(md, contains('- app/a: 1 files in full (app/lib/a/x.dart); surface only: b, $kRestUnitName; estimated input ~'));
    expect(md, contains('- app/b: 1 files in full (app/lib/b/y.dart); surface only: a, $kRestUnitName; estimated input ~'));

    final record = s.ctx.blackboard[ReviewStep.reviewKey] as Map;
    final coverage = [for (final e in record[ReviewStep.unitCoverageKey] as List) e as Map];
    expect(coverage.map((e) => e['unit']), ['a', 'b']);
    for (final e in coverage) {
      expect(e['project'], 'app');
      expect(e['estimatedTokens'] as int, greaterThan(0));
      expect(e['surfaceUnits'] as List, contains(kRestUnitName));
    }
    final json = s.ctx.folder.readJson('review.json') as Map;
    expect(json[ReviewStep.unitCoverageKey] as List, hasLength(2));
  });

  test('a change in a file outside every glob gives a rest mapper', () async {
    final provider = FakeProvider('claude', [_mapper(), _reducer()]);
    final s = await fx.setup(provider, units: _abUnits);
    final outcome = await fx.review(s.bundle, s.ctx, _diffOf(['lib/c/z.dart']));

    expect(outcome.status, StepStatus.succeeded, reason: outcome.note);
    expect(provider.requests, hasLength(2));
    final req = provider.requests.first;
    expect(req.input, contains('unit $kRestUnitName'));
    expect(req.files.map((f) => f.path), containsAll(['app/lib/c/z.dart', 'app/pubspec.yaml']));
    expect(req.files.map((f) => f.path), isNot(contains('app/lib/a/x.dart')));
  });

  test('a file matched by two units fails the step before any mapper call', () async {
    final provider = FakeProvider('claude', [_mapper(), _reducer()]);
    final s = await fx.setup(provider, units: _overlapUnits);
    final outcome = await fx.review(s.bundle, s.ctx, _diffOf(['lib/a/x.dart']));

    expect(outcome.status, StepStatus.failed);
    expect(outcome.note, contains('review unit overlap'));
    expect(outcome.note, contains('lib/b/y.dart matches units a and b'));
    expect(provider.requests, isEmpty);
  });

  test('a touched unit above reviewBudgetTokens escalates and makes no mapper call', () async {
    final provider = FakeProvider('claude', [_mapper(), _reducer()]);
    final s = await fx.setup(provider, units: _abUnits, review: '{reviewBudgetTokens: 10}');
    s.ctx.escalations.writeAnswer(
      EscalationAnswer(escalationId: '${s.ctx.folder.runId}.e1', optionId: 'stop', at: DateTime.now()),
    );
    final outcome = await fx.review(s.bundle, s.ctx, _diffOf(['lib/a/x.dart']));

    expect(outcome.status, StepStatus.failed);
    expect(outcome.note, contains('review unit over budget: app/a ~'));
    expect(outcome.note, contains('> 10'));
    expect(provider.requests, isEmpty);
    final escalation = s.ctx.escalations.list().single;
    expect(escalation.escalationClass, EscalationClass.other);
    expect(escalation.options.map((o) => o.id), ['stop']);
    expect(escalation.recommendation, 'stop');
    final m = RegExp(r'^review_budget:app/a:(\d+):10$').firstMatch(escalation.signature);
    expect(m, isNotNull, reason: escalation.signature);
    final estimate = int.parse(m!.group(1)!);
    expect(estimate, greaterThan(10));
    expect(escalation.question, contains('app/a'));
    expect(escalation.question, contains('~$estimate'));
    expect(escalation.question, contains('10 tokens'));
    expect(escalation.question, contains('reviewBudgetTokens'));
    expect(escalation.context, contains('app/a'));
  });

  test('splitDiffByFile splits by headers, keeps deletions and drops the preamble', () {
    final diff =
        'preamble\n${_diffOf(['lib/a/x.dart', 'lib/b/y.dart'])}'
        'diff --git a/lib/gone.dart b/lib/gone.dart\ndeleted file mode 100644\n--- a/lib/gone.dart\n+++ /dev/null\n';
    final blocks = ReviewStep.splitDiffByFile(diff);
    expect(blocks.keys.toList(), ['lib/a/x.dart', 'lib/b/y.dart', 'lib/gone.dart']);
    expect(blocks['lib/a/x.dart'], startsWith('diff --git a/lib/a/x.dart'));
    expect(blocks['lib/a/x.dart'], isNot(contains('lib/b')));
    expect(blocks['lib/gone.dart'], contains('deleted file mode'));
    expect(blocks.values.join(), isNot(contains('preamble')));
    expect(ReviewStep.splitDiffByFile(''), isEmpty);
  });

  test('unitDiff joins the unit blocks and applies the cap', () {
    final blocks = ReviewStep.splitDiffByFile(_diffOf(['lib/a/x.dart', 'lib/b/y.dart']));
    expect(ReviewStep.unitDiff(blocks, ['lib/b/y.dart']), blocks['lib/b/y.dart']);
    expect(ReviewStep.unitDiff(blocks, const <String>[]), '');
    final capped = ReviewStep.unitDiff(blocks, blocks.keys, maxChars: 20);
    expect(capped, startsWith(blocks['lib/a/x.dart']!.substring(0, 20)));
    expect(capped, contains('diff truncated'));
  });

  test('coverageLine names unit, files in full, surface units and estimated tokens', () {
    final line = ReviewStep.coverageLine({
      'project': 'app',
      'unit': 'core',
      'fullFiles': ['app/lib/1.dart', 'app/lib/2.dart', 'app/lib/3.dart', 'app/lib/4.dart'],
      'surfaceUnits': ['api', 'other_project'],
      'estimatedTokens': 1234,
    });
    expect(
      line,
      '- app/core: 4 files in full (app/lib/1.dart, app/lib/2.dart, app/lib/3.dart, …); '
      'surface only: api, other_project; estimated input ~1234 tokens',
    );
    final empty = ReviewStep.coverageLine({
      'project': 'app',
      'unit': 'all',
      'fullFiles': <String>[],
      'surfaceUnits': <String>[],
      'estimatedTokens': 5,
    });
    expect(empty, '- app/all: 0 files in full; surface only: none; estimated input ~5 tokens');
  });
}
