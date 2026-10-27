import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_kernel/gantry_platform_kernel.dart';
import 'package:gantry_steps/gantry_steps.dart';
import 'package:test/test.dart';

import 'support/fake_provider.dart';

const Map<String, String> _env = {'FAKE_API_KEY': 'fake-key-for-tests', 'PATH': '/usr/bin:/bin'};

const String _barrel = "export 'src/greeter.dart' show Greeter;\n";

const String _greeterBase = r'''
/// Greets people.
class Greeter {
  /// Greets [name].
  String greet(String name) => 'Hi $name';
}

/// A type the barrel does not export.
class HiddenThing {
  /// Hides.
  void hide() {}
}
''';

const String _greeterHead = r'''
/// Greets people.
class Greeter {
  /// Greets [name].
  String greet(String name, {bool loud = false}) => loud ? 'HI $name' : 'Hi $name';
}

/// A type the barrel does not export.
class HiddenThing {
  /// Hides.
  void hide() {}
}
''';

const String _internalBase = '''
/// Package-internal helper.
class InternalHelper {
  /// Helps.
  int help(int x) => x;
}
''';

const String _internalHead = '''
/// Package-internal helper.
class InternalHelper {
  /// Helps.
  int help(int x, int y) => x + y;
}
''';

const String _betaBase = '''
import 'package:alpha/alpha.dart';

/// Says hello through the greeter.
String hello(String who) => Greeter().greet(who);
''';

const String _betaHead = '''
import 'package:alpha/alpha.dart';

/// Says hello through the greeter.
String hello(String who) => Greeter().greet(who, loud: true);
''';

const String _betaPath = 'ws/packages/beta/lib/beta.dart';

const String _betaPubspec =
    'name: beta\nenvironment:\n  sdk: ^3.0.0\ndependencies:\n  alpha:\n    path: ../alpha\n';

const String _betaPubspecWithoutAlpha = 'name: beta\nenvironment:\n  sdk: ^3.0.0\ndependencies:\n  yaml: any\n';

Map<String, String> _tree({
  String greeter = _greeterBase,
  String internal = _internalBase,
  String beta = _betaBase,
  String betaPubspec = _betaPubspec,
}) => {
  'pubspec.yaml': 'name: ws\nenvironment:\n  sdk: ^3.0.0\n',
  'packages/alpha/pubspec.yaml': 'name: alpha\nenvironment:\n  sdk: ^3.0.0\n',
  'packages/alpha/lib/alpha.dart': _barrel,
  'packages/alpha/lib/src/greeter.dart': greeter,
  'packages/alpha/lib/src/internal.dart': internal,
  'packages/beta/pubspec.yaml': betaPubspec,
  'packages/beta/lib/beta.dart': beta,
  'lib/app.dart': '/// Runs the app.\nvoid main() {}\n',
};

String _diffOf(List<String> paths) => [
  for (final p in paths) 'diff --git a/$p b/$p\n--- a/$p\n+++ b/$p\n@@ -1 +1 @@\n-old\n+new\n',
].join();

Map<String, Object> _emptyMap() => {
  'findings': <Object>[],
  'assumptionsAboutOtherModules': <Object>[],
  'decisionContributions': <Object>[],
  'summary': 'nothing to report',
};

Map<String, Object> _reduce() => {
  'verdict': 'fine',
  'passed': 1,
  'seamConflicts': <Object>[],
  'coverage': <Object>[],
  'followUpStatus': <Object>[],
  'followUpWorkPackages': <Object>[],
  'manualTasksToVerify': <Object>[],
  'lessonCandidates': <Object>[],
};

Map<String, Object> _impactAnswer() => {
  'findings': [
    {
      'severity': 'minor',
      'text': 'VALID_IMPACT_FINDING the greet call still compiles with the new optional loud parameter',
      'path': _betaPath,
      'citation': '$_betaPath:4',
      'triggerKind': 'reachable',
      'trigger': 'hello calls greet',
    },
    {
      'severity': 'minor',
      'text': 'INVALID_IMPACT_FINDING cites a line past the end',
      'path': _betaPath,
      'citation': '$_betaPath:999',
      'triggerKind': 'reachable',
      'trigger': 'hello calls greet',
    },
  ],
  'assumptionsAboutOtherModules': <Object>[],
  'decisionContributions': <Object>[],
  'summary': 'impact checked',
};

