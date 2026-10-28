import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_upper/gantry_platform_upper.dart';
import 'package:test/test.dart';

void main() {
  late Directory tmp;
  late Map<String, String> roots;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_blast_api_');
    roots = {};
    for (final name in ['api', 'web']) {
      final dir = Directory('${tmp.path}/$name')..createSync(recursive: true);
      File('${dir.path}/pubspec.yaml').writeAsStringSync('name: $name\nenvironment:\n  sdk: ^3.0.0\n');
      roots[name] = dir.path;
    }
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  WorkspaceConfig workspace({bool withSurface = true, String kind = 'http_contract'}) => WorkspaceConfig(
    file: 'workspace.yaml',
    name: 'w',
    projects: [
      ProjectSpec(
        name: 'api',
        repo: '/tmp/api',
        stack: 'dart',
        apiSurface: withSurface ? const ['lib/src/server/**'] : const [],
      ),
      const ProjectSpec(name: 'web', repo: '/tmp/web', stack: 'dart'),
    ],
    edges: [WorkspaceEdge(from: 'web', to: 'api', kind: kind)],
  );

  test('a changed file matching the provider apiSurface gates the http_contract dependent', () {
    final r = BlastRadius.dependentsFiltered(
      {'api'},
      workspace(),
      roots,
      changedFiles: {
        'api': ['lib/src/server/api_router.dart'],
      },
    );
    expect(r.dependents, contains('web'));
    expect(r.skipped, isEmpty);
  });

  test('a change outside the apiSurface skips the http_contract dependent with a reason', () {
    final r = BlastRadius.dependentsFiltered(
      {'api'},
      workspace(),
      roots,
      changedFiles: {
        'api': ['lib/src/cli/doctor.dart'],
      },
    );
    expect(r.dependents, isNot(contains('web')));
    expect(r.skipped.keys, contains('web'));
    expect(r.skipped['web'], contains('api'));
    expect(r.skipped['web'], contains('apiSurface'));
  });

  test('a provider without apiSurface keeps today\'s behaviour', () {
    final ws = workspace(withSurface: false);
    final r = BlastRadius.dependentsFiltered(
      {'api'},
      ws,
      roots,
      changedFiles: {
        'api': ['lib/src/cli/doctor.dart'],
      },
    );
    expect(r.dependents, contains('web'));
    expect(r.dependents, BlastRadius.dependents({'api'}, ws, roots));
    expect(r.skipped, isEmpty);
  });

  test('a non-http edge is never filtered', () {
    for (final kind in ['path', 'other']) {
      final r = BlastRadius.dependentsFiltered(
        {'api'},
        workspace(kind: kind),
        roots,
        changedFiles: {
          'api': ['lib/src/cli/doctor.dart'],
        },
      );
      expect(r.dependents, contains('web'), reason: kind);
      expect(r.skipped, isEmpty, reason: kind);
    }
  });

  test('without changed files the result equals dependents', () {
    final ws = workspace();
    final r = BlastRadius.dependentsFiltered({'api'}, ws, roots);
    expect(r.dependents, BlastRadius.dependents({'api'}, ws, roots));
    expect(r.skipped, isEmpty);
  });

  test('apiSurface is parsed from workspace.yaml without an unknown-key warning', () {
    final issues = <ValidationIssue>[];
    final ws = WorkspaceConfig.fromMap(
      {
        'gantry': 0,
        'workspace': 'w',
        'projects': [
          {
            'name': 'api',
            'repo': '/tmp/api',
            'stack': 'dart',
            'scopes': {
              'write': ['lib'],
            },
            'apiSurface': [' lib/x/** ', ''],
          },
        ],
      },
      'workspace.yaml',
      issues,
    );
    expect(ws, isNotNull, reason: issues.join('\n'));
    final api = ws!.project('api')!;
    expect(api.apiSurface, ['lib/x/**']);
    expect(api.hasApiSurface, isTrue);
    expect(api.touchesApiSurface(['lib/x/a.dart']), isTrue);
    expect(api.touchesApiSurface(['lib/y.dart']), isFalse);
    expect(issues.where((i) => i.message.contains('apiSurface') || i.keyPath.contains('apiSurface')), isEmpty);
  });

  test('a non-list apiSurface is an error', () {
    final issues = <ValidationIssue>[];
    WorkspaceConfig.fromMap(
      {
        'gantry': 0,
        'workspace': 'w',
        'projects': [
          {'name': 'api', 'repo': '/tmp/api', 'stack': 'dart', 'apiSurface': 'lib/**'},
        ],
      },
      'workspace.yaml',
      issues,
    );
    expect(issues.where((i) => i.isError && i.keyPath.contains('apiSurface')), isNotEmpty);
  });
}
