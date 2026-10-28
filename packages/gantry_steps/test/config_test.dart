import 'dart:convert';
import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_kernel/gantry_platform_kernel.dart';
import 'package:gantry_platform_upper/gantry_platform_upper.dart';
import 'package:gantry_steps/gantry_steps.dart';
import 'package:ohlhof_software_ai_core/providers.dart' show OpenAiCompatibleProvider;
import 'package:test/test.dart';

const _env = {'GANTRY_TEST_CLAUDE_KEY': 'test-key-not-real'};

const _machine = '''
gantry: 0
name: test-mac
home: /tmp/gantry-home
providers:
  claude:
    kind: anthropic
    keyEnv: GANTRY_TEST_CLAUDE_KEY
toolchains:
  dart: fvm dart
runners:
  local:
    kind: local
limits:
  maxConcurrentRuns: 1
  maxRunWallTime: 4h
prices:
  claude-opus-5-5: {in: 4, out: 20}
''';

String _workspace({String branchLine = ''}) => '''
gantry: 0
workspace: hello
projects:
  - name: hello_pkg
    repo: https://github.com/example/hello_pkg.git
$branchLine    stack: dart
    scopes:
      write: [lib, test]
knowledge:
  - hello_pkg/README.md
manualFiles: [pubspec.yaml]
''';

const _defaultSteps = '''
steps:
  - implement:
      perWpGates: [static]
  - gate:
      levels: [static, unit]
  - report
''';

String _run({
  String steps = _defaultSteps,
  bool withGantry = true,
  String route = 'claude:claude-opus-5-5',
  String extra = '',
}) => '''
${withGantry ? 'gantry: 0' : ''}
run: hello
intent: Add a greet function.
workspace: hello
plan: ../plans/hello.plan.json
routing:
  default: "$route"
$extra$steps''';

String _rescueSteps(String rescueLine) => '''
steps:
  - implement:
      perWpGates: [static]
$rescueLine  - report
''';

String _plan({String files = '"hello_pkg/lib/greet.dart", "hello_pkg/test/greet_test.dart"', bool withGantry = true}) => '''
{
  ${withGantry ? '"gantry": 0,' : ''}
  "name": "Hello greet",
  "goal": "Greet people.",
  "workPackages": [
    {
      "index": 1,
      "title": "Greet",
      "files": [$files],
      "acceptance": [{"kind": "test", "project": "hello_pkg", "command": "unit"}]
    }
  ]
}
''';

const _decisionsYaml = '''
decisions:
  - {id: d1, text: Keep the API stable.}
  - {id: d2, text: Tokens only.}
''';

const _constraintDecisionsYaml = '''
decisions:
  - {id: d1, text: Keep the API stable.}
  - {id: noext, text: No new extensions., kind: constraint}
''';

String _coveringPlan(String covers) => '''
{
  "gantry": 0,
  "name": "Hello greet",
  "workPackages": [
    {"index": 1, "title": "Greet", "files": ["hello_pkg/lib/greet.dart"], "covers": [$covers]}
  ]
}
''';

/// A decision text over the bundle char limit, without sentence ends.
final String _longDecisionText = ('Keep it short and simple ' * 13).trim();

class _Fixture {
  final Directory root;

  _Fixture(this.root);

  String get runFile => '${root.path}/workspaces/hello/runs/hello.run.yaml';

  void write(String rel, String content) {
    final f = File('${root.path}/$rel');
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(content);
  }

  void writeRun(String content) => write('workspaces/hello/runs/hello.run.yaml', content);

  void writePlan(String content) => write('workspaces/hello/plans/hello.plan.json', content);

  void writeWorkspace(String content) => write('workspaces/hello/workspace.yaml', content);

  Future<ValidationResult> validate({Map<String, String> env = _env}) =>
      ConfigBundle.validateOnly(configRoot: root.path, runFile: runFile, environment: env);

  Future<ConfigBundle> load() => ConfigBundle.load(configRoot: root.path, runFile: runFile, environment: _env);
}

ValidationIssue? _find(
  ValidationResult result, {
  IssueSeverity severity = IssueSeverity.error,
  required String fileSuffix,
  required String keyPath,
  String? contains,
}) {
  for (final i in result.issues) {
    if (i.severity == severity &&
        i.file.endsWith(fileSuffix) &&
        i.keyPath == keyPath &&
        (contains == null || i.message.contains(contains))) {
      return i;
    }
  }
  return null;
}

List<ValidationIssue> _decisionIssues(ValidationResult result) =>
    [for (final i in result.issues) if (i.message.contains('decision')) i];

List<ValidationIssue> _bundleIssues(ValidationResult result) =>
    [for (final i in result.issues) if (i.message.contains('bundles several rules')) i];

const _lyceumMachine = MachineConfig(
  file: 'machine.yaml',
  name: 'm',
  home: '/tmp/gantry-home',
  providers: {
    'lyceum': ProviderSpec(
      id: 'lyceum',
      kind: 'openai_compatible',
      keyEnv: 'GANTRY_TEST_LYCEUM_KEY',
      baseUrl: 'https://lyceum.example/v1',
    ),
  },
  models: {
    'lyceum:quiet': ModelProfile(key: 'lyceum:quiet', watchdog: WatchdogProfile(enabled: false)),
    'lyceum': ModelProfile(
      key: 'lyceum',
      extraBody: {
        'default': {'temperature': 0.1},
        'derive_skeleton': {'top_p': 0.5},
      },
    ),
  },
);