class _TouchingReview implements RunStep {
  _TouchingReview(this.inner);

  final ReviewStep inner;

  @override
  String get type => 'review';

  @override
  Future<StepOutcome> run(StepContext ctx) {
    ctx.blackboard['touchedProjects'] = ['ws'];
    return inner.run(ctx);
  }
}

class _Factory implements StepFactory {
  _Factory(this.make);

  final RunStep Function(StepSpec spec) make;

  @override
  RunStep create(StepSpec spec) => make(spec);
}

class _Fixture {
  _Fixture() : root = Directory.systemTemp.createTempSync('gantry_impact_flow_').resolveSymbolicLinksSync();

  final String root;

  String get cfg => '$root/config';
  String get head => '$root/head';
  String get base => '$root/base';
  String get home => '$root/home';
  String get runFile => '$cfg/runs/impact.run.yaml';

  void write(String path, String content) {
    final f = File(path);
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(content);
  }

  void tree(String dir, Map<String, String> files) {
    for (final e in files.entries) {
      write('$dir/${e.key}', e.value);
    }
  }

  Future<ConfigBundle> load() async {
    Directory(home).createSync(recursive: true);
    write('$cfg/machine/machine.yaml', '''
gantry: 0
name: test
home: "$home"
providers:
  fake:
    kind: anthropic
    keyEnv: FAKE_API_KEY
toolchains:
  dart: dart
runners:
  local:
    kind: local
''');
    write('$cfg/workspaces/w/workspace.yaml', '''
gantry: 0
workspace: w
projects:
  - name: ws
    repo: "$head"
    stack: dart
    scopes:
      write: [lib, packages]
    units:
      - name: alpha
        paths: ["packages/alpha/**"]
      - name: beta
        paths: ["packages/beta/**"]
      - name: app
        paths: ["lib/**"]
''');
    write(runFile, '''
gantry: 0
run: impact-flow
workspace: w
intent: Review the barrel surfaces and the impact calls.
routing:
  default: "fake:m"
  review: "fake:m"
steps:
  - review: {}
''');
    return ConfigBundle.load(configRoot: cfg, runFile: runFile, environment: _env);
  }

  void dispose() {
    try {
      Directory(root).deleteSync(recursive: true);
    } catch (_) {
      // Temp leftovers are harmless.
    }
  }
}

/// The step results and warning messages of [folder], for assertion reasons.
String _why(RunFolder folder) {
  final state = folder.readState();
  final steps = state == null
      ? '(no state)'
      : [for (final s in state.stepResults) '${s.type} ${s.status}: ${s.note}'].join('; ');
  final warnings = [
    for (final e in folder.readEvents())
      if (e.type == RunEventType.warning) '${e.data['message']}',
  ].join(' | ');
  return 'steps: $steps; warnings: $warnings';
}

Future<({RunStatus status, FakeProvider provider, RunFolder folder})> _run(
  _Fixture fx,
  List<Object> responses,
  String diff,
) async {
  final bundle = await fx.load();
  final provider = FakeProvider('fake', responses);
  final engine = RunEngine(
    bundle: bundle,
    registry: _Factory(
      (spec) => _TouchingReview(
        ReviewStep(
          spec as ReviewSpec,
          diffOf: (_) async => diff,
          projectRootOf: (_) => fx.head,
          baselineRootOf: (_) async => fx.base,
        ),
      ),
    ),
    providers: {'fake': provider},
    env: _env,
  );
  final folder = await engine.prepare(fx.home);
  final status = await engine.execute(folder);
  return (status: status, provider: provider, folder: folder);
}

