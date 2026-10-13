import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ohlhof_software_ai_core/providers.dart' show kProviderKinds;
import 'package:ohlhof_software_ai_core/workspace.dart' show ShellRunner;
import 'package:ohlhof_software_gantry/gantry.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

class _FakeGit extends GitClient {
  _FakeGit(this.log, {this.pushError, this.deleteError}) : super(const ShellRunner(), const {});

  final List<String> log;
  final Object? pushError;
  final Object? deleteError;

  @override
  Future<void> push(String repoDir, String refspec) async {
    log.add('push $repoDir $refspec');
    final e = pushError;
    if (e != null) throw e;
  }

  @override
  Future<void> deleteRemoteBranch(String repoDir, String branch) async {
    log.add('delete $repoDir $branch');
    final e = deleteError;
    if (e != null) throw e;
  }
}

class _Api {
  _Api(
    this.log,
    List<String> statuses, {
    this.result = const {'status': 'passed', 'exitCode': 0, 'logTail': 'All tests passed!'},
  }) : statuses = List.of(statuses);

  final List<String> log;
  final List<String> statuses;
  final Map<String, Object?> result;
  final List<Map<String, dynamic>> triggers = [];
  final List<Map<String, String>> headers = [];

  int get polls => log.where((l) => l == 'poll').length;

  MockClient client() => MockClient((req) async {
    headers.add(req.headers);
    final path = req.url.path;
    if (req.method == 'POST' && path == '/builds') {
      log.add('trigger');
      triggers.add(Map<String, dynamic>.from(jsonDecode(req.body) as Map));
      return http.Response(jsonEncode({'buildId': 'b1'}), 200);
    }
    if (req.method == 'POST' && path == '/builds/b1/cancel') {
      log.add('cancel');
      return http.Response('{}', 200);
    }
    if (req.method == 'GET' && path == '/builds/b1') {
      log.add('poll');
      final status = statuses.length > 1 ? statuses.removeAt(0) : statuses.first;
      return http.Response(
        jsonEncode({
          'build': {
            '_id': 'b1',
            'status': status,
            'artefacts': status == 'finished'
                ? [
                    {
                      'name': 'gantry-result.json',
                      'url': 'https://api.codemagic.io/artifacts/b1/gantry-result.json',
                    },
                  ]
                : <Object?>[],
          },
        }),
        200,
      );
    }
    if (req.method == 'GET' && path == '/artifacts/b1/gantry-result.json') {
      log.add('download');
      return http.Response(jsonEncode(result), 200);
    }
    return http.Response('not found', 404);
  });
}

const _job = RunnerJob(
  runId: 'r1',
  jobId: 'gate_3_app_unit',
  project: 'app',
  branch: 'gantry/r1',
  workingDirectory: '/tmp/ws/app',
  commands: ['fvm flutter test'],
  artifacts: ['build/**'],
);

const Map<String, List<String>> _requiredKeys = {
  'machine': ['gantry', 'name', 'home'],
  'stack': ['gantry', 'stack', 'toolchain', 'manifest'],
  'workspace': ['gantry', 'workspace', 'projects'],
  'run': ['gantry', 'run', 'intent', 'workspace', 'routing', 'steps'],
  'plan': [],
};

Map<String, dynamic> _schema(String name) =>
    jsonDecode(File('schemas/$name.schema.json').readAsStringSync()) as Map<String, dynamic>;

Map<String, dynamic> _valid(String name) => switch (name) {
  'machine' => {'gantry': 0, 'name': 'm', 'home': '/tmp/h'},
  'stack' => {'gantry': 0, 'stack': 'dart', 'toolchain': 'dart', 'manifest': 'pubspec.yaml'},
  'workspace' => {
    'gantry': 0,
    'workspace': 'w',
    'projects': [
      {
        'name': 'p',
        'repo': '/tmp/p',
        'stack': 'dart',
        'scopes': {
          'write': ['lib'],
        },
      },
    ],
  },
  'run' => {
    'gantry': 0,
    'run': 'r',
    'intent': 'i',
    'workspace': 'w',
    'routing': {'default': 'claude:m'},
    'steps': ['report'],
  },
  _ => <String, dynamic>{'gantry': 0},
};

