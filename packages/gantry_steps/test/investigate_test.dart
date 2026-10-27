import 'dart:convert';
import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_kernel/gantry_platform_kernel.dart';
import 'package:gantry_steps/gantry_steps.dart';
import 'package:ohlhof_software_ai_core/routing.dart' show StageRunner;
import 'package:test/test.dart';

import 'support/fake_provider.dart';

/// The examples/hello config root, resolved from the repo root or from inside packages/gantry_steps.
final String helloRoot = Directory('examples/hello').existsSync() ? 'examples/hello' : '../../examples/hello';

String _machine(String home) =>
    '''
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
    repo: /tmp/gantry-investigate-test.git
    stack: dart
    scopes:
      write: [lib, test]
manualFiles: [pubspec.yaml]
''';

String _run({int maxRounds = 4, String extra = ''}) =>
    '''
gantry: 0
run: investigate test
intent: Add a greeting function.
workspace: hello
routing:
  default: "claude:claude-opus-5-5"
steps:
  - investigate:
      question: Where would a greeting live?
      scope: [hello_pkg/lib, hello_pkg/test]
      maxRounds: $maxRounds
$extra  - report
''';

const _captureStep = '  - capture:\n      command: ./tool/shot.sh\n';

const Map<String, Object?> _emptyDossier = {
  'files': <Object?>[],
  'factsRelied': <Object?>[],
  'openQuestions': <Object?>[],
  'risks': <Object?>[],
  'unmeasured': <Object?>[],
};

Map<String, Object?> _req(
  String tool, {
  String path = '',
  int from = 0,
  int to = 0,
  String pattern = '',
  String scope = '',
  String symbol = '',
}) => {
  'tool': tool,
  'path': path,
  'fromLine': from,
  'toLine': to,
  'pattern': pattern,
  'scope': scope,
  'symbol': symbol,
  'why': 'test',
};

Map<String, Object?> _round(List<Map<String, Object?>> requests) => {
  'requests': requests,
  'notes': 'looking',
  'done': 0,
  'dossier': _emptyDossier,
};

Map<String, Object?> _done({List<Map<String, Object?>> unmeasured = const []}) => {
  'requests': <Object?>[],
  'notes': 'done',
  'done': 1,
  'dossier': {
    'files': [
      {'path': 'hello_pkg/lib/src/hello.dart', 'why': 'neighbour of the new feature', 'relevance': 'high'},
      {'path': 'hello_pkg/bin/main.dart', 'why': 'outside', 'relevance': 'low'},
    ],
    'factsRelied': [
      {'text': 'hello() returns hello', 'source': 'hello_pkg/lib/src/hello.dart:2', 'grade': 'measured'},
      {'text': 'tests use package:test', 'source': '', 'grade': 'measured'},
    ],
    'openQuestions': ['Name of the function?'],
    'risks': <Object?>[],
    'unmeasured': unmeasured,
  },
};

/// A legacy item without classification fields (defaults: dependent, uncovered).
const _unmeasured = [
  {
    'behaviour': 'the greeting API returns 429 when called twice a second',
    'system': 'greet.example.com',
    'suggestedCapture': 'curl twice and record the responses',
  },
];

const _covered = [
  {
    'behaviour': 'the upstream sends email addresses in the payload',
    'system': 'campus.example.com',
    'suggestedCapture': 'record one response',
    'dependsOnAnswer': false,
    'coveredBy': 'design',
    'reason': 'emails are redacted unconditionally',
  },
  {
    'behaviour': 'the campus API paginates at 50 items',
    'system': 'campus.example.com',
    'suggestedCapture': 'curl page 2',
    'dependsOnAnswer': true,
    'coveredBy': 'decision',
    'reason': 'decision d2 fixes the page size',
  },
  {
    'behaviour': 'the production disk has free space',
    'system': 'deploy server',
    'suggestedCapture': 'df -h',
    'dependsOnAnswer': 'false',
    'coveredBy': 'none',
    'reason': 'no code reads the disk',
  },
];

const _mixed = [
  {
    'behaviour': 'the campus API returns rooms as a nested list',
    'system': 'campus.example.com',
    'suggestedCapture': 'record one rooms response',
    'dependsOnAnswer': true,
    'coveredBy': 'none',
    'reason': 'the parser depends on the shape',
  },
  {
    'behaviour': 'the upstream sends email addresses in the payload',
    'system': 'campus.example.com',
    'suggestedCapture': 'record one response',
    'dependsOnAnswer': false,
    'coveredBy': 'design',
    'reason': 'emails are redacted unconditionally',
  },
];