void main() {
  late _Fixture fx;

  setUp(() => fx = _Fixture());
  tearDown(() => fx.dispose());

  test('an internal-only change in a single-package unit makes no impact call', () async {
    fx.tree(fx.base, _tree());
    fx.tree(fx.head, _tree(internal: _internalHead));
    final r = await _run(fx, [_emptyMap(), _reduce()], _diffOf(['packages/alpha/lib/src/internal.dart']));
    final why = _why(r.folder);

    expect(r.status, RunStatus.succeeded, reason: why);
    expect(r.provider.requests.where((q) => q.part is ReviewImpactPart), isEmpty, reason: why);
    expect(r.provider.requests.where((q) => q.part is ReviewMapPart), hasLength(1), reason: why);
    expect(r.provider.requests.where((q) => q.part is ReviewReducePart), hasLength(1), reason: why);
    expect(r.provider.requests, hasLength(2), reason: why);
    final events = r.folder.readEvents();
    expect(events.where((e) => e.data['reason'] == 'review_impact'), isEmpty);
  });

  test('an exported API change runs one impact call per dependent unit with usage sites', () async {
    fx.tree(fx.base, _tree());
    fx.tree(fx.head, _tree(greeter: _greeterHead, beta: _betaHead));
    final r = await _run(
      fx,
      [_emptyMap(), _emptyMap(), _impactAnswer(), _reduce()],
      _diffOf(['packages/alpha/lib/src/greeter.dart', 'packages/beta/lib/beta.dart']),
    );
    final why = _why(r.folder);

    expect(r.status, RunStatus.succeeded, reason: why);
    final requests = r.provider.requests;
    expect(requests, hasLength(4), reason: why);

    final impact = requests.where((q) => q.part is ReviewImpactPart).toList();
    expect(impact, hasLength(1));
    expect(impact.single.files.map((f) => f.path), contains(_betaPath));

    final betaMapper = requests
        .where((q) => q.part is ReviewMapPart && q.input.contains('unit beta of project ws'))
        .toList();
    expect(betaMapper, hasLength(1));
    final sections = betaMapper.single.contextSections.join('\n');
    expect(sections, contains('Greeter'));
    expect(sections, isNot(contains('InternalHelper')));
    expect(sections, isNot(contains('HiddenThing')));

    final reduceInput = requests.where((q) => q.part is ReviewReducePart).single.input;
    final idx = reduceInput.indexOf('VALID_IMPACT_FINDING');
    expect(idx, greaterThanOrEqualTo(0));
    final header = reduceInput.lastIndexOf('## Project:', idx);
    expect(header, greaterThanOrEqualTo(0));
    expect(reduceInput.substring(header).startsWith('## Project: ws / unit beta'), isTrue);
    expect(reduceInput, isNot(contains('INVALID_IMPACT_FINDING')));

    final rejected = r.folder.readArtifacts()[kRejectedCitationsKey];
    expect(rejected, isA<List>());
    expect(
      (rejected as List).any(
        (e) => e is Map && e['source'] == 'review_impact' && '${e['text']}'.contains('INVALID_IMPACT_FINDING'),
      ),
      isTrue,
    );

    final events = r.folder.readEvents();
    final impactInfo = events.where((e) => e.data['reason'] == 'review_impact').toList();
    expect(impactInfo, hasLength(1));
    expect(impactInfo.single.data['unit'], 'alpha');
    expect(impactInfo.single.data['dependent'], 'beta');
    final finished = events
        .where((e) => e.type == RunEventType.callFinished && e.data['stage'] == kReviewImpactStage)
        .toList();
    expect(finished, hasLength(1));
    expect(finished.single.data['ok'], isTrue);
    expect(finished.single.data['inputTokens'], isNotNull);
  });

  test('a package dependent whose pubspec does not declare the changed package gets no impact call', () async {
    fx.tree(fx.base, _tree(betaPubspec: _betaPubspecWithoutAlpha));
    fx.tree(fx.head, _tree(greeter: _greeterHead, beta: _betaHead, betaPubspec: _betaPubspecWithoutAlpha));
    final r = await _run(
      fx,
      [_emptyMap(), _emptyMap(), _reduce()],
      _diffOf(['packages/alpha/lib/src/greeter.dart', 'packages/beta/lib/beta.dart']),
    );
    final why = _why(r.folder);

    expect(r.status, RunStatus.succeeded, reason: why);
    final requests = r.provider.requests;
    expect(requests.where((q) => q.part is ReviewImpactPart), isEmpty, reason: why);
    expect(requests.where((q) => q.part is ReviewMapPart), hasLength(2), reason: why);
    expect(requests.where((q) => q.part is ReviewReducePart), hasLength(1), reason: why);
    expect(requests, hasLength(3), reason: why);
    final events = r.folder.readEvents();
    expect(events.where((e) => e.data['reason'] == 'review_impact'), isEmpty);
  });
}