List<ValidationIssue> _parse(String name, Map<String, dynamic> map) {
  final issues = <ValidationIssue>[];
  switch (name) {
    case 'machine':
      MachineConfig.fromMap(map, 'machine.yaml', issues);
    case 'stack':
      StackProfile.fromMap(map, 'dart.stack.yaml', issues);
    case 'workspace':
      WorkspaceConfig.fromMap(map, 'workspace.yaml', issues);
    case 'run':
      RunConfig.fromMap(map, 'r.run.yaml', issues);
    default:
      PlanConfig.fromMap(map, 'p.plan.json', issues);
  }
  return issues;
}

void main() {
  group('CodemagicRunner', () {
    late Directory tmp;
    late String home;
    late DateTime clock;
    late DateTime start;
    late List<String> log;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('gantry_codemagic_');
      home = '${tmp.path}/home';
      Directory('$home/runs/r1').createSync(recursive: true);
      clock = DateTime.utc(2030);
      start = clock;
      log = [];
    });

    tearDown(() => tmp.deleteSync(recursive: true));

    CodemagicRunner make(
      _Api api,
      _FakeGit git, {
      String publicUrl = '',
      Duration? maxWait,
      Future<void> Function(Duration)? sleep,
    }) => CodemagicRunner(
      id: 'mac',
      client: CodemagicClient(httpClient: api.client(), token: 'cm-token-123'),
      git: git,
      repoDirOf: (p) => '/repos/$p',
      codemagicOf: (p) => p == 'app' ? const CodemagicSpec(appId: 'app-1', workflow: 'gantry-gate') : null,
      home: home,
      allowlist: CommandAllowlist(stackCommands: {'fvm flutter test'}),
      publicUrl: publicUrl,
      maxWait: maxWait,
      now: () => clock,
      sleep:
          sleep ??
          (d) async {
            clock = clock.add(d);
          },
      log: (_) {},
    );

    test(
      'polling fallback: run branch pushed before the trigger, artifacts downloaded, branch deleted after',
      () async {
        final api = _Api(log, ['building', 'finished']);
        final runner = make(api, _FakeGit(log));
        final result = await runner.run(_job, CancelToken());

        expect(result.status, RunnerStatus.passed, reason: result.log);
        expect(result.exitCode, 0);
        expect(log, [
          'push /repos/app gantry/r1:refs/heads/gantry/r1',
          'trigger',
          'poll',
          'poll',
          'download',
          'delete /repos/app gantry/r1',
        ]);
        expect(clock.difference(start), const Duration(minutes: 2));
        expect(api.headers.first[CodemagicApi.authHeader], 'cm-token-123');

        final body = api.triggers.single;
        expect(body['appId'], 'app-1');
        expect(body['workflowId'], 'gantry-gate');
        expect(body['branch'], 'gantry/r1');
        final vars = (body['environment'] as Map)['variables'] as Map;
        expect(vars.keys, unorderedEquals(['GANTRY_RUN_ID', 'GANTRY_JOB']));
        expect(vars['GANTRY_RUN_ID'], 'r1');
        final job = CodemagicRunner.decodeJob(vars['GANTRY_JOB'] as String);
        expect(job['jobId'], 'gate_3_app_unit');
        expect(job['project'], 'app');
        expect(job['commands'], ['fvm flutter test']);
        expect(job['artifacts'], ['build/**']);

        expect(result.artifacts, ['gates/gate_3_app_unit/gantry-result.json']);
        expect(File('$home/runs/r1/gates/gate_3_app_unit/gantry-result.json').existsSync(), isTrue);
        expect(result.log, contains('All tests passed!'));
      },
    );

    test(
      'callback fast path: callback variables sent, the callback file ends the wait without a poll delay',
      () async {
        File('$home/runs/r1/callback_token').writeAsStringSync('tok-abc');
        File('$home/runs/r1/callbacks/gate_3_app_unit.json')
          ..parent.createSync(recursive: true)
          ..writeAsStringSync(
            jsonEncode({
              'jobId': 'gate_3_app_unit',
              'receivedAt': '2030-01-01T00:00:00Z',
              'body': {
                'runId': 'r1',
                'jobId': 'gate_3_app_unit',
                'status': 'failed',
                'exitCode': 1,
                'logTail': 'boom',
              },
            }),
          );
        final api = _Api(
          log,
          ['finished'],
          result: {'status': 'failed', 'exitCode': 1, 'logTail': 'test failed: boom'},
        );
        final runner = make(api, _FakeGit(log), publicUrl: 'https://gantry.example.dk/');
        final result = await runner.run(_job, CancelToken());

        final vars = (api.triggers.single['environment'] as Map)['variables'] as Map;
        expect(vars['GANTRY_CALLBACK_URL'], 'https://gantry.example.dk/callbacks/codemagic/gate_3_app_unit');
        expect(vars['GANTRY_CALLBACK_TOKEN'], 'tok-abc');
        expect(result.status, RunnerStatus.failed);
        expect(result.exitCode, 1);
        expect(result.log, contains('test failed: boom'));
        expect(api.polls, 1);
        expect(clock, start);
        expect(log.last, 'delete /repos/app gantry/r1');
      },
    );

    test('timeout is an env_failure; the build is cancelled and the remote branch deleted', () async {
      final api = _Api(log, ['building']);
      final runner = make(api, _FakeGit(log), maxWait: const Duration(minutes: 3));
      final result = await runner.run(_job, CancelToken());

      expect(result.status, RunnerStatus.envFailure);
      expect(result.log, contains('timed out'));
      expect(api.polls, 3);
      expect(log.sublist(log.length - 2), ['cancel', 'delete /repos/app gantry/r1']);
    });

    test('a failed build is failed; the remote branch is deleted', () async {
      final api = _Api(log, ['failed']);
      final result = await make(api, _FakeGit(log)).run(_job, CancelToken());
      expect(result.status, RunnerStatus.failed);
      expect(result.exitCode, 1);
      expect(result.log, contains('failed'));
      expect(log.last, 'delete /repos/app gantry/r1');
    });

    test('cancel while waiting cancels the build and still deletes the remote branch', () async {
      final api = _Api(log, ['building']);
      final cancel = CancelToken();
      final runner = make(
        api,
        _FakeGit(log),
        sleep: (d) async {
          clock = clock.add(d);
          cancel.cancel('test');
        },
      );
      final result = await runner.run(_job, cancel);
      expect(result.status, RunnerStatus.cancelled);
      expect(log, [
        'push /repos/app gantry/r1:refs/heads/gantry/r1',
        'trigger',
        'cancel',
        'delete /repos/app gantry/r1',
      ]);
    });

    test('a push failure is an env_failure and nothing is triggered', () async {
      final api = _Api(log, ['finished']);
      final result = await make(
        api,
        _FakeGit(log, pushError: StateError('rejected')),
      ).run(_job, CancelToken());
      expect(result.status, RunnerStatus.envFailure);
      expect(result.log, contains('no build triggered'));
      expect(api.triggers, isEmpty);
      expect(log, isNot(contains('trigger')));
    });

    test('a delete failure is a warning event and never changes the result', () async {
      final api = _Api(log, ['building', 'finished']);
      final runner = make(api, _FakeGit(log, deleteError: StateError('no permission')));
      final events = <(String, Map<String, Object?>)>[];
      runner.bindEvents((type, data) => events.add((type, data)));
      final result = await runner.run(_job, CancelToken());
      expect(result.status, RunnerStatus.passed);
      expect(
        events.any(
          (e) => e.$1 == RunEventType.warning && '${e.$2['message']}'.contains('deleting the remote branch'),
        ),
        isTrue,
      );
    });

    test('a project without codemagic binding is an env_failure without push', () async {
      final api = _Api(log, ['finished']);
      const job = RunnerJob(
        runId: 'r1',
        jobId: 'gate_1_other_unit',
        project: 'other',
        workingDirectory: '/tmp',
        commands: ['fvm flutter test'],
      );
      final result = await make(api, _FakeGit(log)).run(job, CancelToken());
      expect(result.status, RunnerStatus.envFailure);
      expect(result.log, contains('codemagic'));
      expect(log, isEmpty);
    });

    test('the registry builds a CodemagicRunner for kind codemagic', () {
      const machine = MachineConfig(
        file: 'machine.yaml',
        name: 't',
        home: '/tmp/h',
        runners: {
          'local': RunnerSpec(id: 'local', kind: 'local'),
          'mac': RunnerSpec(id: 'mac', kind: 'codemagic', tokenEnv: 'CM_TOKEN'),
        },
      );
      final registry = RunnerRegistry.fromMachine(
        machine,
        RunnerDeps(allowlist: CommandAllowlist(), environment: const {'CM_TOKEN': 'x-123456'}),
      );
      expect(registry.runnerFor('mac'), isA<CodemagicRunner>());
      expect((registry.runnerFor('mac') as CodemagicRunner).client, isNotNull);
      expect(registry.runnerFor('local'), isA<LocalRunner>());
      expect(kCallbackTokenFileName, RunQueue.callbackTokenFile);
    });
  });

  group('schemas', () {
    for (final name in _requiredKeys.keys) {
      test('$name.schema.json: draft 2020-12, gantry const 0, required keys match the parser', () {
        final schema = _schema(name);
        expect(schema[r'$schema'], 'https://json-schema.org/draft/2020-12/schema');
        expect((schema['properties'] as Map)['gantry'], containsPair('const', 0));
        final required = List<String>.from((schema['required'] as List?) ?? const []);
        expect(required, unorderedEquals(_requiredKeys[name]!));

        final valid = _valid(name);
        expect(_parse(name, valid).where((i) => i.isError), isEmpty, reason: _parse(name, valid).join('\n'));
        for (final key in _requiredKeys[name]!) {
          final missing = Map<String, dynamic>.from(valid)..remove(key);
          final errors = _parse(name, missing).where((i) => i.isError && i.keyPath == key);
          expect(errors, isNotEmpty, reason: '$name parser must reject a missing "$key"');
        }
      });
    }

    test('enums mirror the parser constants', () {
      final machine = _schema('machine')[r'$defs'] as Map;
      expect((machine['provider'] as Map)['required'], ['kind', 'keyEnv']);
      expect(((machine['provider'] as Map)['properties'] as Map)['kind']['enum'], kProviderKinds);
      expect(((machine['runner'] as Map)['properties'] as Map)['kind']['enum'], kRunnerKinds);

      final stack = _schema('stack')['properties'] as Map;
      expect((stack['importCheck'] as Map)['enum'], kCodeLanguages);
      expect((stack['surface'] as Map)['enum'], kCodeLanguages);

      final ws = _schema('workspace')[r'$defs'] as Map;
      final project = ws['project'] as Map;
      expect(project['required'], ['name', 'repo', 'stack']);
      expect(((project['properties'] as Map)['branch'] as Map)['type'], 'string');
      expect(((ws['edge'] as Map)['properties'] as Map)['kind']['enum'], kEdgeKinds);

      final run = _schema('run');
      expect(((run[r'$defs'] as Map)['stepName'] as Map)['enum'], kStepTypes);
      final props = run['properties'] as Map;
      expect(((props['routing'] as Map)['propertyNames'] as Map)['enum'], kRoutingRoles);
      expect(((props['notify'] as Map)['items'] as Map)['enum'], kNotifyEvents);

      final plan = _schema('plan')[r'$defs'] as Map;
      expect((plan['workPackage'] as Map)['required'], ['title']);
    });
  });

  test('the gantry-gate template parses and carries the Gantry contract', () {
    final text = File('templates/codemagic.gantry-gate.template.yaml').readAsStringSync();
    final doc = loadYaml(text) as YamlMap;
    final workflow = (doc['workflows'] as YamlMap)['gantry-gate'] as YamlMap;
    expect(workflow['scripts'], isA<YamlList>());
    expect((workflow['artifacts'] as YamlList), contains('gantry-result.json'));
    expect(text, contains('X-Gantry-Callback-Token'));
    expect(text, contains('gantry/*'));
    expect(text, contains('GANTRY_JOB'));
  });
}