void main() {
  late Directory tmp;
  late _Fixture fx;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_config_');
    fx = _Fixture(tmp)
      ..write('machine/machine.yaml', _machine)
      ..writeWorkspace(_workspace())
      ..writeRun(_run())
      ..writePlan(_plan());
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  test('a valid bundle loads', () async {
    final result = await fx.validate();
    expect(result.hasErrors, isFalse, reason: result.format());
    expect(result.issues.where((i) => i.message.contains('decision')), isEmpty, reason: result.format());

    final bundle = await fx.load();
    expect(bundle.workspace.projects.single.name, 'hello_pkg');
    expect(bundle.workspace.projects.single.branch, isNull);
    expect(bundle.workspace.projects.single.writeScopes, ['lib', 'test']);
    expect(bundle.run.steps.map((s) => s.type), ['implement', 'gate', 'report']);
    expect((bundle.run.steps.first as ImplementSpec).mode, 'plan');
    expect((bundle.run.steps.first as ImplementSpec).fixAttempts, 2);
    expect(bundle.run.routeFor('implement')!.providerId, 'claude');
    expect(bundle.run.routeFor('implement')!.model, 'claude-opus-5-5');
    expect(bundle.run.merge, 'manual');
    expect(bundle.run.stopRules.costFuseMultiple, 10);
    expect(bundle.run.stopRules.costFuse, kDefaultCostFuse);
    expect(bundle.run.decisions, isEmpty);
    expect(bundle.plan!.workPackages.single.title, 'Greet');
    expect(bundle.plan!.workPackages.single.covers, isEmpty);
    expect(bundle.plan!.decisions, isEmpty);
    expect(bundle.machine.limits.maxRunWallTime, const Duration(hours: 4));
    expect(bundle.machine.limits.commandTimeout, const Duration(minutes: 20));
    expect(bundle.machine.runners.keys, contains('local'));
    expect(bundle.machine.prices['claude-opus-5-5']!.outPerMTok, 20);
    expect(bundle.stacks.keys, containsAll(['flutter', 'dart', 'vite-react', 'node-lab']));
    expect(
      bundle.stacks['dart']!.renderGate('static', bundle.machine.toolchainCommands),
      'fvm dart analyze --fatal-infos',
    );
  });

  test('a project branch override is parsed; an invalid one is an error', () async {
    fx.writeWorkspace(_workspace(branchLine: '    branch: develop\n'));
    final bundle = await fx.load();
    expect(bundle.workspace.projects.single.branch, 'develop');

    fx.writeWorkspace(_workspace(branchLine: '    branch: feature..x\n'));
    final result = await fx.validate();
    expect(_find(result, fileSuffix: 'workspace.yaml', keyPath: 'projects[0].branch'), isNotNull, reason: result.format());
  });

  test('unknown step type is rejected', () async {
    fx.writeRun(_run(steps: '''
steps:
  - implement: {}
  - deploy:
      target: prod
  - report
'''));
    final result = await fx.validate();
    expect(
      _find(result, fileSuffix: 'hello.run.yaml', keyPath: 'steps[1]', contains: 'unknown step type deploy'),
      isNotNull,
      reason: result.format(),
    );
    await expectLater(fx.load(), throwsA(isA<ConfigException>()));
  });

  test('missing gantry: 0 is rejected', () async {
    fx.writeRun(_run(withGantry: false));
    final result = await fx.validate();
    expect(_find(result, fileSuffix: 'hello.run.yaml', keyPath: 'gantry'), isNotNull, reason: result.format());
  });

  test('a plan without gantry is only a warning', () async {
    fx.writePlan(_plan(withGantry: false));
    final result = await fx.validate();
    expect(result.hasErrors, isFalse, reason: result.format());
    expect(
      _find(result, severity: IssueSeverity.warning, fileSuffix: 'hello.plan.json', keyPath: 'gantry'),
      isNotNull,
    );
  });

  test('unknown provider in routing is an error', () async {
    fx.writeRun(_run(route: 'openai:gpt-6-astra'));
    final result = await fx.validate();
    expect(
      _find(result, fileSuffix: 'hello.run.yaml', keyPath: 'routing.default', contains: 'openai'),
      isNotNull,
      reason: result.format(),
    );
  });

  test('plan file outside the write scopes is an error', () async {
    fx.writePlan(_plan(files: '"hello_pkg/bin/main.dart"'));
    final result = await fx.validate();
    expect(
      _find(result, fileSuffix: 'hello.plan.json', keyPath: 'workPackages[0].files[0]', contains: 'outside the write scopes'),
      isNotNull,
      reason: result.format(),
    );
  });

  test('plan file that is a manual file is an error', () async {
    fx.writePlan(_plan(files: '"hello_pkg/lib/pubspec.yaml"'));
    final result = await fx.validate();
    expect(
      _find(result, fileSuffix: 'hello.plan.json', keyPath: 'workPackages[0].files[0]', contains: 'manual file'),
      isNotNull,
      reason: result.format(),
    );
  });

  test('unknown gate level is an error', () async {
    fx.writeRun(_run(steps: '''
steps:
  - implement:
      perWpGates: [lint]
  - report
'''));
    final result = await fx.validate();
    expect(
      _find(result, fileSuffix: 'hello.run.yaml', keyPath: 'steps[0].implement.perWpGates[0]', contains: 'lint'),
      isNotNull,
      reason: result.format(),
    );
  });

  test('capture command produces a consent warning', () async {
    fx.writeRun(_run(steps: '''
steps:
  - capture:
      command: ./tool/screenshot.sh
      outputs: ["build/shots/*.png"]
  - implement: {}
  - report
'''));
    final result = await fx.validate();
    expect(result.hasErrors, isFalse, reason: result.format());
    expect(
      _find(
        result,
        severity: IssueSeverity.warning,
        fileSuffix: 'hello.run.yaml',
        keyPath: 'steps[0].capture.command',
        contains: 'command needs consent (--accept-commands)',
      ),
      isNotNull,
      reason: result.format(),
    );
  });

  test('stack override from the config root replaces the built-in', () async {
    fx.write('stacks/dart.stack.yaml', '''
gantry: 0
stack: dart
detect: [pubspec.yaml]
toolchain: dart
manifest: pubspec.yaml
importCheck: dart
surface: dart
writeExtensions: [.dart]
gates:
  static: "custom analyze"
  unit: "{dart} test --reporter expanded"
''');
    final bundle = await fx.load();
    final dart = bundle.stacks['dart']!;
    expect(dart.gates['static'], 'custom analyze');
    expect(dart.sourceFile, endsWith('stacks/dart.stack.yaml'));
    expect(dart.renderGate('unit', bundle.machine.toolchainCommands), 'fvm dart test --reporter expanded');
  });

  test('missing provider key env var is a warning that never contains a value', () async {
    final result = await fx.validate(env: const {});
    final issue = _find(
      result,
      severity: IssueSeverity.warning,
      fileSuffix: 'machine.yaml',
      keyPath: 'providers.claude.keyEnv',
    );
    expect(issue, isNotNull, reason: result.format());
    expect(issue!.message, contains('GANTRY_TEST_CLAUDE_KEY'));
    expect(result.hasErrors, isFalse);
  });

  test('built-in stacks parse', () {
    final stacks = builtinStacks();
    expect(stacks['flutter']!.gateLevels, {'static', 'unit', 'integration'});
    expect(stacks['vite-react']!.writeExtensions, ['.ts', '.tsx', '.css', '.html', '.webmanifest', '.json', '.svg']);
    expect(stacks['node-lab']!.gates, isEmpty);
    expect(stacks['dart']!.envPatterns, isNot(contains('No connected devices')));
  });

  test('durations parse', () {
    expect(parseDuration('6h'), const Duration(hours: 6));
    expect(parseDuration('90m'), const Duration(minutes: 90));
    expect(parseDuration('30s'), const Duration(seconds: 30));
    expect(parseDuration('1h30m'), const Duration(minutes: 90));
    expect(parseDuration('abc'), isNull);
    expect(parseDuration('6 hours'), isNull);
    expect(formatDuration(const Duration(hours: 6)), '6h');
  });

  group('routing.fallback and rescue', () {
    test('a valid chain parses in order and stays out of the role map', () async {
      fx.writeRun(_run(extra: '  fallback:\n    implement: ["claude:m1", "claude:m2"]\n'));
      final result = await fx.validate();
      expect(result.hasErrors, isFalse, reason: result.format());
      final bundle = await fx.load();
      expect(bundle.run.fallback['implement']!.map((r) => r.label).toList(), ['claude:m1', 'claude:m2']);
      expect(bundle.run.fallback['implement']!.first.role, 'implement');
      expect(bundle.run.routing.containsKey('fallback'), isFalse);
      expect(bundle.run.routing.keys, ['default']);
    });

    test('a fallback route with a provider missing from machine.yaml is an error', () async {
      fx.writeRun(_run(extra: '  fallback:\n    implement: ["claude:m1", "openai:gpt-6"]\n'));
      final result = await fx.validate();
      expect(
        _find(result, fileSuffix: 'hello.run.yaml', keyPath: 'routing.fallback.implement', contains: 'openai'),
        isNotNull,
        reason: result.format(),
      );
      await expectLater(fx.load(), throwsA(isA<ConfigException>()));
    });

    test('a fallback list for an unknown role is a warning, not an error', () async {
      fx.writeRun(_run(extra: '  fallback:\n    bogus: ["claude:m1"]\n'));
      final result = await fx.validate();
      expect(
        result.warnings.where((i) => i.keyPath.startsWith('routing.fallback.bogus')),
        isNotEmpty,
        reason: result.format(),
      );
      expect(result.errors.where((i) => i.keyPath.startsWith('routing.fallback.bogus')), isEmpty, reason: result.format());
      expect(result.hasErrors, isFalse, reason: result.format());
      final bundle = await fx.load();
      expect(bundle.run.fallback.containsKey('bogus'), isFalse);
    });

    test('fallbackFor inherits the default list only with the default route', () async {
      fx.writeRun(_run(
        extra: '  review: "claude:rev"\n'
            '  fallback:\n'
            '    default: ["claude:d1", "claude:d2"]\n'
            '    triage: ["claude:t1"]\n',
      ));
      final bundle = await fx.load();
      final run = bundle.run;
      expect(run.fallbackFor('implement').map((r) => r.label).toList(), ['claude:d1', 'claude:d2']);
      expect(run.fallbackFor('review'), isEmpty);
      expect(run.fallbackFor('triage').map((r) => r.label).toList(), ['claude:t1']);
      expect(run.fallbackFor('default').map((r) => r.label).toList(), ['claude:d1', 'claude:d2']);
    });

    test('ImplementSpec.rescue defaults to auto', () async {
      expect(const ImplementSpec(0).rescue, kRescueAuto);
      final bundle = await fx.load();
      expect(bundle.run.stepsOf<ImplementSpec>().single.rescue, kRescueAuto);
    });

    test('rescue: ask validates with a deprecation warning and behaves as auto', () async {
      fx.writeRun(_run(steps: _rescueSteps('      rescue: ask\n')));
      final result = await fx.validate();
      expect(result.hasErrors, isFalse, reason: result.format());
      final warning = _find(
        result,
        severity: IssueSeverity.warning,
        fileSuffix: 'hello.run.yaml',
        keyPath: 'steps[0].implement.rescue',
        contains: 'deprecated',
      );
      expect(warning, isNotNull, reason: result.format());
      expect(warning!.message, contains('auto'));
      final bundle = await fx.load();
      expect(bundle.run.stepsOf<ImplementSpec>().single.rescue, kRescueAuto);
    });

    test('rescue: off is kept', () async {
      fx.writeRun(_run(steps: _rescueSteps('      rescue: off\n')));
      final result = await fx.validate();
      expect(result.hasErrors, isFalse, reason: result.format());
      final bundle = await fx.load();
      expect(bundle.run.stepsOf<ImplementSpec>().single.rescue, kRescueOff);
    });

    test('an existing run file without fallback validates unchanged', () async {
      final result = await fx.validate();
      expect(result.hasErrors, isFalse, reason: result.format());
      expect(result.issues.where((i) => i.keyPath.contains('fallback')), isEmpty, reason: result.format());
      expect(result.issues.where((i) => i.keyPath.contains('rescue')), isEmpty, reason: result.format());
      final bundle = await fx.load();
      expect(bundle.run.fallback, isEmpty);
      expect(bundle.run.fallbackFor('implement'), isEmpty);
    });
  });

  group('decisions', () {
    test('run decisions parse', () async {
      fx.writeRun(_run(extra: _decisionsYaml));
      final result = await fx.validate();
      expect(result.hasErrors, isFalse, reason: result.format());
      final bundle = await fx.load();
      expect(bundle.run.decisions.map((d) => d.id), ['d1', 'd2']);
      expect(bundle.run.decisions.first.text, 'Keep the API stable.');
      expect(bundle.run.decisionIds, {'d1', 'd2'});
    });

    test('duplicate and invalid run decision ids are errors', () async {
      fx.writeRun(_run(extra: '''
decisions:
  - {id: d1, text: First.}
  - {id: d1, text: Again.}
  - {id: D3, text: Upper case.}
'''));
      final result = await fx.validate();
      expect(
        _find(result, fileSuffix: 'hello.run.yaml', keyPath: 'decisions[1].id', contains: 'duplicate'),
        isNotNull,
        reason: result.format(),
      );
      expect(_find(result, fileSuffix: 'hello.run.yaml', keyPath: 'decisions[2].id'), isNotNull, reason: result.format());
    });

    test('plan decisions and covers parse; a stale covers id blocks loading; duplicate plan ids are errors', () async {
      fx.writeRun(_run(extra: _decisionsYaml));
      fx.writePlan('''
{
  "gantry": 0,
  "name": "Hello greet",
  "decisions": [{"id": "p1", "text": "Plain functions."}],
  "workPackages": [
    {"index": 1, "title": "Greet", "files": ["hello_pkg/lib/greet.dart"], "covers": ["p1", "d1", "ghost"]}
  ]
}
''');
      final result = await fx.validate();
      expect(
        _find(result, fileSuffix: 'hello.plan.json', keyPath: 'workPackages[0].covers[2]', contains: 'ghost'),
        isNotNull,
        reason: result.format(),
      );
      expect(
        _find(
          result,
          severity: IssueSeverity.warning,
          fileSuffix: 'hello.plan.json',
          keyPath: 'decisions',
          contains: '"d2"',
        ),
        isNotNull,
        reason: result.format(),
      );
      final decisionIssues = ValidationResult(_decisionIssues(result));
      expect(decisionIssues.errors, hasLength(1), reason: result.format());
      expect(decisionIssues.warnings, hasLength(1), reason: result.format());
      await expectLater(fx.load(), throwsA(isA<ConfigException>()));

      fx.writePlan('''
{
  "gantry": 0,
  "name": "Hello greet",
  "decisions": [{"id": "p1", "text": "Plain functions."}],
  "workPackages": [
    {"index": 1, "title": "Greet", "files": ["hello_pkg/lib/greet.dart"], "covers": ["p1", "d1", "d2"]}
  ]
}
''');
      final bundle = await fx.load();
      final plan = bundle.plan!;
      expect(plan.decisions.single.id, 'p1');
      expect(plan.decisions.single.source, 'plan');
      expect(plan.workPackages.single.covers, ['p1', 'd1', 'd2']);
      expect(plan.workPackages.single.withIndex(4).covers, ['p1', 'd1', 'd2']);
      expect(_decisionIssues(bundle.validation), isEmpty, reason: bundle.validation.format());

      fx.writePlan('''
{
  "gantry": 0,
  "name": "Hello greet",
  "decisions": [{"id": "p1", "text": "A."}, {"id": "p1", "text": "B."}],
  "workPackages": [{"index": 1, "title": "Greet", "files": ["hello_pkg/lib/greet.dart"]}]
}
''');
      final dup = await fx.validate();
      expect(_find(dup, fileSuffix: 'hello.plan.json', keyPath: 'decisions[1].id'), isNotNull, reason: dup.format());
    });

    test('full coverage produces no issue', () {
      const plan = PlanConfig(
        file: 'x.plan.json',
        name: 'x',
        workPackages: [PlanWorkPackage(index: 1, title: 'a', covers: ['d1'])],
      );
      final issues = <ValidationIssue>[];
      PlanConfig.validateDecisionCoverage(plan, const [RunDecision(id: 'd1', text: 'x')], issues);
      expect(issues, isEmpty);
    });
  });

  group('decision granularity', () {
    test('sentence counting and the bundle heuristic', () {
      expect(decisionSentenceCount(''), 0);
      expect(decisionSentenceCount('Keep the API stable.'), 1);
      expect(decisionSentenceCount('Use tokens. Cache them'), 2);
      expect(decisionSentenceCount('Use tokens. Cache them. Expire hourly.'), 3);
      expect(decisionBundlesRules('Use tokens. Cache them.'), isFalse);
      expect(decisionBundlesRules('Use tokens. Cache them. Expire hourly.'), isTrue);
      expect(_longDecisionText.length, greaterThan(kDecisionBundleMaxChars));
      expect(decisionBundlesRules(_longDecisionText), isTrue);
    });

    test('a deliverable decision over 300 chars warns, never errors', () async {
      fx.writeRun(_run(extra: '''
decisions:
  - {id: big, text: "$_longDecisionText"}
'''));
      final result = await fx.validate();
      expect(result.hasErrors, isFalse, reason: result.format());
      expect(
        _find(
          result,
          severity: IssueSeverity.warning,
          fileSuffix: 'hello.run.yaml',
          keyPath: 'decisions[0].text',
          contains: 'decision big bundles several rules; one testable rule per decision gives clearer coverage',
        ),
        isNotNull,
        reason: result.format(),
      );
    });

    test('a deliverable decision with more than two sentences warns; two sentences do not', () async {
      fx.writeRun(_run(extra: '''
decisions:
  - {id: purge, text: "Use tokens. Cache them. Expire hourly."}
  - {id: two, text: "Use tokens. Cache them."}
'''));
      final result = await fx.validate();
      expect(
        _find(
          result,
          severity: IssueSeverity.warning,
          fileSuffix: 'hello.run.yaml',
          keyPath: 'decisions[0].text',
          contains: 'bundles several rules',
        ),
        isNotNull,
        reason: result.format(),
      );
      expect(
        _find(
          result,
          severity: IssueSeverity.warning,
          fileSuffix: 'hello.run.yaml',
          keyPath: 'decisions[1].text',
          contains: 'bundles several rules',
        ),
        isNull,
        reason: result.format(),
      );
    });

    test('constraints are exempt from the granularity warning', () async {
      fx.writeRun(_run(extra: '''
decisions:
  - {id: d1, text: Keep the API stable.}
  - {id: stable, kind: constraint, text: "No new packages. No manifest edits. No CLI changes. $_longDecisionText"}
'''));
      final result = await fx.validate();
      expect(result.hasErrors, isFalse, reason: result.format());
      expect(_bundleIssues(result), isEmpty, reason: result.format());
    });

    test('plan decisions are checked too', () async {
      fx.writePlan('''
{
  "gantry": 0,
  "name": "Hello greet",
  "decisions": [{"id": "tests", "text": "Test the greeting. Test the farewell. Test the errors."}],
  "workPackages": [
    {"index": 1, "title": "Greet", "files": ["hello_pkg/lib/greet.dart"], "covers": ["tests"]}
  ]
}
''');
      final result = await fx.validate();
      expect(result.hasErrors, isFalse, reason: result.format());
      expect(
        _find(
          result,
          severity: IssueSeverity.warning,
          fileSuffix: 'hello.plan.json',
          keyPath: 'decisions[0].text',
          contains: 'decision tests bundles several rules',
        ),
        isNotNull,
        reason: result.format(),
      );
    });
  });

  group('decision kinds', () {
    test('kind parses from run file and plan; deliverable is the default', () async {
      fx.writeRun(_run(extra: _constraintDecisionsYaml));
      fx.writePlan('''
{
  "gantry": 0,
  "name": "Hello greet",
  "decisions": [{"id": "p1", "text": "Plain functions.", "kind": "constraint"}, {"id": "p2", "text": "Greet."}],
  "workPackages": [
    {"index": 1, "title": "Greet", "files": ["hello_pkg/lib/greet.dart"], "covers": ["d1", "p2"]}
  ]
}
''');
      final result = await fx.validate();
      expect(result.hasErrors, isFalse, reason: result.format());
      expect(result.warnings.where((i) => i.keyPath.endsWith('.kind')), isEmpty, reason: result.format());
      final bundle = await fx.load();
      expect(bundle.run.decisions.first.kind, kDecisionKindDeliverable);
      expect(bundle.run.decisions.first.isConstraint, isFalse);
      expect(bundle.run.decisions.last.kind, kDecisionKindConstraint);
      expect(bundle.run.decisions.last.isConstraint, isTrue);
      expect(bundle.plan!.decisions.first.isConstraint, isTrue);
      expect(bundle.plan!.decisions.last.isConstraint, isFalse);
    });

    test('an unknown kind is an error', () async {
      fx.writeRun(_run(extra: '''
decisions:
  - {id: d1, text: Keep it., kind: wish}
'''));
      final result = await fx.validate();
      expect(
        _find(result, fileSuffix: 'hello.run.yaml', keyPath: 'decisions[0].kind', contains: 'wish'),
        isNotNull,
        reason: result.format(),
      );
    });

    test('validate does not report a constraint as uncovered', () async {
      fx.writeRun(_run(extra: _constraintDecisionsYaml));
      fx.writePlan(_coveringPlan('"d1"'));
      final result = await fx.validate();
      expect(result.hasErrors, isFalse, reason: result.format());
      expect(_decisionIssues(result), isEmpty, reason: result.format());

      fx.writePlan(_coveringPlan(''));
      final uncovered = await fx.validate();
      final issues = _decisionIssues(uncovered);
      expect(issues, hasLength(1), reason: uncovered.format());
      expect(issues.single.message, contains('"d1"'));
    });

    test('a constraint in covers is accepted silently', () {
      const plan = PlanConfig(
        file: 'x.plan.json',
        name: 'x',
        workPackages: [PlanWorkPackage(index: 1, title: 'a', covers: ['d1', 'c1'])],
      );
      final issues = <ValidationIssue>[];
      PlanConfig.validateDecisionCoverage(plan, const [
        RunDecision(id: 'd1', text: 'x'),
        RunDecision(id: 'c1', text: 'y', kind: kDecisionKindConstraint),
      ], issues);
      expect(issues, isEmpty);
    });

    test('derive coverage requires only deliverables', () {
      const decisions = [
        RunDecision(id: 'd1', text: 'x'),
        RunDecision(id: 'noext', text: 'no ext', kind: kDecisionKindConstraint),
        RunDecision(id: 'a1', text: 'answer', source: 'r1.e1'),
      ];
      final required = DecisionCoverage.requiredDecisions(decisions);
      expect(required.map((d) => d.id), ['d1']);
      const plan = PlanConfig(
        file: 'derived.plan.json',
        name: 'x',
        workPackages: [PlanWorkPackage(index: 1, title: 'a', covers: ['d1'])],
      );
      final coverage = DecisionCoverage.compute(plan, required);
      expect(coverage.complete, isTrue);
      expect(coverage.uncovered, isEmpty);
    });

    test('review coverage rows skip constraints', () {
      final normalized = ReviewCoverageRow.normalize(const [
        ReviewCoverageRow(decisionId: 'noext', status: 'uncovered'),
      ], const [
        RunDecision(id: 'd1', text: 'x'),
        RunDecision(id: 'noext', text: 'no ext', kind: kDecisionKindConstraint),
        RunDecision(id: 'a1', text: 'answer', source: 'r1.e1'),
      ]);
      expect(normalized.rows.map((r) => r.decisionId), ['d1']);
      expect(normalized.notes.where((n) => n.contains('unknown')), isEmpty);
    });

    test('the decision block renders constraints with a marker', () {
      final block = renderDecisionBlock(const [
        RunDecision(id: 'd1', text: 'Keep it.'),
        RunDecision(id: 'noext', text: 'No new extensions.', kind: kDecisionKindConstraint),
      ]);
      expect(block, contains('- [d1] Keep it.\n'));
      expect(block, contains('- [noext] No new extensions. (constraint)'));
    });

    test('json round trip keeps the kind and omits the default', () {
      const deliverable = RunDecision(id: 'd1', text: 'x');
      const constraint = RunDecision(id: 'c1', text: 'y', kind: kDecisionKindConstraint);
      expect(deliverable.toJson().containsKey('kind'), isFalse);
      expect(constraint.toJson()['kind'], 'constraint');
      expect(RunDecision.fromJson(Map<String, dynamic>.from(constraint.toJson())).isConstraint, isTrue);
      expect(RunDecision.fromJson(const {'id': 'd2', 'text': 'z', 'kind': 'bogus'}).kind, kDecisionKindDeliverable);
    });
  });

  group('model profiles reach the provider', () {
    test('an exact-route watchdog gets its own provider instance and route', () {
      final built = buildProviders(_lyceumMachine, const {'GANTRY_TEST_LYCEUM_KEY': 'test-key-not-real'});
      final routeKey = routeProviderKey('lyceum', 'quiet');
      expect(built.warnings, isEmpty);
      expect(built.providers.keys, containsAll(['lyceum', routeKey]));
      final routed = built.providers[routeKey] as OpenAiCompatibleProvider;
      expect(routed.watchdog, isNotNull);
      expect(routed.watchdog!.enabled, isFalse);
      expect((built.providers['lyceum'] as OpenAiCompatibleProvider).watchdog, isNull);

      final quiet = RunStageResolver(
        const {'default': RouteSpec(role: 'default', providerId: 'lyceum', model: 'quiet')},
        _lyceumMachine,
      );
      expect(quiet.configFor('implement').providerId, routeKey);
      final fast = RunStageResolver(
        const {'default': RouteSpec(role: 'default', providerId: 'lyceum', model: 'fast')},
        _lyceumMachine,
      );
      expect(fast.configFor('implement').providerId, 'lyceum');
    });

    test('derive skeleton calls through the implement runner send the derive_skeleton extraBody', () async {
      final resolver = RunStageResolver(
        const {'default': RouteSpec(role: 'default', providerId: 'lyceum', model: 'fast')},
        _lyceumMachine,
      );
      final fixed = FixedRoleResolver(resolver, 'implement');
      final skeleton = await fixed.resolve(kDeriveSkeletonBudgetRole);
      expect(skeleton.extraBody, containsPair('top_p', 0.5));
      expect(skeleton.extraBody, containsPair('temperature', 0.1));
      final implement = await fixed.resolve('implement');
      expect(implement.extraBody, containsPair('temperature', 0.1));
      expect(implement.extraBody!.containsKey('top_p'), isFalse);
    });
  });

  group('validate checks decision coverage', () {
    test('an unknown covers id is an error', () async {
      fx.writeRun(_run(extra: _decisionsYaml));
      fx.writePlan(_coveringPlan('"d1", "d2", "nope"'));
      final result = await fx.validate();
      expect(result.hasErrors, isTrue, reason: result.format());
      final issue = _find(
        result,
        fileSuffix: 'hello.plan.json',
        keyPath: 'workPackages[0].covers[2]',
        contains: 'unknown decision id "nope"',
      );
      expect(issue, isNotNull, reason: result.format());
      expect(result.errors, hasLength(1), reason: result.format());
    });

    test('an uncovered decision is a warning, not an error', () async {
      fx.writeRun(_run(extra: _decisionsYaml));
      fx.writePlan(_coveringPlan('"d1"'));
      final result = await fx.validate();
      expect(result.hasErrors, isFalse, reason: result.format());
      expect(
        _find(
          result,
          severity: IssueSeverity.warning,
          fileSuffix: 'hello.plan.json',
          keyPath: 'decisions',
          contains: 'decision "d2" is covered by no work package',
        ),
        isNotNull,
        reason: result.format(),
      );
      expect(_decisionIssues(result), hasLength(1), reason: result.format());
    });

    test('no decisions produce no coverage issue', () async {
      fx.writePlan(_coveringPlan(''));
      final result = await fx.validate();
      expect(result.hasErrors, isFalse, reason: result.format());
      expect(_decisionIssues(result), isEmpty, reason: result.format());
    });
  });

  group('review options', () {
    test('failOn and fixRounds defaults and explicit values', () async {
      fx.writeRun(_run(steps: '''
steps:
  - implement: {}
  - review: {}
  - review:
      failOn: [blocker]
      fixRounds: 0
  - report
'''));
      final result = await fx.validate();
      expect(result.hasErrors, isFalse, reason: result.format());
      final bundle = await fx.load();
      final reviews = bundle.run.stepsOf<ReviewSpec>().toList();
      expect(reviews.first.failOn, ['blocker', 'major']);
      expect(reviews.first.fixRounds, 1);
      expect(reviews.first.failsOn('major'), isTrue);
      expect(reviews.first.failsOn('minor'), isFalse);
      expect(reviews.last.failOn, ['blocker']);
      expect(reviews.last.fixRounds, 0);
      expect(const ReviewSpec(0).failOn, kDefaultReviewFailOn);
    });

    test('unknown failOn severity and negative fixRounds are errors', () async {
      fx.writeRun(_run(steps: '''
steps:
  - implement: {}
  - review:
      failOn: [nit]
      fixRounds: -1
  - report
'''));
      final result = await fx.validate();
      expect(_find(result, fileSuffix: 'hello.run.yaml', keyPath: 'steps[1].review.failOn[0]'), isNotNull, reason: result.format());
      expect(_find(result, fileSuffix: 'hello.run.yaml', keyPath: 'steps[1].review.fixRounds'), isNotNull, reason: result.format());
    });
  });

  group('cost fuse', () {
    test('10x_estimate is the default, 150usd an absolute cap', () async {
      fx.writeRun(_run(extra: 'stopRules: {costFuse: 150usd}\n'));
      final bundle = await fx.load();
      final fuse = bundle.run.stopRules.costFuse;
      expect(fuse.isUsd, isTrue);
      expect(fuse.value, 150);
      expect(fuse.label, '150usd');
      expect(fuse.limitUsd(1), 150);
      expect(bundle.run.stopRules.costFuseMultiple, kDefaultCostFuseMultiple);

      fx.writeRun(_run(extra: 'stopRules: {costFuse: 3x_estimate}\n'));
      final three = await fx.load();
      expect(three.run.stopRules.costFuse, const CostFuse.multiple(3));
      expect(three.run.stopRules.costFuseMultiple, 3);
    });

    test('parse forms and an invalid value', () async {
      expect(CostFuse.tryParse('10x_estimate'), kDefaultCostFuse);
      expect(CostFuse.tryParse('2.5x'), const CostFuse.multiple(2.5));
      expect(CostFuse.tryParse(4), const CostFuse.multiple(4));
      expect(CostFuse.tryParse('12.5USD'), const CostFuse.usd(12.5));
      expect(CostFuse.tryParse('0usd'), isNull);
      expect(CostFuse.tryParse('0.5x'), isNull);
      expect(CostFuse.tryParse('lots'), isNull);
      expect(kDefaultCostFuse.label, '10x_estimate');

      fx.writeRun(_run(extra: 'stopRules: {costFuse: lots}\n'));
      final result = await fx.validate();
      expect(_find(result, fileSuffix: 'hello.run.yaml', keyPath: 'stopRules.costFuse'), isNotNull, reason: result.format());
    });
  });

  group('run state', () {
    test('answer decisions are appended, persisted and restored on resume', () {
      final state = RunState.fresh(runId: 'r1', decisions: const [RunDecision(id: 'd1', text: 'Keep it.')]);
      final question = 'Q' * 200;
      final first = state.recordAnswerDecision(
        escalationClass: EscalationClass.reviewRed,
        escalationId: 'r1.e1',
        question: question,
        optionId: 'accept',
        text: 'fine as is',
      );
      expect(first!.id, 'a1');
      expect(first.text, 'review_red: ${'Q' * 160} -> accept: fine as is');
      expect(first.source, 'r1.e1');
      expect(
        state.recordAnswerDecision(
          escalationClass: EscalationClass.reviewRed,
          escalationId: 'r1.e1',
          question: question,
          optionId: 'accept',
          text: 'fine as is',
        ),
        same(first),
      );
      expect(
        state.recordAnswerDecision(
          escalationClass: EscalationClass.costFuse,
          escalationId: 'r1.e2',
          question: 'q',
          optionId: 'continue',
          text: '  ',
        ),
        isNull,
      );
      expect(state.decisions, hasLength(2));

      final restored = RunState.fromJson(
        Map<String, dynamic>.from(jsonDecode(jsonEncode(state.toJson())) as Map),
      );
      expect(restored.decisions.map((d) => d.id), ['d1', 'a1']);
      expect(restored.decisions.last.source, 'r1.e1');
      expect(restored.decisions.last.text, first.text);

      final second = restored.recordAnswerDecision(
        escalationClass: EscalationClass.callFailure,
        escalationId: 'r1.e3',
        question: 'The call failed.',
        optionId: 'reroute',
        text: 'claude:claude-opus-5-5',
      );
      expect(second!.id, 'a2');
      expect(
        restored.mergedDecisions(const [RunDecision(id: 'd1', text: 'Keep it.'), RunDecision(id: 'd2', text: 'New.')]).map(
          (d) => d.id,
        ),
        ['d1', 'd2', 'a1', 'a2'],
      );

      final seeded = RunState.fresh(runId: 'r2');
      seeded.recordAnswerDecision(
        escalationClass: EscalationClass.other,
        escalationId: 'r2.e1',
        question: 'q',
        text: 'free',
      );
      seeded.seedDecisions(const [RunDecision(id: 'd1', text: 'x')]);
      expect(seeded.decisions.map((d) => d.id), ['d1', 'a1']);
      expect(seeded.decisions.last.text, 'other: q -> (free text): free');
    });

    test('answer decisions are constraints and stay constraints after resume', () {
      final state = RunState.fresh(runId: 'r4', decisions: const [RunDecision(id: 'd1', text: 'Keep it.')]);
      final answer = state.recordAnswerDecision(
        escalationClass: EscalationClass.other,
        escalationId: 'r4.e1',
        question: 'q',
        optionId: 'proceed',
        text: 'go on',
      );
      expect(answer!.kind, kDecisionKindConstraint);
      expect(answer.isConstraint, isTrue);
      expect(state.decisions.first.isConstraint, isFalse);
      final restored = RunState.fromJson(
        Map<String, dynamic>.from(jsonDecode(jsonEncode(state.toJson())) as Map),
      );
      expect(restored.decisions.last.kind, kDecisionKindConstraint);
      expect(restored.decisions.first.kind, kDecisionKindDeliverable);
      expect(DecisionCoverage.requiredDecisions(restored.decisions).map((d) => d.id), ['d1']);
    });

    test('needs_changes is a terminal status with serialization', () {
      expect(RunStatus.needsChanges.jsonName, 'needs_changes');
      expect(RunStatus.fromJson('needs_changes'), RunStatus.needsChanges);
      expect(RunStatus.needsChanges.isTerminal, isTrue);
      expect(RunStatus.fromJson('bogus'), RunStatus.interrupted);
      final state = RunState.fresh(runId: 'r3')..status = RunStatus.needsChanges;
      expect(RunState.fromJson(state.toJson()).status, RunStatus.needsChanges);
    });
  });

  test('call_failure and review_red escalation classes exist with their options', () {
    expect(kEscalationClasses, containsAll(['call_failure', 'review_red', 'cost_fuse', 'other']));
    expect(kCallFailureOptions.map((o) => o.id), ['retry', 'reroute', 'abort']);
    expect(kReviewRedOptions.map((o) => o.id), ['fix', 'accept', 'stop']);
  });
}
