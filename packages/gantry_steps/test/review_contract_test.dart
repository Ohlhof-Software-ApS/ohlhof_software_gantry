import 'dart:convert';
import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_kernel/gantry_platform_kernel.dart';
import 'package:gantry_platform_upper/gantry_platform_upper.dart';
import 'package:gantry_steps/gantry_steps.dart';
import 'package:ohlhof_software_ai_core/routing.dart' show StageRunner;
import 'package:test/test.dart';

import 'support/fake_provider.dart';

String _machine(String home, {String limits = ''}) => '''
gantry: 0
name: test
home: "$home"
providers:
  claude:
    kind: anthropic
    keyEnv: GANTRY_TEST_KEY
toolchains:
  dart: fvm dart
$limits''';

const _workspace = '''
gantry: 0
workspace: w
projects:
  - name: pkg
    repo: /tmp/gantry-contract-test.git
    stack: dart
    scopes:
      write: [lib, test]
    units:
      - name: core
        paths: ["lib/src/core/**"]
      - name: api
        paths: ["lib/src/api/**"]
''';

const _run = '''
gantry: 0
run: contract test
intent: Change the greeter and the client.
workspace: w
routing:
  default: "claude:claude-opus-5-5"
steps:
  - review: {}
''';

const _baseGreeter = r'''
/// Greets.
class Greeter {
  /// Greets [name].
  String greet(String name) => 'Hi $name';

  /// Removed on the branch.
  int removed() => 0;
}
''';

const _headGreeter = r'''
/// Greets.
class Greeter {
  /// Greets [name].
  String greet(String name, {bool loud = false}) => loud ? 'HI $name' : 'Hi $name';
}
''';

const _baseClient = '''
/// A client.
class Client {
  /// Opens.
  void open() {}
}
''';

const _headClient = '''
/// A client.
class Client {
  /// Opens.
  void open() {}

  /// Closes.
  void close() {}
}
''';

const _util = '''
/// Adds two numbers.
int add(int a, int b) => a + b;
''';

const _diff = '''
diff --git a/lib/src/core/greeter.dart b/lib/src/core/greeter.dart
--- a/lib/src/core/greeter.dart
+++ b/lib/src/core/greeter.dart
@@ -1 +1 @@
+changed core
diff --git a/lib/src/api/client.dart b/lib/src/api/client.dart
--- a/lib/src/api/client.dart
+++ b/lib/src/api/client.dart
@@ -1 +1 @@
+changed api
''';

const Map<String, Object?> _mapper = {
  'findings': <Object?>[],
  'assumptionsAboutOtherModules': <Object?>[],
  'summary': 'reviewed',
};

const Map<String, Object?> _reducer = {
  'verdict': 'all good',
  'passed': 1,
  'seamConflicts': <Object?>[],
  'followUpWorkPackages': <Object?>[],
  'manualTasksToVerify': <Object?>[],
  'lessonCandidates': <Object?>[],
};

void _write(String path, String content) {
  final f = File(path);
  f.parent.createSync(recursive: true);
  f.writeAsStringSync(content);
}

Map<dynamic, dynamic>? _findUnit(Object? node, String unit) {
  if (node is Map) {
    if (node['unit'] == unit || node['label'] == 'pkg/$unit') return node;
    for (final v in node.values) {
      final found = _findUnit(v, unit);
      if (found != null) return found;
    }
  } else if (node is List) {
    for (final v in node) {
      final found = _findUnit(v, unit);
      if (found != null) return found;
    }
  }
  return null;
}

