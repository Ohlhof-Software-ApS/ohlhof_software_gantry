import 'dart:convert';
import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_kernel/gantry_platform_kernel.dart';
import 'package:gantry_steps/gantry_steps.dart';
import 'package:test/test.dart';

/// The run schema path, resolved from the repo root or from inside packages/gantry_steps.
final String _runSchemaPath = File('schemas/run.schema.json').existsSync()
    ? 'schemas/run.schema.json'
    : '../../schemas/run.schema.json';

const _machine = MachineConfig(
  file: 'machine.yaml',
  name: 'm',
  home: '/tmp/gantry-home',
  providers: {
    'p1': ProviderSpec(id: 'p1', kind: 'openai_compatible', keyEnv: 'GANTRY_TEST_P1_KEY', baseUrl: 'https://p1.example/v1'),
    'p2': ProviderSpec(id: 'p2', kind: 'openai_compatible', keyEnv: 'GANTRY_TEST_P2_KEY', baseUrl: 'https://p2.example/v1'),
    'p3': ProviderSpec(id: 'p3', kind: 'openai_compatible', keyEnv: 'GANTRY_TEST_P3_KEY', baseUrl: 'https://p3.example/v1'),
  },
  models: {
    'p2': ModelProfile(
      key: 'p2',
      maxOutputTokens: 30000,
      extraBody: {
        'default': {'temperature': 0.1},
        'implement': {'seed': 7},
        'derive_skeleton': {'top_p': 0.5},
      },
    ),
  },
);

({RunConfig? run, List<ValidationIssue> issues}) _parse(Map<String, dynamic> routing) {
  final issues = <ValidationIssue>[];
  final run = RunConfig.fromMap({
    'gantry': 0,
    'run': 'r',
    'intent': 'i',
    'workspace': 'w',
    'routing': routing,
    'steps': ['report'],
  }, 'test.run.yaml', issues);
  return (run: run, issues: issues);
}

RunStageResolver _resolver(Map<String, dynamic> routing) {
  final parsed = _parse(routing);
  expect(parsed.issues.where((i) => i.isError), isEmpty, reason: parsed.issues.join('\n'));
  final run = parsed.run!;
  return RunStageResolver(run.routing, _machine, fallback: run.fallback);
}

List<String> _labels(List<RouteSpec> routes) => [for (final r in routes) r.label];

