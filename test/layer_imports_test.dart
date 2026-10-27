import 'dart:io';

import 'package:ohlhof_software_gantry/gantry.dart';
import 'package:test/test.dart';

/// The one layer map: keys are paths relative to `lib/src` (a folder prefix ending in `/` or an exact file), values
/// are layer names; the longest matching key wins. bin is shell too, but it lives outside lib/src and uses package
/// imports only, so it is not scanned.
const Map<String, String> _kLayerMap = {
  // base
  'config/': 'base',
  'events/': 'base',
  'notify/': 'base',
  'engine/run_state.dart': 'base',
  'engine/cancel_token.dart': 'base',
  'engine/escalation.dart': 'base',
  'context/token_estimate.dart': 'base',
  'context/surface_map.dart': 'base',
  'sandbox/command_allowlist.dart': 'base',
  'sandbox/git_client.dart': 'base',
  'sandbox/repo_cache.dart': 'base',
  'sandbox/toolchain_resolver.dart': 'base',
  // kernel: every engine file that is neither base nor upper
  'engine/': 'kernel',
  // upper
  'engine/merge_hook.dart': 'upper',
  'sandbox/': 'upper',
  'runners/': 'upper',
  'gates/': 'upper',
  'context/': 'upper',
  'knowledge/': 'upper',
  // steps
  'steps/': 'steps',
  // shell (bin belongs here too, see above)
  'cli/': 'shell',
  'server/': 'shell',
  // room
  'room/': 'room',
};

/// The rank of every layer: a file may import its own rank and lower ranks only.
const Map<String, int> _kLayerRank = {
  'base': 0,
  'kernel': 1,
  'upper': 2,
  'steps': 3,
  'shell': 4,
  'room': 4,
};

/// The only permitted imports across the shell/room boundary: source folder prefix to exact targets.
const Map<String, List<String>> _kShellRoomAllowlist = {
  'cli/': ['room/room_server_entry.dart'],
  'room/': [
    'server/run_queue.dart',
    'server/auth.dart',
    'server/supervisor.dart',
    'server/debug_log.dart',
    // room-builder: hook/builder types
    'server/server_start.dart',
  ],
};

/// The layer of a `lib/src`-relative path by longest key match, or null when it is unclassified.
String? _layerOf(String relPath) {
  final exact = _kLayerMap[relPath];
  if (exact != null && !relPath.endsWith('/')) return exact;
  String? best;
  for (final key in _kLayerMap.keys) {
    if (!key.endsWith('/') || !relPath.startsWith(key)) continue;
    if (best == null || key.length > best.length) best = key;
  }
  return best == null ? null : _kLayerMap[best];
}

/// The relative import and export URIs of Dart `content` (directive prologue, `dart:` and `package:` dropped).
List<String> _relativeImports(String content) => [
  for (final uri in ImportManifestCheck.dartDirectiveUris(content))
    if (!uri.startsWith('dart:') && !uri.startsWith('package:')) uri,
];

/// The `lib/src`-relative target of `spec` imported from `fromRelPath`, or null when it climbs above `lib/src`.
String? _resolve(String fromRelPath, String spec) {
  final segments = fromRelPath.split('/')..removeLast();
  for (final part in spec.split('/')) {
    if (part.isEmpty || part == '.') continue;
    if (part == '..') {
      if (segments.isEmpty) return null;
      segments.removeLast();
      continue;
    }
    segments.add(part);
  }
  return segments.isEmpty ? null : segments.join('/');
}

/// True when a shell/room cross import from `from` to `to` is listed in `_kShellRoomAllowlist`.
bool _allowlisted(String from, String to) {
  for (final e in _kShellRoomAllowlist.entries) {
    if (from.startsWith(e.key) && e.value.contains(to)) return true;
  }
  return false;
}

/// Every wrong-direction import of `files` (relative path to content) as `from -> to (fromLayer -> toLayer)` lines.
List<String> _layerViolations(Map<String, String> files) {
  final out = <String>[];
  for (final entry in files.entries) {
    final from = entry.key;
    final fromLayer = _layerOf(from);
    for (final spec in _relativeImports(entry.value)) {
      final to = _resolve(from, spec);
      if (to == null) {
        out.add('$from -> $spec (${fromLayer ?? 'unclassified'} -> unresolved)');
        continue;
      }
      final toLayer = _layerOf(to);
      final line = '$from -> $to (${fromLayer ?? 'unclassified'} -> ${toLayer ?? 'unclassified'})';
      if (fromLayer == null || toLayer == null) {
        out.add(line);
        continue;
      }
      if (_kLayerRank[toLayer]! > _kLayerRank[fromLayer]!) {
        out.add(line);
        continue;
      }
      final crossTop =
          (fromLayer == 'shell' && toLayer == 'room') || (fromLayer == 'room' && toLayer == 'shell');
      if (crossTop && !_allowlisted(from, to)) out.add(line);
    }
  }
  return out;
}