Future<({StepContext ctx, FakeProvider provider, StepOutcome outcome})> _review(
  String root, {
  String limits = '',
}) async {
  final home = '$root/home';
  _write('$root/config/machine/machine.yaml', _machine(home, limits: limits));
  _write('$root/config/workspaces/w/workspace.yaml', _workspace);
  _write('$root/config/workspaces/w/runs/c.run.yaml', _run);
  for (final side in ['base', 'head']) {
    _write('$root/$side/pkg/pubspec.yaml', 'name: pkg\n');
    _write('$root/$side/pkg/lib/src/core/util.dart', _util);
  }
  _write('$root/base/pkg/lib/src/core/greeter.dart', _baseGreeter);
  _write('$root/head/pkg/lib/src/core/greeter.dart', _headGreeter);
  _write('$root/base/pkg/lib/src/api/client.dart', _baseClient);
  _write('$root/head/pkg/lib/src/api/client.dart', _headClient);

  final bundle = await ConfigBundle.load(
    configRoot: '$root/config',
    runFile: '$root/config/workspaces/w/runs/c.run.yaml',
    environment: const {},
  );
  final provider = FakeProvider('claude', [_mapper, _mapper, _reducer]);
  final folder = await RunFolder.create(home: home, workspace: 'w', run: 'contract test');
  final resolver = RunStageResolver(bundle.run.routing, bundle.machine);
  final ctx = StepContext(
    bundle: bundle,
    folder: folder,
    state: RunState.fresh(runId: folder.runId),
    blackboard: <String, Object?>{},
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
  ctx.blackboard
    ..['touchedProjects'] = ['pkg']
    ..['finalGates'] = <Object?>[]
    ..['finalGatesRed'] = false;
  final outcome = await ReviewStep(
    bundle.run.stepsOf<ReviewSpec>().single,
    diffOf: (p) async => _diff,
    projectRootOf: (p) => '$root/head/$p',
    baselineRootOf: (p) async => '$root/base/$p',
  ).run(ctx);
  return (ctx: ctx, provider: provider, outcome: outcome);
}

void main() {
  late Directory tmp;
  late String root;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_review_contract_');
    root = tmp.resolveSymbolicLinksSync();
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  test('two touched units: each mapper gets the other unit\'s contract diff and contract-diff.json is written', () async {
    final r = await _review(root);
    expect(r.outcome.status, StepStatus.succeeded, reason: r.outcome.note);
    expect(r.provider.requests, hasLength(3));

    final api = r.provider.requests.firstWhere((q) => q.files.any((f) => f.path == 'pkg/lib/src/api/client.dart'));
    final core = r.provider.requests.firstWhere((q) => q.files.any((f) => f.path == 'pkg/lib/src/core/greeter.dart'));
    expect(api.input, contains(kContractDiffBlockHeading));
    expect(api.input, contains('removed()'));
    expect(api.input, contains('loud'));
    expect(core.input, isNot(contains('removed()')));
    expect(core.input, isNot(contains('loud')));

    final file = File('${r.ctx.folder.path}/contract-diff.json');
    expect(file.existsSync(), isTrue);
    final decoded = jsonDecode(file.readAsStringSync());
    final coreEntry = _findUnit(decoded, 'core');
    expect(coreEntry, isNotNull, reason: file.readAsStringSync());
    final coreText = jsonEncode(coreEntry);
    expect(coreText, contains('int removed()'));
    expect(coreText, contains('loud'));
    expect(file.readAsStringSync(), isNot(contains('util.dart')));

    final md = File('${r.ctx.folder.path}/review.md').readAsStringSync();
    expect(md, contains('removed()'));
    expect(md, isNot(contains(ReviewStep.sizeWarningsHeading)));
  });

  test('a low reviewWarnTokens emits a warning event and a review.md note', () async {
    final r = await _review(root, limits: 'limits:\n  reviewWarnTokens: 1\n');
    expect(r.outcome.status, StepStatus.succeeded, reason: r.outcome.note);
    final warnings = [
      for (final e in r.ctx.folder.readEvents())
        if (e.type == RunEventType.warning && e.data['kind'] == ReviewStep.inputSizeWarningKind) e,
    ];
    expect(warnings, isNotEmpty);
    expect(warnings.first.data['reviewWarnTokens'], 1);
    expect(warnings.first.data['estimatedTokens'] as int, greaterThan(1));
    expect(r.provider.requests, hasLength(3));
    final md = File('${r.ctx.folder.path}/review.md').readAsStringSync();
    expect(md, contains(ReviewStep.sizeWarningsHeading));
  });

  test('the default reviewWarnTokens emits no size warning', () async {
    final r = await _review(root);
    expect(r.outcome.status, StepStatus.succeeded, reason: r.outcome.note);
    final warnings = [
      for (final e in r.ctx.folder.readEvents())
        if (e.type == RunEventType.warning && e.data['kind'] == ReviewStep.inputSizeWarningKind) e,
    ];
    expect(warnings, isEmpty);
    final md = File('${r.ctx.folder.path}/review.md').readAsStringSync();
    expect(md, isNot(contains(ReviewStep.sizeWarningsHeading)));
  });
}
