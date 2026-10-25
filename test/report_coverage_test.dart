import 'package:ohlhof_software_gantry/gantry.dart';
import 'package:test/test.dart';

Map<String, Object?> _bb(List<Object?> coverage) => {
  ReviewStep.reviewKey: {
    'passed': true,
    'file': 'review.md',
    ReviewStep.unitCoverageKey: coverage,
  },
};

List<String> _lines(String section) => [
  for (final l in section.split('\n'))
    if (l.startsWith('- ')) l,
];

void main() {
  test('two units of one project plus a project without units: one line per entry', () {
    final section = ReportBuilder.reviewCoverageSection(
      _bb([
        {
          'project': 'web',
          'unit': 'all',
          'fullFiles': ['web/src/a.ts'],
          'surfaceUnits': ['gantry'],
          'estimatedTokens': 1200,
        },
        {
          'project': 'gantry',
          'unit': 'room',
          'fullFiles': ['gantry/lib/src/room/x.dart', 'gantry/lib/src/room/y.dart'],
          'surfaceUnits': ['engine', 'web'],
          'estimatedTokens': 45000,
        },
        {
          'project': 'gantry',
          'unit': 'engine',
          'fullFiles': ['gantry/lib/src/engine/e.dart'],
          'surfaceUnits': ['room', 'web'],
          'estimatedTokens': 30000,
        },
      ]),
    );
    expect(section, contains('### Review coverage'));
    final lines = _lines(section);
    expect(lines, hasLength(3));
    expect(lines[0], startsWith('- gantry/engine: 1 files in full (gantry/lib/src/engine/e.dart)'));
    expect(lines[0], contains('surface: room, web'));
    expect(lines[0], contains('est. input 30000 tokens'));
    expect(lines[1], startsWith('- gantry/room: 2 files in full'));
    expect(lines[1], contains('gantry/lib/src/room/x.dart, gantry/lib/src/room/y.dart'));
    expect(lines[1], contains('surface: engine, web'));
    expect(lines[1], contains('est. input 45000 tokens'));
    expect(lines[2], startsWith('- web/all: 1 files in full (web/src/a.ts)'));
    expect(lines[2], contains('surface: gantry'));
    expect(lines[2], contains('est. input 1200 tokens'));
  });

  test('rest unit without surface units renders surface: none', () {
    final section = ReportBuilder.reviewCoverageSection(
      _bb([
        {
          'project': 'gantry',
          'unit': 'rest',
          'filesInFull': ['gantry/tool/x.dart'],
          'estimatedInputTokens': 77,
        },
      ]),
    );
    final line = _lines(section).single;
    expect(line, '- gantry/rest: 1 files in full (gantry/tool/x.dart), surface: none, est. input 77 tokens');
  });

  test('more than 10 full files shows +K more', () {
    final files = [for (var i = 0; i < 13; i++) 'p/lib/f$i.dart'];
    final section = ReportBuilder.reviewCoverageSection(
      _bb([
        {'project': 'p', 'unit': 'core', 'fullFiles': files, 'surfaceUnits': <String>[], 'estimatedTokens': 5},
      ]),
    );
    final line = _lines(section).single;
    expect(line, contains('13 files in full'));
    expect(line, contains('p/lib/f9.dart, +3 more)'));
    expect(line, isNot(contains('p/lib/f10.dart')));
  });

  test('a numeric file field counts as a file count without names', () {
    final section = ReportBuilder.reviewCoverageSection(
      _bb([
        {'project': 'p', 'unit': 'u', 'files': 4, 'surface': ['x'], 'estimatedTokens': '9'},
      ]),
    );
    expect(_lines(section).single, '- p/u: 4 files in full, surface: x, est. input 9 tokens');
  });

  test('old runs give no section and never throw', () {
    expect(ReportBuilder.reviewCoverageSection(const <String, Object?>{}), '');
    expect(
      ReportBuilder.reviewCoverageSection({
        ReviewStep.reviewKey: {'passed': true, 'file': 'review.md'},
      }),
      '',
    );
    expect(
      ReportBuilder.reviewCoverageSection({
        ReviewStep.reviewKey: {ReviewStep.unitCoverageKey: 'nope'},
      }),
      '',
    );
    expect(ReportBuilder.reviewCoverageSection({ReviewStep.reviewKey: 'not a map'}), '');
    expect(ReportBuilder.reviewCoverageSection(_bb(const [])), '');
  });
}
