import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_upper/gantry_platform_upper.dart';
import 'package:gantry_steps/gantry_steps.dart';
import 'package:test/test.dart';

const _dartSample = '''
import 'package:ohlhof_software_gantry/src/util.dart';

/// Greets people.
class Greeter {
  /// Creates a greeter.
  Greeter(this.prefix);

  /// The greeting prefix.
  final String prefix;

  /// Greets [name].
  String greet(String name) => '\$prefix \$name';

  /// Shouted prefix.
  String get loud => prefix.toUpperCase();

  void _secret() {}
}

class _Hidden {}

/// Top-level helper.
int add(int a, int b) => a + b;
''';

const _tsSample = '''
import { api } from '@/lib/api';
import React from 'react';

/** Shows the booking card. */
export default function BookingCard() {
  return null;
}

export const fetchSlots = async (from: string) => {
  return api(from);
};

export interface Slot {
  start: string;
}

const internal = 1;
''';

const _handbook = '''
# Handbook
Intro.

## 6. Der Campus
Campus text.

### Gebäude
Building text.

## 7. Verkehr
Traffic.
''';

List<SourceFile> _selectorFiles() => [
  const SourceFile(path: 'app/lib/main.dart', content: "import 'package:core_lib/greet.dart';\n"),
  SourceFile(path: 'app/lib/hub.dart', content: 'h' * 400),
  const SourceFile(path: 'app/lib/other.dart', content: 'int other() => 1;\n'),
  SourceFile(path: 'core/lib/greet.dart', content: 'g' * 2000),
  SourceFile(path: 'core/lib/contract.dart', content: 'c' * 600),
];

ContextSelection _select(int budget) {
  final files = _selectorFiles();
  return ContextSelector.select(
    files: files,
    map: SurfaceExtractor.buildMap(files),
    mode: ContextMode.selected,
    ownedFiles: const ['app/lib/main.dart', 'app/lib/new.dart'],
    hubFiles: const ['app/lib/hub.dart'],
    contractFiles: const ['core/lib/contract.dart'],
    budgetTokens: budget,
    packageToProject: const {'core_lib': 'core'},
  );
}

const _decisions = [
  RunDecision(id: 'a2', text: 'second answer', source: 'run.e3'),
  RunDecision(id: 'd1', text: 'Use REST, not gRPC'),
  RunDecision(id: 'a10', text: 'tenth answer', source: 'run.e12'),
  RunDecision(id: 'a1', text: 'first answer', source: 'run.e1'),
  RunDecision(id: 'd1', text: 'duplicate must be dropped'),
  RunDecision(id: 'p1', text: 'plan decision', source: 'plan'),
];

void _expectBlock(String prompt, {String? before}) {
  expect(prompt, contains(kDecisionBlockHeading));
  expect(prompt, contains('- [d1] Use REST, not gRPC'));
  expect(prompt, contains('- [a1] first answer'));
  expect(prompt, isNot(contains('duplicate must be dropped')));
  if (before != null) {
    expect(prompt.indexOf(kDecisionBlockHeading), lessThan(prompt.indexOf(before)));
  }
}

