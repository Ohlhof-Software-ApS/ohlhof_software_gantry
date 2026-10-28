import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_kernel/gantry_platform_kernel.dart';
import 'package:gantry_steps/gantry_steps.dart';
import 'package:test/test.dart';

import 'support/fake_provider.dart';

const _env = {'GANTRY_TEST_FAKE_KEY': 'test-key-not-real'};

Map<String, Object?> _mapAnswer() => {
  'findings': <Object?>[],
  'assumptionsAboutOtherModules': <Object?>[],
  'decisionContributions': <Object?>[],
  'summary': 'fine',
};

Map<String, Object?> _reduceAnswer() => {
  'verdict': 'fine',
  'passed': 1,
  'seamConflicts': <Object?>[],
  'coverage': <Object?>[],
  'followUpStatus': <Object?>[],
  'followUpWorkPackages': <Object?>[],
  'manualTasksToVerify': <Object?>[],
  'lessonCandidates': <Object?>[],
};

void _write(String path, String content) {
  final f = File(path);
  f.parent.createSync(recursive: true);
  f.writeAsStringSync(content);
}

String _diffOf(List<String> paths) {
  final sb = StringBuffer();
  for (final p in paths) {
    sb
      ..writeln('diff --git a/$p b/$p')
      ..writeln('index 0000000..1111111 100644')
      ..writeln('--- a/$p')
      ..writeln('+++ b/$p')
      ..writeln('@@ -1 +1 @@')
      ..writeln('-old')
      ..writeln('+new');
  }
  return sb.toString();
}

class _Capture implements RunStep {
  _Capture(this.inner);

  final ReviewStep inner;
  StepOutcome? outcome;

  @override
  String get type => 'review';

  @override
  Future<StepOutcome> run(StepContext ctx) async {
    ctx.blackboard['touchedProjects'] = ['app'];
    final o = await inner.run(ctx);
    outcome = o;
    return o;
  }
}

class _Skip implements RunStep {
  const _Skip(this.type);

  @override
  final String type;

  @override
  Future<StepOutcome> run(StepContext ctx) async => const StepOutcome.skipped('not part of this test');
}

class _Registry implements StepFactory {
  _Registry(this.make);

  final RunStep Function(StepSpec spec) make;

  @override
  RunStep create(StepSpec spec) => make(spec);
}

Future<({StepOutcome outcome, String md, FakeProvider provider})> _review(
  Directory tmp, {
  required bool manifestsReviewed,
  required List<String> changed,
  required List<Object> responses,
}) async {
  final root = tmp.resolveSymbolicLinksSync();
  final repo = '$root/repo';
  _write('$repo/lib/a.dart', '/// A.\nint a() => 1;\n');
  _write('$repo/config/x.dart', '/// X.\nconst int x = 1;\n');
  final cfg = '$root/cfg';
  _write('$cfg/machine/machine.yaml', '''
gantry: 0
name: test
home: "$root/home"
providers:
  fake:
    kind: openai_compatible
    keyEnv: GANTRY_TEST_FAKE_KEY
    baseUrl: https://fake.example/v1
toolchains:
  dart: dart
runners:
  local:
    kind: local
''');
  _write('$cfg/workspaces/w/workspace.yaml', '''
gantry: 0
workspace: w
projects:
  - name: app
    repo: "$repo"
    stack: dart
    scopes:
      write: [lib, config, test]
    units:
      - name: core
        paths: ["lib/**"]
      - name: manifests
        paths: ["config/**"]
${manifestsReviewed ? '' : '        review: false\n'}''');
  final runFile = '$cfg/workspaces/w/runs/r.run.yaml';
  _write(runFile, '''
gantry: 0
run: r
intent: Review the change.
workspace: w
routing:
  default: "fake:m"
steps:
  - review: {}
''');
  final bundle = await ConfigBundle.load(configRoot: cfg, runFile: runFile, environment: _env);
  final provider = FakeProvider('fake', responses);
  final diff = _diffOf(changed);
  final step = ReviewStep(
    bundle.run.stepsOf<ReviewSpec>().single,
    diffOf: (_) async => diff,
    changedFilesOf: (_) async => const <ChangedFile>[],
    projectRootOf: (_) => repo,
    reviewOnly: true,
  );
  final capture = _Capture(step);
  final engine = RunEngine(
    bundle: bundle,
    registry: _Registry((spec) => spec is ReviewSpec ? capture : _Skip(spec.type)),
    services: ServiceRegistry(),
    hooks: const [],
    notifier: const NoOpRunNotifier(),
    providers: {'fake': provider},
    env: _env,
  );
  final folder = await engine.prepare('$root/home');
  await engine.execute(folder);
  final mdFile = File('${folder.path}/review.md');
  return (
    outcome: capture.outcome!,
    md: mdFile.existsSync() ? mdFile.readAsStringSync() : '',
    provider: provider,
  );
}

void main() {
  late Directory tmp;

  setUp(() => tmp = Directory.systemTemp.createTempSync('gantry_review_skip_'));
  tearDown(() => tmp.deleteSync(recursive: true));

  test('a review: false unit beside a normal unit gets no mapper and is listed as skipped', () async {
    final r = await _review(
      tmp,
      manifestsReviewed: false,
      changed: ['lib/a.dart', 'config/x.dart'],
      responses: [_mapAnswer(), _reduceAnswer()],
    );
    expect(r.outcome.status, StepStatus.succeeded, reason: r.outcome.note);
    expect(r.provider.requests, hasLength(2));
    for (final req in r.provider.requests) {
      expect(req.input, isNot(contains('unit manifests attached in full')));
      expect(req.input, isNot(contains('project app, unit manifests')));
    }
    expect(r.provider.requests.first.input, contains('project app, unit core'));
    expect(r.md, contains(ReviewStep.skippedUnitsHeading));
    expect(r.md, contains('- app/manifests (review: false)'));
    final record = r.outcome.artifacts[ReviewStep.reviewKey] as Map;
    expect(record[ReviewStep.skippedUnitsKey], ['app/manifests']);
    expect(r.outcome.note, contains('skipped units: app/manifests'));
  });

  test('a run touching only review: false units makes no call, succeeds and records the skip', () async {
    final r = await _review(tmp, manifestsReviewed: false, changed: ['config/x.dart'], responses: const []);
    expect(r.outcome.status, StepStatus.succeeded, reason: r.outcome.note);
    expect(r.provider.requests, isEmpty);
    final record = r.outcome.artifacts[ReviewStep.reviewKey] as Map;
    expect(record['skipped'], isTrue);
    expect(record['passed'], isTrue);
    expect(record['reason'], ReviewStep.allSkippedReason);
    expect(record[ReviewStep.skippedUnitsKey], ['app/manifests']);
    expect(r.md, contains('Review skipped: every touched unit has review: false.'));
    expect(r.md, contains('- app/manifests (review: false)'));
  });

  test('units without the flag are reviewed by default', () async {
    final r = await _review(
      tmp,
      manifestsReviewed: true,
      changed: ['config/x.dart'],
      responses: [_mapAnswer(), _reduceAnswer()],
    );
    expect(r.outcome.status, StepStatus.succeeded, reason: r.outcome.note);
    expect(r.provider.requests, hasLength(2));
    expect(r.provider.requests.first.input, contains('project app, unit manifests'));
    final record = r.outcome.artifacts[ReviewStep.reviewKey] as Map;
    expect(record[ReviewStep.skippedUnitsKey], isEmpty);
    expect(r.md, isNot(contains(ReviewStep.skippedUnitsHeading)));
  });
}