void main() {
  test('own derive and fix routes validate and resolve', () {
    final parsed = _parse({'default': 'p1:a', 'implement': 'p2:b', 'derive': 'p3:d', 'fix': 'p3:f'});
    expect(parsed.issues.where((i) => i.isError), isEmpty, reason: parsed.issues.join('\n'));
    final run = parsed.run!;
    expect(run.routeFor('derive')!.label, 'p3:d');
    expect(run.routeFor('fix')!.label, 'p3:f');
    final r = RunStageResolver(run.routing, _machine, fallback: run.fallback);
    expect(r.routeFor('derive')!.label, 'p3:d');
    expect(r.routeFor('fix')!.label, 'p3:f');
  });

  test('without own entries derive and fix use the implement route and chain, never fallback.default', () {
    final r = _resolver({
      'default': 'p1:a',
      'implement': 'p2:b',
      'fallback': {
        'default': ['p3:c'],
      },
    });
    expect(r.routeFor('derive')!.label, r.routeFor('implement')!.label);
    expect(r.routeFor('fix')!.label, 'p2:b');
    expect(r.routeFor('fix')!.role, 'fix');
    expect(_labels(r.chainFor('fix')), _labels(r.chainFor('implement')));
    expect(_labels(r.chainFor('fix')), isNot(contains('p3:c')));
    expect(r.chainFor('fix').every((e) => e.role == 'fix'), isTrue);
  });

  test('implement without own route: derive inherits the default chain like implement', () {
    final r = _resolver({
      'default': 'p1:a',
      'fallback': {
        'default': ['p3:c'],
      },
    });
    expect(_labels(r.chainFor('derive')), _labels(r.chainFor('implement')));
    expect(_labels(r.chainFor('derive')), ['p1:a', 'p3:c']);
    expect(r.routeFor('derive')!.label, 'p1:a');
  });

  test('an own fix entry follows the existing fallback rule', () {
    final noList = _resolver({
      'default': 'p1:a',
      'fix': 'p3:f',
      'fallback': {
        'default': ['p3:c'],
      },
    });
    expect(_labels(noList.chainFor('fix')), ['p3:f']);
    final withList = _resolver({
      'default': 'p1:a',
      'fix': 'p3:f',
      'fallback': {
        'fix': ['p2:x'],
      },
    });
    expect(_labels(withList.chainFor('fix')), ['p3:f', 'p2:x']);
    expect(withList.nextInChain('fix', withList.routeFor('fix')!)!.label, 'p2:x');
  });

  test('an own fallback list without an own route starts at the implement route', () {
    final r = _resolver({
      'default': 'p1:a',
      'implement': 'p2:b',
      'fallback': {
        'derive': ['p3:d', 'p2:b'],
      },
    });
    expect(_labels(r.chainFor('derive')), ['p2:b', 'p3:d']);
  });

  test('a run-wide implement override reaches derive and fix without own entries only', () {
    final r = _resolver({'default': 'p1:a', 'implement': 'p2:b', 'review': 'p3:r'});
    r.setOverride(const RouteSpec(role: 'implement', providerId: 'p2', model: 'z'));
    expect(r.routeFor('derive')!.label, 'p2:z');
    expect(r.routeFor('fix')!.label, 'p2:z');
    expect(r.routeFor('fix')!.role, 'fix');
    expect(r.routeFor('review')!.label, 'p3:r');

    final own = _resolver({'default': 'p1:a', 'implement': 'p2:b', 'fix': 'p3:f'});
    own.setOverride(const RouteSpec(role: 'implement', providerId: 'p2', model: 'z'));
    expect(own.routeFor('fix')!.label, 'p3:f');

    final relabel = _resolver({'default': 'p1:a', 'implement': 'p2:b'});
    final fix = relabel.routeFor('fix')!;
    relabel.setOverride(RouteSpec(role: fix.role, providerId: 'p3', model: 'q'));
    expect(relabel.routeFor('fix')!.label, 'p3:q');
    expect(relabel.routeFor('implement')!.label, 'p2:b');
  });

  test('configFor of derive and fix equals implement; an explicit profile role wins', () {
    final r = _resolver({'default': 'p1:a', 'implement': 'p2:b'});
    final implement = r.configFor('implement');
    for (final role in ['fix', 'derive']) {
      final c = r.configFor(role);
      expect(c.providerId, implement.providerId);
      expect(c.model, implement.model);
      expect(c.maxTokens, implement.maxTokens);
      expect(c.extraBody, implement.extraBody);
    }
    expect(implement.maxTokens, 30000);
    expect(implement.extraBody, containsPair('seed', 7));
    final skeleton = r.configFor('derive', profileRole: kDeriveSkeletonBudgetRole);
    expect(skeleton.maxTokens, r.configFor('implement', profileRole: kDeriveSkeletonBudgetRole).maxTokens);
    expect(skeleton.extraBody, containsPair('top_p', 0.5));
    expect(skeleton.extraBody!.containsKey('seed'), isFalse);
  });

  test('FixedRoleResolver keeps derive_skeleton and derive_details as profile roles', () async {
    final r = _resolver({'default': 'p1:a', 'implement': 'p2:b'});
    final fixed = FixedRoleResolver(r, 'derive');
    expect(fixed.profileRoleFor(kDeriveSkeletonBudgetRole), kDeriveSkeletonBudgetRole);
    expect(fixed.profileRoleFor(kDeriveDetailsBudgetRole), kDeriveDetailsBudgetRole);
    expect(FixedRoleResolver(r, 'fix').profileRoleFor('implement'), 'implement');
    final c = await fixed.resolve(kDeriveSkeletonBudgetRole);
    expect(c.extraBody, containsPair('top_p', 0.5));
    final fixCall = await FixedRoleResolver(r, 'fix').resolve('implement');
    expect(fixCall.extraBody, containsPair('seed', 7));
  });

  test('compat: existing run files validate and resolve every existing role as before', () {
    final parsed = _parse({
      'default': 'p1:a',
      'review': 'p2:r',
      'fallback': {
        'default': ['p3:c'],
      },
    });
    expect(parsed.issues.where((i) => i.isError), isEmpty, reason: parsed.issues.join('\n'));
    expect(
      parsed.issues.where((i) => i.message.contains('derive') || i.message.contains('fix') && i.keyPath.contains('fix')),
      isEmpty,
    );
    final run = parsed.run!;
    final r = RunStageResolver(run.routing, _machine, fallback: run.fallback);
    for (final role in ['investigate', 'implement', 'triage']) {
      expect(r.routeFor(role)!.label, 'p1:a');
      expect(_labels(r.chainFor(role)), ['p1:a', 'p3:c']);
      expect(run.routeFor(role)!.label, 'p1:a');
    }
    expect(r.routeFor('review')!.label, 'p2:r');
    expect(_labels(r.chainFor('review')), ['p2:r']);
    expect(run.fallbackFor('review'), isEmpty);
    expect(_labels(run.fallbackFor('derive')), ['p3:c']);

    final unknown = _parse({'default': 'p1:a', 'foo': 'p2:b'});
    expect(unknown.issues.where((i) => i.isError && i.keyPath == 'routing.foo'), isNotEmpty);

    final fallbackDerive = _parse({
      'default': 'p1:a',
      'fallback': {
        'derive': ['p2:x'],
        'bogus': ['p2:y'],
      },
    });
    expect(fallbackDerive.issues.where((i) => i.keyPath.startsWith('routing.fallback.derive')), isEmpty);
    expect(
      fallbackDerive.issues.where((i) => !i.isError && i.keyPath.startsWith('routing.fallback.bogus')),
      isNotEmpty,
    );
    expect(kRoutingRoles, containsAll(['derive', 'fix']));
    expect(kInheritedRoutingRoles, {'derive': 'implement', 'fix': 'implement'});
  });

  test('run.schema.json lists derive and fix as routing roles', () {
    final schema = jsonDecode(File(_runSchemaPath).readAsStringSync()) as Map<String, dynamic>;
    final routing = (schema['properties'] as Map)['routing'] as Map;
    final names = ((routing['propertyNames'] as Map)['enum'] as List).cast<String>();
    expect(names, ['default', 'investigate', 'implement', 'derive', 'fix', 'triage', 'review']);
  });
}
