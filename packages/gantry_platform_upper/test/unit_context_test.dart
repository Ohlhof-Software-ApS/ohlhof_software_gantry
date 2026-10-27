import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_upper/gantry_platform_upper.dart';
import 'package:test/test.dart';

const _a1 = 'proj/lib/a/a1.dart';
const _a2 = 'proj/lib/a/a2.dart';
const _b1 = 'proj/lib/b/b1.dart';
const _o = 'other/lib/o.dart';

List<SourceFile> _files() => const [
  SourceFile(path: _a1, content: '/// First of unit a.\nclass A1 {}\n'),
  SourceFile(path: _a2, content: '/// Second of unit a.\nclass A2 {}\n'),
  SourceFile(path: _b1, content: '/// Only file of unit b.\nclass B1 {}\n'),
  SourceFile(path: _o, content: '/// The other project.\nclass O {}\n'),
];

int _expectedChars(List<SourceFile> full, String surface) =>
    full.fold<int>(0, (s, f) => s + f.content.length + f.path.length + 120) + surface.length;

void main() {
  late List<SourceFile> files;
  late SurfaceMap map;

  setUp(() {
    files = _files();
    map = SurfaceExtractor.buildMap(files);
  });

  test('two units: only unit a in full, unit b and the other project as surface', () {
    final s = ContextSelector.forUnit(files, map, const [_a2, _a1], unitName: 'a');
    expect(s.fullPaths, [_a1, _a2]);
    expect(s.surfaceSection, contains(_b1));
    expect(s.surfaceSection, contains(_o));
    expect(s.surfaceSection, isNot(contains(_a1)));
    expect(s.dropped, isEmpty);
    expect(s.explanation, contains('"a"'));
    expect(s.attachments, hasLength(2));
    expect(s.contextSections, hasLength(1));
  });

  test('never drops: every file is in full or in the surface', () {
    final s = ContextSelector.forUnit(files, map, const [_a1, _a2], unitName: 'a');
    for (final f in files) {
      expect(s.fullPaths.contains(f.path) || s.surfaceSection.contains('## ${f.path}'), isTrue, reason: f.path);
    }
  });

  test('ratio: estimate uses chars per token, default 2.2', () {
    final s = ContextSelector.forUnit(files, map, const [_a1, _a2], unitName: 'a');
    final chars = _expectedChars(s.fullFiles, s.surfaceSection);
    expect(s.estimatedTokens, ContextSelector.tokensAtRatio(chars));
    expect(s.explanation, contains('2.2'));
    final four = ContextSelector.forUnit(files, map, const [_a1, _a2], unitName: 'a', charsPerToken: 4.0);
    expect(four.estimatedTokens, lessThan(s.estimatedTokens));
    expect(ContextSelector.tokensAtRatio(22), 10);
    expect(ContextSelector.tokensAtRatio(10, charsPerToken: 0), 5);
    expect(ContextSelector.tokensAtRatio(-5), 0);
    expect(ContextSelector.kDefaultCharsPerToken, 2.2);
  });

  test('over budget: nothing dropped, explanation mentions the budget', () {
    final s = ContextSelector.forUnit(files, map, const [_a1, _a2], unitName: 'a', budgetTokens: 1);
    expect(s.dropped, isEmpty);
    expect(s.fullPaths, [_a1, _a2]);
    expect(s.budgetTokens, 1);
    expect(s.explanation, contains('exceeds the budget'));
    expect(s.explanation, contains('nothing was dropped'));
  });

  test('unknown paths are ignored; an empty unit lists every file as surface', () {
    final s = ContextSelector.forUnit(files, map, const [_a1, 'proj/lib/ghost.dart'], unitName: 'a');
    expect(s.fullPaths, [_a1]);
    expect(s.newFiles, isEmpty);
    final empty = ContextSelector.forUnit(files, map, const <String>[]);
    expect(empty.fullFiles, isEmpty);
    expect(empty.explanation, contains('(unnamed)'));
    for (final f in files) {
      expect(empty.surfaceSection, contains('## ${f.path}'));
    }
  });

  test('forProject baseline is unchanged (chars / 4)', () {
    final s = ContextSelector.forProject(files, map, 'proj');
    expect(s.fullPaths, [_a1, _a2, _b1]);
    expect(s.surfaceSection, contains(_o));
    expect(s.dropped, isEmpty);
    final full = s.fullFiles.fold<int>(0, (t, f) => t + ContextSelector.estimateFileTokens(f));
    final surface = map.render(excludePaths: {_a1, _a2, _b1});
    expect(s.surfaceSection, surface);
    expect(s.estimatedTokens, full + SurfaceMap.estimateTokensOf(surface));
    expect(s.mode, ContextMode.full);
  });
}
