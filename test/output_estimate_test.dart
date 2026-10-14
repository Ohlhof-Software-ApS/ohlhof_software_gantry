import 'package:ohlhof_software_gantry/src/config/plan_config.dart';
import 'package:ohlhof_software_gantry/src/context/output_estimate.dart';
import 'package:ohlhof_software_gantry/src/context/surface_map.dart';
import 'package:test/test.dart';

SourceFile _file(String path, int chars) => SourceFile(path: path, content: 'x' * chars);

void main() {
  group('estimateWpOutput', () {
    test('grows with file size', () {
      const wp = PlanWorkPackage(index: 1, title: 't', files: ['p/lib/a.dart']);
      final small = estimateWpOutput(wp, [_file('p/lib/a.dart', 4000)]);
      final big = estimateWpOutput(wp, [_file('p/lib/a.dart', 40000)]);
      expect(small.tokens, 1300 + kSummaryOverheadTokens);
      expect(big.tokens, 13000 + kSummaryOverheadTokens);
      expect(big.tokens, greaterThan(small.tokens));
      expect(small.entries.single.role, 'owned');
    });

    test('uses the new file allowance for missing owned files', () {
      const wp = PlanWorkPackage(index: 1, title: 't', files: ['p/lib/new.dart']);
      final e = estimateWpOutput(wp, const []);
      expect(e.tokens, 1950 + kSummaryOverheadTokens);
      expect(e.entries.single.role, 'new');
      final custom = estimateWpOutput(wp, const [], newFileAllowanceChars: 12000);
      expect(custom.tokens, 3900 + kSummaryOverheadTokens);
    });

    test('hub files count 30 percent', () {
      const wp = PlanWorkPackage(index: 1, title: 't', hubFiles: ['p/lib/hub.dart']);
      final e = estimateWpOutput(wp, [_file('p/lib/hub.dart', 10000)]);
      expect(e.tokens, 975 + kSummaryOverheadTokens);
      expect(e.hub.single.path, 'p/lib/hub.dart');
      expect(fitsBudget(e, 2475), isTrue);
      expect(fitsBudget(e, 2474), isFalse);
    });
  });

  group('proposeWpSplit', () {
    test('keeps each chunk under budget and pairs test with source', () {
      const wp = PlanWorkPackage(
        index: 1,
        title: 't',
        files: ['p/lib/src/a.dart', 'p/lib/src/b.dart', 'p/lib/src/c.dart', 'p/test/a_test.dart'],
      );
      final files = [
        _file('p/lib/src/a.dart', 8000),
        _file('p/lib/src/b.dart', 8000),
        _file('p/lib/src/c.dart', 8000),
        _file('p/test/a_test.dart', 4000),
      ];
      const budget = 6000;
      final proposal = proposeWpSplit(wp, files, budget);
      expect(proposal.needsNoSplit, isFalse);
      expect(proposal.fits, isTrue);
      expect(proposal.chunks, hasLength(3));
      for (final c in proposal.chunks) {
        expect(c.tokens, lessThanOrEqualTo(budget));
      }
      final withTest = proposal.chunks.firstWhere((c) => c.files.contains('p/test/a_test.dart'));
      expect(withTest.files, contains('p/lib/src/a.dart'));
      final all = [for (final c in proposal.chunks) ...c.files]..sort();
      expect(all, [...wp.files]..sort());
    });

    test('reports a single file over budget as unsplittable', () {
      const wp = PlanWorkPackage(index: 1, title: 't', files: ['p/lib/huge.dart', 'p/lib/small.dart']);
      final files = [_file('p/lib/huge.dart', 40000), _file('p/lib/small.dart', 2000)];
      final proposal = proposeWpSplit(wp, files, 6000);
      expect(proposal.fits, isFalse);
      expect(proposal.unsplittable.single.path, 'p/lib/huge.dart');
      expect(proposal.chunks.single.files, ['p/lib/small.dart']);
    });
  });
}
