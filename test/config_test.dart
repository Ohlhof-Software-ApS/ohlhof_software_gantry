import 'dart:io';

import 'package:ohlhof_software_gantry/gantry.dart';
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

String _run({String steps = _defaultSteps, bool withGantry = true, String route = 'claude:claude-opus-5-5'}) => '''
${withGantry ? 'gantry: 0' : ''}
run: hello
intent: Add a greet function.
workspace: hello
plan: ../plans/hello.plan.json
routing:
  default: "$route"
$steps''';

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
    expect(bundle.run.stopRules.costFuseMultiple, 3);
    expect(bundle.plan!.workPackages.single.title, 'Greet');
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
    expect(stacks['vite-react']!.writeExtensions, ['.ts', '.tsx', '.css']);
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
}