class _Fx {
  _Fx(this.root);

  final String root;

  String get home => '$root/home';

  void write(String rel, String content) {
    final f = File('$root/$rel');
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(content);
  }

  Future<ConfigBundle> load({int maxRounds = 4, String extra = ''}) {
    write('config/machine/machine.yaml', _machine(home));
    write('config/workspaces/hello/workspace.yaml', _workspace);
    write('config/workspaces/hello/runs/i.run.yaml', _run(maxRounds: maxRounds, extra: extra));
    return ConfigBundle.load(
      configRoot: '$root/config',
      runFile: '$root/config/workspaces/hello/runs/i.run.yaml',
      environment: const {},
    );
  }

  Future<StepContext> context(ConfigBundle bundle, FakeProvider provider) async {
    final folder = await RunFolder.create(home: home, workspace: 'hello', run: 'investigate test');
    final resolver = RunStageResolver(bundle.run.routing, bundle.machine);
    return StepContext(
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
  }

  InvestigateStep step(ConfigBundle bundle) =>
      InvestigateStep(bundle.run.stepsOf<InvestigateSpec>().single, projectRootOf: (p) => '$root/ws/$p');

  Map<String, dynamic> dossierJson(StepContext ctx) =>
      jsonDecode(File('${ctx.folder.path}/dossier.json').readAsStringSync()) as Map<String, dynamic>;
}

void main() {
  late Directory tmp;
  late String root;
  late _Fx fx;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_investigate_');
    root = tmp.resolveSymbolicLinksSync();
    fx = _Fx(root)
      ..write('ws/hello_pkg/pubspec.yaml', 'name: hello_pkg\n')
      ..write('ws/hello_pkg/lib/hello_pkg.dart', "/// Hello package.\nlibrary;\n\nexport 'src/hello.dart';\n")
      ..write('ws/hello_pkg/lib/src/hello.dart', "/// Says hello.\nString hello() => 'hello';\n")
      ..write(
        'ws/hello_pkg/test/hello_test.dart',
        "import 'package:test/test.dart';\n\nvoid main() {\n  test('hello', () {});\n}\n",
      )
      ..write('ws/hello_pkg/bin/main.dart', 'void main() {}\n')
      ..write('ws/hello_pkg/.env', 'SECRET=1\n');
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  test('two tool rounds, then done: dossier files, blackboard and proposals', () async {
    final bundle = await fx.load();
    final provider = FakeProvider('claude', [
      _round([_req('list', path: 'hello_pkg/lib'), _req('read', path: 'hello_pkg/lib/hello_pkg.dart')]),
      _round([
        _req('grep', pattern: 'package:test'),
        _req('read', path: 'hello_pkg/test/hello_test.dart', from: 1, to: 3),
      ]),
      _done(),
    ]);
    final ctx = await fx.context(bundle, provider);
    final outcome = await fx.step(bundle).run(ctx);

    expect(outcome.status, StepStatus.succeeded, reason: outcome.note);
    expect(provider.requests, hasLength(3));
    expect(provider.requests.first.input, contains('Where would a greeting live?'));
    expect(provider.requests.first.input, isNot(contains('FINAL ROUND')));
    final surface = provider.requests.first.contextSections.single;
    expect(surface, contains(SurfaceMap.header));
    expect(surface, contains('hello_pkg/lib/src/hello.dart'));
    expect(surface, isNot(contains('bin/main.dart')));
    expect(provider.requests[1].input, contains('1: /// Hello package.'));
    expect(provider.requests[2].input, contains('hello_pkg/test/hello_test.dart:1: import'));

    final json = fx.dossierJson(ctx);
    expect(json['stopReason'], 'done');
    expect(json['forcedFinal'], isFalse);
    expect(((json['facts'] as List)[1] as Map)['grade'], 'assumed');
    expect(File('${ctx.folder.path}/dossier.md').readAsStringSync(), contains('# Investigation dossier'));
    expect(File('${ctx.folder.path}/investigate/round_01.json').existsSync(), isTrue);

    expect((outcome.artifacts['dossier'] as Map)['files'], ['hello_pkg/lib/src/hello.dart']);
    expect(WpExecutor.dossierFiles(ctx.blackboard), ['hello_pkg/lib/src/hello.dart']);
    expect(WpExecutor.dossierSummary(ctx.blackboard), contains('hello() returns hello'));
    expect(ctx.blackboard['knowledgeProposals'] as List, hasLength(1));

    final toolEvents = ctx.folder.readEvents().where(
      (e) => e.type == RunEventType.info && e.data['tool'] != null,
    );
    expect(toolEvents, hasLength(4));
  });

  test('tools cap sizes and refuse out-of-scope paths', () {
    final caps = '$root/caps';
    void w(String rel, String content) {
      final f = File('$caps/hello_pkg/$rel');
      f.parent.createSync(recursive: true);
      f.writeAsStringSync(content);
    }

    w('lib/big.dart', List.generate(1000, (i) => '// line ${i + 1}').join('\n'));
    w('lib/wide.dart', List.generate(300, (i) => 'x' * 200).join('\n'));
    for (var i = 0; i < 350; i++) {
      w('lib/many/f_${i.toString().padLeft(3, '0')}.dart', 'const needle = 1;\n');
    }
    w('lib/src/hello.dart', "String hello() => 'hello';\n");
    w('lib/words.dart', 'final helloX = 1;\nfinal _hello = 2;\n');
    w('bin/main.dart', 'void main() {}\n');
    w('.env', 'SECRET=1\n');

    const ws = WorkspaceConfig(
      file: 'workspace.yaml',
      name: 'w',
      projects: [
        ProjectSpec(name: 'hello_pkg', repo: '/tmp/x', stack: 'dart', writeScopes: ['lib']),
      ],
    );
    final tools = InvestigateTools(
      workspace: ws,
      projectRootOf: (p) => '$caps/$p',
      scope: const ['hello_pkg/lib', 'hello_pkg/test'],
    );
    InvestigateToolResult run(Map<String, Object?> req) =>
        tools.run(InvestigateToolRequest.fromJson(Map<String, dynamic>.from(req)), 1);

    final big = run(_req('read', path: 'hello_pkg/lib/big.dart'));
    expect(big.toLine, 400);
    expect(big.text, contains('400: // line 400'));
    expect(big.text, isNot(contains('401: ')));
    expect(big.text, contains('truncated'));

    final tail = run(_req('read', path: 'hello_pkg/lib/big.dart', from: 990));
    expect(tail.fromLine, 990);
    expect(tail.toLine, 1000);
    expect(tail.text, contains('1000: // line 1000'));
    expect(tail.text, isNot(contains('truncated')));

    final wide = run(_req('read', path: 'hello_pkg/lib/wide.dart'));
    expect(wide.toLine, lessThan(300));
    expect(wide.text.length, lessThanOrEqualTo(InvestigateTools.maxResultChars));
    expect(wide.text, contains('truncated'));

    final list = run(_req('list', path: 'hello_pkg/lib/many'));
    expect(list.text, contains('350 entries'));
    expect(list.text.split('\n').where((l) => l.startsWith('- f_')), hasLength(300));
    expect(list.text, contains('more entries omitted'));

    final grep = run(_req('grep', pattern: 'needle'));
    expect(grep.text.split('\n').where((l) => l.startsWith('hello_pkg/lib/many/')), hasLength(100));
    expect(grep.text, contains('more hits omitted'));

    final refs = run(_req('refs', symbol: 'hello'));
    expect(refs.text, contains('hello_pkg/lib/src/hello.dart:1:'));
    expect(refs.text, isNot(contains('words.dart')));

    expect(run(_req('list')).text, contains('- hello_pkg/lib/'));

    for (final path in [
      'hello_pkg/bin/main.dart',
      'hello_pkg/.env',
      'hello_pkg/lib/../bin/main.dart',
      'other/lib/a.dart',
      '/etc/passwd',
    ]) {
      final r = run(_req('read', path: path));
      expect(r.refused, isTrue, reason: path);
      expect(r.text, startsWith(InvestigateTools.refusedOutsideScope), reason: path);
    }
    final outsideGrep = run(_req('grep', pattern: 'main', scope: 'hello_pkg/bin'));
    expect(outsideGrep.refused, isTrue);
    expect(run(_req('deploy')).refused, isTrue);
  });

  test('two rounds without a new file stop the loop; one forced final call', () async {
    final bundle = await fx.load(maxRounds: 6);
    final read = _req('read', path: 'hello_pkg/lib/src/hello.dart');
    final provider = FakeProvider('claude', [
      _round([read]),
      _round([read]),
      _round([read]),
      _done(),
    ]);
    final ctx = await fx.context(bundle, provider);
    final outcome = await fx.step(bundle).run(ctx);

    expect(outcome.status, StepStatus.succeeded, reason: outcome.note);
    expect(provider.requests, hasLength(4));
    expect(provider.requests.last.input, contains('FINAL ROUND'));
    final json = fx.dossierJson(ctx);
    expect(json['stopReason'], contains('no file not already read'));
    expect(json['forcedFinal'], isTrue);
    expect(ctx.folder.readEvents().any((e) => e.type == RunEventType.stopRule), isTrue);
  });

  test('the cumulative token budget stops the loop', () async {
    final bundle = await fx.load(maxRounds: 6);
    final provider = FakeProvider('claude', [
      _round([_req('read', path: 'hello_pkg/lib/src/hello.dart')]),
      _done(),
    ], inputTokens: 1000000);
    final ctx = await fx.context(bundle, provider);
    final outcome = await fx.step(bundle).run(ctx);

    expect(outcome.status, StepStatus.succeeded);
    expect(provider.requests, hasLength(2));
    expect(fx.dossierJson(ctx)['stopReason'], contains('token budget'));
  });

  test('maxRounds stops the loop', () async {
    final bundle = await fx.load(maxRounds: 1);
    final provider = FakeProvider('claude', [
      _round([_req('list', path: 'hello_pkg/lib')]),
      _done(),
    ]);
    final ctx = await fx.context(bundle, provider);
    await fx.step(bundle).run(ctx);
    expect(provider.requests, hasLength(2));
    expect(fx.dossierJson(ctx)['stopReason'], contains('maxRounds'));
  });

  test('unmeasured classification: legacy defaults, parsing and the recommendation rule', () async {
    final legacy = UnmeasuredBehaviour.fromJson({'behaviour': 'x'});
    expect(legacy.dependsOnAnswer, isTrue);
    expect(legacy.coveredBy, 'none');
    expect(legacy.escalates, isTrue);

    final design = UnmeasuredBehaviour.fromJson({'behaviour': 'x', 'dependsOnAnswer': 'false', 'coveredBy': 'DESIGN'});
    expect(design.dependsOnAnswer, isFalse);
    expect(design.coveredBy, 'design');
    expect(design.escalates, isFalse);
    expect(UnmeasuredBehaviour.fromJson({'behaviour': 'x', 'dependsOnAnswer': 1, 'coveredBy': 'magic'}).coveredBy, 'none');
    expect(UnmeasuredBehaviour.fromJson({'behaviour': 'x', 'coveredBy': 'decision'}).escalates, isFalse);
    expect(UnmeasuredBehaviour.fromJson({'behaviour': 'x', 'dependsOnAnswer': false}).escalates, isFalse);

    final plain = await fx.load();
    final spec = plain.run.stepsOf<InvestigateSpec>().single;
    expect(InvestigateStep.hasLaterCapture(plain.run, spec), isFalse);
    expect(InvestigateStep.recommendationFor(plain.run, spec), 'proceed');
    final d = Dossier.fromModel({'unmeasured': _mixed}, question: 'q');
    expect(InvestigateStep.escalationItems(d, spec, plain.run).map((u) => u.behaviour), [
      'the campus API returns rooms as a nested list',
    ]);
    expect(d.assumptions.single.coveredBy, 'design');

    final withCapture = await fx.load(extra: _captureStep);
    final spec2 = withCapture.run.stepsOf<InvestigateSpec>().single;
    expect(InvestigateStep.recommendationFor(withCapture.run, spec2), 'capture');
    expect(InvestigateStep.escalationItems(d, spec2, withCapture.run), isEmpty);
  });

  test('covered or independent unmeasured items do not escalate and are listed as assumptions', () async {
    final bundle = await fx.load();
    final provider = FakeProvider('claude', [_done(unmeasured: _covered)]);
    final ctx = await fx.context(bundle, provider);
    final outcome = await fx.step(bundle).run(ctx);

    expect(outcome.status, StepStatus.succeeded, reason: outcome.note);
    expect(ctx.escalations.list(), isEmpty);
    final json = fx.dossierJson(ctx);
    final assumptions = (json['assumptions'] as List).cast<Map>();
    expect(assumptions, hasLength(3));
    expect(assumptions.map((a) => a['coveredBy']), ['design', 'decision', 'none']);
    expect(assumptions.first['reason'], 'emails are redacted unconditionally');
    final md = File('${ctx.folder.path}/dossier.md').readAsStringSync();
    expect(md, contains('## Assumptions (not escalated)'));
    expect(md, contains('covered by design'));
    expect(((outcome.artifacts['dossier'] as Map)['assumptions'] as List), hasLength(3));
    expect(WpExecutor.dossierSummary(ctx.blackboard), contains('Assumptions (not escalated)'));
    expect(ctx.blackboard['findings'], isNull);
  });

  test('a dependent uncovered item escalates alone, recommending proceed without a capture step', () async {
    final bundle = await fx.load();
    final provider = FakeProvider('claude', [_done(unmeasured: _mixed)]);
    final ctx = await fx.context(bundle, provider);
    EscalationStore(ctx.folder).writeAnswer(
      EscalationAnswer(escalationId: '${ctx.folder.runId}.e1', optionId: 'abort', at: DateTime.now()),
    );
    final outcome = await fx.step(bundle).run(ctx);

    expect(outcome.status, StepStatus.failed);
    final escalation = ctx.escalations.list().single;
    expect(escalation.escalationClass, EscalationClass.unmeasuredExternalBehaviour);
    expect(escalation.recommendation, 'proceed');
    expect(escalation.question, contains('nested list'));
    expect(escalation.question, isNot(contains('email addresses')));
    final assumptions = (fx.dossierJson(ctx)['assumptions'] as List).cast<Map>();
    expect(assumptions.single['coveredBy'], 'design');
  });

  test('a legacy unmeasured item escalates; proceed records it as an assumption, not a finding', () async {
    final bundle = await fx.load();
    final provider = FakeProvider('claude', [_done(unmeasured: _unmeasured)]);
    final ctx = await fx.context(bundle, provider);
    EscalationStore(ctx.folder).writeAnswer(
      EscalationAnswer(escalationId: '${ctx.folder.runId}.e1', optionId: 'proceed', at: DateTime.now()),
    );
    final outcome = await fx.step(bundle).run(ctx);

    expect(outcome.status, StepStatus.succeeded, reason: outcome.note);
    final escalation = ctx.escalations.list().single;
    expect(escalation.escalationClass, EscalationClass.unmeasuredExternalBehaviour);
    expect(escalation.question, contains('curl twice and record the responses'));
    expect(escalation.options.map((o) => o.id), ['capture', 'proceed', 'abort']);
    expect(escalation.recommendation, 'proceed');

    final json = fx.dossierJson(ctx);
    expect(json['proceededAsAssumed'], isTrue);
    final facts = (json['facts'] as List).cast<Map>();
    expect(facts.any((f) => f['grade'] == 'assumed' && '${f['text']}'.contains('429')), isTrue);
    final assumptions = (json['assumptions'] as List).cast<Map>();
    expect(assumptions.single['proceeded'], isTrue);
    expect('${assumptions.single['behaviour']}', contains('429'));
    expect(ctx.blackboard['findings'], isNull);
  });

  test('unmeasured behaviour answered with capture stops the run', () async {
    final bundle = await fx.load();
    final provider = FakeProvider('claude', [_done(unmeasured: _unmeasured)]);
    final ctx = await fx.context(bundle, provider);
    EscalationStore(ctx.folder).writeAnswer(
      EscalationAnswer(escalationId: '${ctx.folder.runId}.e1', optionId: 'capture', at: DateTime.now()),
    );
    final outcome = await fx.step(bundle).run(ctx);

    expect(outcome.status, StepStatus.failed);
    expect(outcome.note, contains('capture'));
    expect(File('${ctx.folder.path}/dossier.json').existsSync(), isTrue);
    expect(WpExecutor.dossierFiles(ctx.blackboard), ['hello_pkg/lib/src/hello.dart']);
  });

  test('a later capture step means note only, no escalation', () async {
    final bundle = await fx.load(extra: _captureStep);
    final provider = FakeProvider('claude', [_done(unmeasured: _unmeasured)]);
    final ctx = await fx.context(bundle, provider);
    final outcome = await fx.step(bundle).run(ctx);

    expect(outcome.status, StepStatus.succeeded, reason: outcome.note);
    expect(ctx.escalations.list(), isEmpty);
    expect((fx.dossierJson(ctx)['notes'] as List).any((n) => '$n'.contains('capture')), isTrue);
  });

  test('the investigate step is registered', () {
    expect(const StepRegistry().create(const InvestigateSpec(0, question: 'q')), isA<InvestigateStep>());
  });

  test('the hello investigate run file validates', () async {
    final result = await ConfigBundle.validateOnly(
      configRoot: helloRoot,
      runFile: '$helloRoot/workspaces/hello/runs/hello_investigate.run.yaml',
      environment: const {'CLAUDE_API_KEY': 'x-not-real', 'GEMINI_API_KEY': 'y-not-real'},
    );
    expect(result.hasErrors, isFalse, reason: result.format());
  });
}
