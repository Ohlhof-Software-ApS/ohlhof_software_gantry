import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_upper/gantry_platform_upper.dart';
import 'package:test/test.dart';

void main() {
  late Directory tmp;
  late String root;
  late Applier applier;
  const project = ProjectSpec(
    name: 'web',
    repo: '/tmp/web',
    stack: 'vite-react',
    writeScopes: ['src', 'public', 'index.html'],
  );

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_vite_policy_');
    root = tmp.resolveSymbolicLinksSync();
    Directory('$root/src').createSync(recursive: true);
    Directory('$root/public').createSync(recursive: true);
    const ws = WorkspaceConfig(file: 'workspace.yaml', name: 'w', projects: [project]);
    applier = Applier(workspace: ws, stacks: builtinStacks(), projectRootOf: (_) => root);
  });

  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  test('the guard allows index.html and public/manifest.webmanifest', () {
    final guard = applier.guardFor(project)!;
    expect(guard.inspect('index.html').isAllowed, isTrue, reason: guard.inspect('index.html').reason);
    final manifest = guard.inspect('public/manifest.webmanifest');
    expect(manifest.isAllowed, isTrue, reason: manifest.reason);
  });

  test('the guard allows svg and json files inside the scopes', () {
    final guard = applier.guardFor(project)!;
    expect(guard.inspect('public/icon.svg').isAllowed, isTrue);
    expect(guard.inspect('src/data.json').isAllowed, isTrue);
  });

  test('apply writes index.html and the web manifest', () async {
    final report = await applier.apply(const [
      GeneratedFile(fileName: 'web/index.html', code: '<!doctype html>'),
      GeneratedFile(fileName: 'web/public/manifest.webmanifest', code: '{}'),
    ]);
    expect(report.skipped, isEmpty, reason: report.skipped.map((s) => '${s.path}: ${s.reason}').join('\n'));
    final paths = report.applied.map((a) => a.path).toList();
    expect(paths, containsAll(['web/index.html', 'web/public/manifest.webmanifest']));
    expect(File('$root/index.html').readAsStringSync(), '<!doctype html>');
    expect(File('$root/public/manifest.webmanifest').readAsStringSync(), '{}');
  });

  test('the manifest and foreign extensions stay refused', () {
    final guard = applier.guardFor(project)!;
    expect(guard.inspect('package.json').isAllowed, isFalse);
    expect(guard.inspect('src/x.py').isAllowed, isFalse);
  });
}