/// Every `.dart` file below `lib/src` keyed by its forward-slash path relative to `lib/src`.
Map<String, String> _readLibSrc() {
  final root = Directory('lib/src');
  final prefix = '${root.absolute.path.replaceAll('\\', '/')}/';
  final out = <String, String>{};
  for (final entity in root.absolute.listSync(recursive: true, followLinks: false)) {
    if (entity is! File || !entity.path.endsWith('.dart')) continue;
    final path = entity.path.replaceAll('\\', '/');
    final rel = path.startsWith(prefix) ? path.substring(prefix.length) : path;
    out[rel] = entity.readAsStringSync();
  }
  return out;
}

void main() {
  group('layer imports', () {
    test('the real lib/src tree has no wrong-direction import and every file is classified', () {
      final files = _readLibSrc();
      expect(files, isNotEmpty);
      final violations = _layerViolations(files);
      expect(violations, isEmpty, reason: violations.join('\n'));
      final unclassified = [
        for (final k in files.keys)
          if (_layerOf(k) == null) k,
      ];
      expect(unclassified, isEmpty, reason: unclassified.join('\n'));
    });

    test('the layer map classifies the decided files', () {
      for (final p in ['engine/run_state.dart', 'sandbox/git_client.dart', 'context/surface_map.dart', 'config/glob.dart']) {
        expect(_layerOf(p), 'base', reason: p);
      }
      for (final p in ['engine/run_engine.dart', 'engine/step_factory.dart']) {
        expect(_layerOf(p), 'kernel', reason: p);
      }
      for (final p in [
        'engine/merge_hook.dart',
        'sandbox/workspace_sandbox.dart',
        'context/context_selector.dart',
        'knowledge/findings_ledger.dart',
      ]) {
        expect(_layerOf(p), 'upper', reason: p);
      }
      expect(_layerOf('steps/review/review_step.dart'), 'steps');
      expect(_layerOf('cli/cli.dart'), 'shell');
      expect(_layerOf('room/room_router.dart'), 'room');
      expect(_layerOf('unknown/x.dart'), isNull);
    });

    test('a synthetic kernel to steps import is exactly one violation', () {
      final v = _layerViolations({
        'engine/run_engine.dart': "import '../steps/step_registry.dart';",
        'steps/step_registry.dart': '',
      });
      expect(v, hasLength(1));
      expect(v.single, contains('engine/run_engine.dart'));
      expect(v.single, contains('steps/step_registry.dart'));
    });

    test('a synthetic base to upper import fails', () {
      final v = _layerViolations({'config/review_units.dart': "import '../runners/local_runner.dart';"});
      expect(v, hasLength(1));
      expect(v.single, contains('runners/local_runner.dart'));
    });

    test('the parser handles comments, package and dart imports, multi-line show clauses', () {
      const content = '''
// A leading comment.
import 'dart:io';
import 'package:ohlhof_software_ai_core/routing.dart' show StageRunner;
import '../steps/review/review_step.dart'
    show ReviewStep,
        X;

void f() {}
''';
      expect(_relativeImports(content), ['../steps/review/review_step.dart']);
      final v = _layerViolations({'engine/run_engine.dart': content});
      expect(v, hasLength(1));
      expect(v.single, contains('steps/review/review_step.dart'));
    });

    test('room to server: only the allowlisted server files pass', () {
      final bad = _layerViolations({'room/room_service.dart': "import '../server/api_router.dart';"});
      expect(bad, hasLength(1));
      expect(bad.single, contains('server/api_router.dart'));
      expect(_layerViolations({'room/run_readers.dart': "import '../server/run_queue.dart';"}), isEmpty);
    });

    test('shell to room: only the serve command may import the room entry', () {
      expect(_layerViolations({'server/server_start.dart': "import '../room/room_router.dart';"}), hasLength(1));
      expect(_layerViolations({'cli/cli.dart': "import '../room/room_router.dart';"}), hasLength(1));
      expect(_layerViolations({'cli/serve_command.dart': "import '../room/room_server_entry.dart';"}), isEmpty);
    });

    test('same layer and downward imports are allowed', () {
      expect(_layerViolations({'steps/report_step.dart': "import '../engine/run_engine.dart';"}), isEmpty);
      expect(_layerViolations({'server/run_queue.dart': "import '../engine/run_engine.dart';"}), isEmpty);
    });

    test('an import climbing above lib/src is a violation', () {
      expect(_resolve('config/x.dart', '../../outside.dart'), isNull);
      expect(_layerViolations({'config/x.dart': "import '../../outside.dart';"}), hasLength(1));
    });
  });
}
