import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

/// The four workspace packages whose dependency direction is checked.
const List<String> _workspacePackages = [
  'gantry_platform_base',
  'gantry_platform_kernel',
  'gantry_platform_upper',
  'gantry_steps',
];

/// Pubspec path (relative to the root project folder) to the expected package name and workspace dependencies.
const Map<String, ({String name, String rule, Set<String> deps})> _expected = {
  'packages/gantry_platform_base/pubspec.yaml': (
    name: 'gantry_platform_base',
    rule: 'depends on none of the workspace packages',
    deps: <String>{},
  ),
  'packages/gantry_platform_kernel/pubspec.yaml': (
    name: 'gantry_platform_kernel',
    rule: 'depends only on base',
    deps: {'gantry_platform_base'},
  ),
  'packages/gantry_platform_upper/pubspec.yaml': (
    name: 'gantry_platform_upper',
    rule: 'depends only on base and kernel',
    deps: {'gantry_platform_base', 'gantry_platform_kernel'},
  ),
  'packages/gantry_steps/pubspec.yaml': (
    name: 'gantry_steps',
    rule: 'depends only on base, kernel and upper',
    deps: {'gantry_platform_base', 'gantry_platform_kernel', 'gantry_platform_upper'},
  ),
  'pubspec.yaml': (
    name: 'ohlhof_software_gantry',
    rule: 'depends on all four workspace packages',
    deps: {'gantry_platform_base', 'gantry_platform_kernel', 'gantry_platform_upper', 'gantry_steps'},
  ),
};

/// The parsed pubspec at [path]; fails the test when it is missing or not a YAML map.
YamlMap _readPubspec(String path) {
  final file = File(path);
  if (!file.existsSync()) {
    fail('pubspec not found: $path (run the tests from the root project folder)');
  }
  final Object? doc = loadYaml(file.readAsStringSync());
  if (doc is! YamlMap) fail('$path is not a YAML map');
  return doc;
}

/// The workspace packages listed under `dependencies` or `dev_dependencies` of [pubspec].
Set<String> _workspaceDeps(YamlMap pubspec) {
  final out = <String>{};
  for (final key in const ['dependencies', 'dev_dependencies']) {
    final section = pubspec[key];
    if (section is! Map) continue;
    for (final name in section.keys) {
      final n = '$name';
      if (_workspacePackages.contains(n)) out.add(n);
    }
  }
  return out;
}

/// Fails when a workspace package pubspec declares a dependency against the layer direction.
void main() {
  group('package dependency direction', () {
    for (final entry in _expected.entries) {
      final path = entry.key;
      final expected = entry.value;
      test('${expected.name} ${expected.rule}', () {
        final pubspec = _readPubspec(path);
        expect('${pubspec['name']}', expected.name, reason: 'package name in $path');
        final actual = _workspaceDeps(pubspec);
        expect(
          actual,
          equals(expected.deps),
          reason: '$path declares workspace dependencies ${actual.toList()..sort()}, expected ${expected.deps.toList()..sort()}',
        );
      });
    }
  });
}