void main() {
  group('surface extraction', () {
    test('Dart: class, method, getter, doc comments, private skipped', () {
      final entry = SurfaceExtractor.extract(
        const SourceFile(path: 'hello/lib/greeter.dart', content: _dartSample),
      );
      expect(entry.language, 'dart');
      expect(entry.imports, ['package:ohlhof_software_gantry/src/util.dart']);
      final sigs = entry.members.map((m) => m.signature).toList();
      expect(sigs, contains('class Greeter'));
      expect(sigs, contains('String greet(String name)'));
      expect(sigs, contains('String get loud'));
      expect(sigs, contains('int add(int a, int b)'));
      expect(sigs.any((s) => s.contains('_secret') || s.contains('_Hidden')), isFalse);

      final greeter = entry.members.firstWhere((m) => m.signature == 'class Greeter');
      expect(greeter.kind, SurfaceMemberKind.klass);
      expect(greeter.doc, 'Greets people.');
      final greet = entry.members.firstWhere((m) => m.signature == 'String greet(String name)');
      expect(greet.kind, SurfaceMemberKind.method);
      expect(greet.doc, 'Greets [name].');
      expect(
        entry.members.firstWhere((m) => m.signature == 'String get loud').kind,
        SurfaceMemberKind.getter,
      );
      expect(
        entry.members.firstWhere((m) => m.signature.startsWith('int add')).kind,
        SurfaceMemberKind.function,
      );
    });

    test('TS: imports, exports, components, not-exported members', () {
      final entry = SurfaceExtractor.extract(
        const SourceFile(path: 'web/src/components/BookingCard.tsx', content: _tsSample),
      );
      expect(entry.language, 'ts');
      expect(entry.imports, ['@/lib/api', 'react']);

      final card = entry.members.firstWhere((m) => m.signature.contains('BookingCard'));
      expect(card.kind, SurfaceMemberKind.component);
      expect(card.doc, 'Shows the booking card.');
      expect(card.isExported, isTrue);

      final fetch = entry.members.firstWhere((m) => m.signature.contains('fetchSlots'));
      expect(fetch.kind, SurfaceMemberKind.function);
      expect(fetch.isExported, isTrue);

      final slot = entry.members.firstWhere((m) => m.signature.contains('interface Slot'));
      expect(slot.kind, SurfaceMemberKind.interface);

      final internal = entry.members.firstWhere((m) => m.signature.contains('internal'));
      expect(internal.isExported, isFalse);

      final rendered = SurfaceMap([entry]).render();
      expect(rendered, startsWith(SurfaceMap.header));
      expect(rendered, contains('(not exported)'));
      expect(rendered.trimRight(), endsWith(SurfaceMap.footer));
    });

    test('non-code files get a preview; the cache is reused by content hash', () {
      final cache = <String, SurfaceEntry>{};
      final files = [const SourceFile(path: 'app/README.md', content: '# Title\n\nSome text.\n')];
      final first = SurfaceExtractor.buildMap(files, cache: cache);
      expect(first.entries.single.doc, '# Title | Some text.');
      expect(first.entries.single.contentHash, SurfaceExtractor.contentHash(files.single.content));
      expect(cache.keys, ['app/README.md']);
      final second = SurfaceExtractor.buildMap(files, cache: cache);
      expect(second.entries.single.contentHash, first.entries.single.contentHash);
      expect(cache, hasLength(1));
    });
  });

  group('ImportResolver', () {
    test('package imports resolve across sibling projects; relative and TS aliases', () {
      final files = [
        const SourceFile(
          path: 'app/lib/main.dart',
          content: "import 'package:core_lib/greet.dart';\nimport 'src/local.dart';\nimport 'dart:io';\n",
        ),
        const SourceFile(path: 'app/lib/src/local.dart', content: 'void local() {}\n'),
        const SourceFile(path: 'core/lib/greet.dart', content: 'String greet() => "hi";\n'),
        const SourceFile(path: 'web/src/components/X.tsx', content: "import { api } from '@/lib/api';\n"),
        const SourceFile(path: 'web/src/lib/api.ts', content: 'export const api = 1;\n'),
      ];
      final resolver = ImportResolver(files, packageToProject: const {'core_lib': 'core'});
      expect(resolver.resolve('app/lib/main.dart', 'package:core_lib/greet.dart'), 'core/lib/greet.dart');
      expect(resolver.resolve('app/lib/main.dart', 'src/local.dart'), 'app/lib/src/local.dart');
      expect(resolver.resolve('app/lib/main.dart', 'dart:io'), isNull);
      expect(resolver.resolve('web/src/components/X.tsx', '@/lib/api'), 'web/src/lib/api.ts');
      expect(resolver.closure(['app/lib/main.dart']), {'core/lib/greet.dart', 'app/lib/src/local.dart'});
    });

    test('pubspec name line scan', () {
      expect(ImportResolver.pubspecName('name: core_lib\nversion: 1.0.0\n'), 'core_lib');
      expect(ImportResolver.pubspecName('description: x\ndependencies:\n  name: nope\n'), isNull);
    });
  });

  group('ContextSelector', () {
    test('over budget drops closure before contract and hub, never owned', () {
      final roomy = _select(400);
      expect(
        roomy.fullPaths,
        containsAll(['app/lib/main.dart', 'app/lib/hub.dart', 'core/lib/contract.dart']),
      );
      expect(roomy.dropped.map((d) => d.path), ['core/lib/greet.dart']);
      expect(roomy.dropped.single.group, 'closure');
      expect(roomy.newFiles, ['app/lib/new.dart']);
      expect(roomy.surfaceSection, contains('## core/lib/greet.dart'));
      expect(roomy.explanation, contains('dropped'));

      final tight = _select(100);
      expect(tight.dropped.map((d) => d.group), ['closure', 'contract', 'hub']);
      expect(tight.fullPaths, ['app/lib/main.dart']);

      final tiny = _select(10);
      expect(tiny.fullPaths, ['app/lib/main.dart']);
      expect(tiny.explanation, contains('WARNING'));
    });

    test('within budget nothing is dropped; full, surface and none modes', () {
      final all = _select(100000);
      expect(all.dropped, isEmpty);
      expect(all.fullPaths, contains('core/lib/greet.dart'));
      expect(all.surfaceSection, contains('## app/lib/other.dart'));

      final files = _selectorFiles();
      final map = SurfaceExtractor.buildMap(files);
      expect(
        ContextSelector.select(
          files: files,
          map: map,
          mode: ContextMode.full,
          ownedFiles: const [],
        ).fullFiles,
        hasLength(files.length),
      );
      final surface = ContextSelector.select(
        files: files,
        map: map,
        mode: ContextMode.surface,
        ownedFiles: const [],
      );
      expect(surface.fullFiles, isEmpty);
      expect(surface.hasSurface, isTrue);
      final none = ContextSelector.select(
        files: files,
        map: map,
        mode: ContextMode.none,
        ownedFiles: const [],
      );
      expect(none.estimatedTokens, 0);
      expect(ContextMode.parse('SURFACE'), ContextMode.surface);
    });

    test('forProject attaches one project in full, the rest as surface', () {
      final files = _selectorFiles();
      final map = SurfaceExtractor.buildMap(files);
      final selection = ContextSelector.forProject(files, map, 'core');
      expect(selection.fullPaths, ['core/lib/contract.dart', 'core/lib/greet.dart']);
      expect(selection.surfaceSection, contains('## app/lib/main.dart'));
      expect(selection.surfaceSection, isNot(contains('## core/lib/greet.dart')));
      expect(selection.dropped, isEmpty);
      expect(selection.attachments, hasLength(2));
    });

    test('contractFilesFor collects edge files and seam paths of touched projects', () {
      const ws = WorkspaceConfig(
        file: 'workspace.yaml',
        name: 'w',
        edges: [
          WorkspaceEdge(from: 'app', to: 'core', files: ['app/lib/api.dart', 'core/lib/dto.dart']),
        ],
        seams: [
          WorkspaceSeam(paths: ['web/src/x.ts', 'core/lib/dto.dart'], keyPath: 'seams[0]'),
        ],
      );
      expect(ContextSelector.contractFilesFor(['app'], ws), ['app/lib/api.dart', 'core/lib/dto.dart']);
      expect(ContextSelector.contractFilesFor(['web'], ws), ['core/lib/dto.dart', 'web/src/x.ts']);
      expect(ContextSelector.contractFilesFor(['core'], ws), [
        'app/lib/api.dart',
        'core/lib/dto.dart',
        'web/src/x.ts',
      ]);
    });
  });

  group('KnowledgeProjection', () {
    String? read(String path) => path == 'docs/handbook.md' ? _handbook : null;

    test('sections by heading incl. nested headings; missing section is a warning', () {
      final projection = KnowledgeProjection.project([
        const KnowledgeRef(
          file: 'docs/handbook.md',
          sections: ['Der Campus', 'Missing Section'],
          keyPath: 'knowledge[0].file',
        ),
      ], read);
      expect(projection.markdown, contains('### KNOWLEDGE: docs/handbook.md § Der Campus ###'));
      expect(projection.markdown, contains('Campus text.'));
      expect(projection.markdown, contains('Building text.'));
      expect(projection.markdown, isNot(contains('Traffic.')));
      expect(projection.markdown, isNot(contains('Intro.')));
      expect(projection.markdown, contains('### END KNOWLEDGE ###'));
      expect(projection.issues.single.severity, IssueSeverity.warning);
      expect(projection.issues.single.message, contains('Missing Section'));
    });

    test('plain refs include the whole file; map refs without sections warn; missing files warn', () {
      final projection = KnowledgeProjection.project([
        const KnowledgeRef(file: 'docs/handbook.md', keyPath: 'knowledge[0]'),
        const KnowledgeRef(file: 'docs/handbook.md', keyPath: 'knowledge[1].file'),
        const KnowledgeRef(file: 'docs/nope.md', keyPath: 'knowledge[2]'),
      ], read);
      expect(projection.markdown, contains('### KNOWLEDGE: docs/handbook.md ###'));
      expect(projection.markdown, contains('Traffic.'));
      expect(projection.issues, hasLength(2));
      expect(projection.issues.map((i) => i.keyPath), ['knowledge[1].file', 'knowledge[2]']);
    });
  });

  group('SnapshotReader', () {
    late Directory tmp;

    setUp(() => tmp = Directory.systemTemp.createTempSync('gantry_context_'));
    tearDown(() => tmp.deleteSync(recursive: true));

    void write(String rel, String content) {
      final f = File('${tmp.path}/ws/$rel');
      f.parent.createSync(recursive: true);
      f.writeAsStringSync(content);
    }

    test('scopes, manifest read-only, listed files, exclusions and size cap', () {
      write('app/pubspec.yaml', 'name: app_pkg\n');
      write('app/lib/a.dart', 'void a() {}\n');
      write('app/lib/notes.txt', 'not code\n');
      write('app/lib/build/gen.dart', 'void gen() {}\n');
      write('app/lib/big.dart', 'x' * (310 * 1024));
      write('app/README.md', '# App\n');

      const ws = WorkspaceConfig(
        file: 'workspace.yaml',
        name: 'w',
        projects: [
          ProjectSpec(name: 'app', repo: '/tmp/app', stack: 'dart', writeScopes: ['lib']),
        ],
        knowledge: ['app/README.md'],
        manualFiles: ['pubspec.yaml'],
      );
      final reader = SnapshotReader(
        workspace: ws,
        stacks: builtinStacks(),
        projectRoot: (name) => '${tmp.path}/ws/$name',
      );
      final result = reader.read();
      expect(result.files.map((f) => f.path), ['app/README.md', 'app/lib/a.dart', 'app/pubspec.yaml']);
      final byPath = {for (final f in result.files) f.path: f};
      expect(byPath['app/pubspec.yaml']!.readOnly, isTrue);
      expect(byPath['app/README.md']!.readOnly, isTrue);
      expect(byPath['app/lib/a.dart']!.readOnly, isFalse);
      expect(result.notes.any((n) => n.contains('big.dart')), isTrue);
      expect(reader.packageMap(), {'app_pkg': 'app'});

      final some = reader.readFiles(['app/lib/a.dart', 'app/lib/missing.dart']);
      expect(some.files.single.path, 'app/lib/a.dart');
      expect(some.notes.single, contains('missing.dart'));
    });
  });

  group('binding decisions', () {
    test('rendering: empty, order (run file first, answers by number) and ids', () {
      expect(renderDecisionBlock(const []), '');
      final lines = renderDecisionBlock(_decisions).trimRight().split('\n');
      expect(lines, [
        kDecisionBlockHeading,
        '- [d1] Use REST, not gRPC',
        '- [p1] plan decision',
        '- [a1] first answer',
        '- [a2] second answer',
        '- [a10] tenth answer',
      ]);
      expect(answerDecisionNumber('a12'), 12);
      expect(answerDecisionNumber('d1'), isNull);
    });

    test('derive prompt carries the block after the intent', () {
      final prompt = DerivePart.buildInput(intent: 'Build it.', writePolicy: '', decisions: _decisions);
      _expectBlock(prompt, before: '### EXISTING CODE ###');
      expect(prompt.indexOf('### END RUN INTENT ###'), lessThan(prompt.indexOf(kDecisionBlockHeading)));
      expect(DerivePart.buildInput(intent: 'Build it.', writePolicy: ''), isNot(contains(kDecisionBlockHeading)));
    });

    test('implement prompt carries the block (also on fix rounds)', () {
      const wp = PlanWorkPackage(index: 1, title: 'Greeting');
      final prompt = ImplementPart.buildInput(
        intent: 'Build it.',
        wp: wp,
        writePolicy: '',
        contextExplanation: 'ctx',
        decisions: _decisions,
      );
      _expectBlock(prompt, before: '### WORK PLAN CONTEXT ###');
      final fix = ImplementPart.buildInput(
        intent: 'Build it.',
        wp: wp,
        writePolicy: '',
        contextExplanation: 'ctx',
        attempt: 2,
        gateOutput: 'red',
        decisions: _decisions,
      );
      _expectBlock(fix, before: '### FIX ROUND 2');
      expect(
        ImplementPart.buildInput(intent: 'x', wp: wp, writePolicy: '', contextExplanation: ''),
        isNot(contains(kDecisionBlockHeading)),
      );
    });

    test('triage prompt carries the block', () {
      final prompt = TriagePart.buildInput(
        intent: 'Build it.',
        cycle: 1,
        maxCycles: 2,
        redGates: 'Gate static red',
        diffs: const {'app': 'diff'},
        contextExplanation: 'ctx',
        decisions: _decisions,
      );
      _expectBlock(prompt, before: '### TRIAGE CYCLE 1 of 2 ###');
    });

    test('review mapper and reducer prompts carry the block', () {
      final mapper = ReviewMapPart.buildInput(
        intent: 'Build it.',
        project: 'app',
        planOverview: 'Plan: x',
        diff: 'diff',
        gateLines: '',
        contextExplanation: 'ctx',
        decisions: _decisions,
      );
      _expectBlock(mapper, before: '### THE WORK PLAN AS EXECUTED (overview) ###');
      final reducer = ReviewReducePart.buildInput(
        intent: 'Build it.',
        maps: const [ReviewMapOutput(project: 'app')],
        seams: '',
        finalGates: '',
        finalGatesRed: false,
        planOverview: 'Plan: x',
        decisions: _decisions,
      );
      _expectBlock(reducer, before: '### FINAL GATE RESULTS ###');
    });
  });
}
