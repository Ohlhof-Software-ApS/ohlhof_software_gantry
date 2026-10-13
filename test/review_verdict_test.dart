import 'package:ohlhof_software_gantry/gantry.dart';
import 'package:test/test.dart';

const _major = ReviewFinding(severity: 'major', text: 'a path check that can never fail', citation: 'pkg/lib/a.dart:3');
const _blocker = ReviewFinding(severity: 'blocker', text: 'build breaks', citation: 'pkg/lib/a.dart:1');
const _minor = ReviewFinding(severity: 'minor', text: 'naming nit', citation: 'pkg/lib/a.dart:2');

const _d1 = RunDecision(id: 'd1', text: 'Auth via bearer token');
const _d2 = RunDecision(id: 'd2', text: 'Retries capped at three');

const _covered = ReviewCoverageRow(decisionId: 'd1', status: 'covered', evidence: ['pkg/lib/a.dart:3']);
const _partial = ReviewCoverageRow(decisionId: 'd1', status: 'partial', note: 'no test exercises it');
const _uncovered = ReviewCoverageRow(decisionId: 'd1', status: 'uncovered', note: 'only an assertion that cannot fail');

Map<String, dynamic> _reducer({
  int passed = 1,
  List<Object?> coverage = const [],
  List<Object?> followUps = const [],
  List<Object?> seams = const [],
  bool withCoverageKey = true,
}) => {
  'verdict': 'v',
  'passed': passed,
  'seamConflicts': seams,
  if (withCoverageKey) 'coverage': coverage,
  'followUpWorkPackages': followUps,
  'manualTasksToVerify': <Object?>[],
  'lessonCandidates': <Object?>[],
};

void main() {
  group('computeReviewVerdict', () {
    test('majors only: red with the default failOn, green with failOn [blocker]', () {
      final red = computeReviewVerdict(finalGatesRed: false, findings: const [_major, _minor]);
      expect(red.passed, isFalse);
      expect(red.reasons.join(' '), contains('1 major finding(s)'));
      expect(kDefaultReviewFailOn, ['blocker', 'major']);

      final green = computeReviewVerdict(finalGatesRed: false, findings: const [_major, _minor], failOn: const ['blocker']);
      expect(green.passed, isTrue);
      expect(green.reasons, isEmpty);
    });

    test('a blocker fails with failOn [blocker]; minors fail only when listed', () {
      expect(computeReviewVerdict(finalGatesRed: false, findings: const [_blocker], failOn: const ['blocker']).passed, isFalse);
      expect(computeReviewVerdict(finalGatesRed: false, findings: const [_minor]).passed, isTrue);
      expect(
        computeReviewVerdict(finalGatesRed: false, findings: const [_minor], failOn: const ['blocker', 'major', 'minor']).passed,
        isFalse,
      );
    });

    test('a red final gate and a reducer NOT PASSED always fail', () {
      final gate = computeReviewVerdict(finalGatesRed: true, failOn: const []);
      expect(gate.passed, isFalse);
      expect(gate.reasons, contains('a final gate is red'));
      expect(computeReviewVerdict(finalGatesRed: false, reducerPassed: false).passed, isFalse);
    });

    test('coverage: uncovered is always red, partial counts as major, covered is green', () {
      expect(computeReviewVerdict(finalGatesRed: false, coverage: const [_covered]).passed, isTrue);

      final uncovered = computeReviewVerdict(finalGatesRed: false, coverage: const [_uncovered], failOn: const ['blocker']);
      expect(uncovered.passed, isFalse);
      expect(uncovered.reasons.single, contains('uncovered: d1'));

      final partial = computeReviewVerdict(finalGatesRed: false, coverage: const [_partial]);
      expect(partial.passed, isFalse);
      expect(partial.reasons.single, contains('partially covered'));
      expect(computeReviewVerdict(finalGatesRed: false, coverage: const [_partial], failOn: const ['blocker']).passed, isTrue);
    });

    test('a seam conflict counts as major', () {
      expect(computeReviewVerdict(finalGatesRed: false, seamConflicts: const ['api vs app']).passed, isFalse);
      expect(
        computeReviewVerdict(finalGatesRed: false, seamConflicts: const ['api vs app'], failOn: const ['blocker']).passed,
        isTrue,
      );
    });
  });

  group('coverage rows', () {
    test('normalize: one row per decision, missing rows uncovered, unknown ids dropped', () {
      final rows = ReviewCoverageRow.parseList([
        {'decisionId': 'd1', 'status': 'covered', 'evidence': ['pkg/lib/a.dart:3'], 'note': 'ok'},
        {'decisionId': 'zz', 'status': 'covered', 'evidence': <Object?>[], 'note': ''},
      ]);
      final n = ReviewCoverageRow.normalize(rows, const [_d1, _d2]);
      expect(n.rows.map((r) => r.decisionId), ['d1', 'd2']);
      expect(n.rows.first.status, 'covered');
      expect(n.rows.last.status, 'uncovered');
      expect(n.notes.join(' '), contains('zz'));
      expect(n.notes.join(' '), contains('d2'));
    });

    test('an unknown status counts as uncovered; evidence may come as a string', () {
      final row = ReviewCoverageRow.fromJson({'decisionId': 'd1', 'status': 'mostly', 'evidence': 'pkg/lib/a.dart:3, pkg/lib/a.dart:4'});
      expect(row.status, 'uncovered');
      expect(row.note, contains('mostly'));
      expect(row.evidence, ['pkg/lib/a.dart:3', 'pkg/lib/a.dart:4']);
    });

    test('evidence citations are validated; covered without valid evidence becomes partial', () {
      const attached = {'pkg/lib/a.dart': 10};
      final v = ReviewCoverageRow.validateEvidence(const [
        ReviewCoverageRow(decisionId: 'd1', status: 'covered', evidence: ['pkg/lib/a.dart:3', 'pkg/lib/ghost.dart:1']),
        ReviewCoverageRow(decisionId: 'd2', status: 'covered', evidence: ['pkg/lib/a.dart:99']),
      ], attached);
      expect(v.rows.first.status, 'covered');
      expect(v.rows.first.evidence, ['pkg/lib/a.dart:3']);
      expect(v.rows.last.status, 'partial');
      expect(v.rows.last.evidence, isEmpty);
      expect(v.rejected, hasLength(2));
      expect(ReviewCoverageRow.toMarkdown(v.rows, const [_d1, _d2]), contains('| d2 | Retries capped at three | PARTIAL |'));
    });

    test('mapper contributions parse and invalid citations are blanked', () {
      final out = ReviewMapOutput.parse({
        'findings': <Object?>[],
        'assumptionsAboutOtherModules': <Object?>[],
        'decisionContributions': [
          {'decisionId': 'd1', 'contribution': 'token check', 'citation': 'pkg/lib/a.dart:3', 'test': 'pkg/test/ghost_test.dart:1'},
        ],
        'summary': 's',
      }, project: 'pkg');
      final v = ReviewDecisionContribution.validate(out.contributions, const {'pkg/lib/a.dart': 10});
      expect(v.kept.single.citation, 'pkg/lib/a.dart:3');
      expect(v.kept.single.isTested, isFalse);
      expect(v.rejected.single['citation'], 'pkg/test/ghost_test.dart:1');
      expect(out.withContributions(v.kept).toMarkdown(), contains('[d1] token check (code: pkg/lib/a.dart:3; test: none)'));
    });
  });

  group('enforce', () {
    test('no decisions: no coverage rows and the verdict follows gates, reducer and failOn', () {
      final parsed = ReviewReduceOutput.parse(_reducer(withCoverageKey: false));
      expect(parsed.coverage, isEmpty);
      final green = parsed.enforce(finalGatesRed: false, findings: const [_minor]);
      expect(green.passed, isTrue);
      expect(green.coverage, isEmpty);
      expect(green.toolNotes, isEmpty);

      final red = parsed.enforce(finalGatesRed: false, findings: const [_major]);
      expect(red.passed, isFalse);
      expect(red.toolNotes.join(' '), contains('NOT PASSED'));
      expect(parsed.enforce(finalGatesRed: false, findings: const [_major], failOn: const ['blocker']).passed, isTrue);

      final gate = parsed.enforce(finalGatesRed: true, findings: const []);
      expect(gate.passed, isFalse);
      expect(gate.toolNotes.single, contains('a final gate is red - NOT PASSED'));

      expect(ReviewReduceOutput.parse(_reducer(passed: 0)).enforce(finalGatesRed: false, findings: const []).passed, isFalse);
    });

    test('decisions: a partial row fails by default and allows a major follow-up', () {
      final parsed = ReviewReduceOutput.parse(_reducer(
        coverage: [
          {'decisionId': 'd1', 'status': 'partial', 'evidence': ['pkg/lib/a.dart:3'], 'note': 'no test'},
        ],
        followUps: [
          {'title': '[major] add a test for d1'},
          {'title': 'polish'},
        ],
      ));
      final e = parsed.enforce(finalGatesRed: false, findings: const [], decisions: const [_d1]);
      expect(e.passed, isFalse);
      expect(e.coverage.single.status, 'partial');
      expect(e.followUps.single.title, '[major] add a test for d1');
      expect(e.droppedFollowUps, ['polish']);
      expect(e.verdictReasons.join(' '), contains('d1'));

      final lenient = parsed.enforce(finalGatesRed: false, findings: const [], decisions: const [_d1], failOn: const ['blocker']);
      expect(lenient.passed, isTrue);
    });

    test('decisions: a decision the reducer omits is uncovered and red even with failOn [blocker]', () {
      final parsed = ReviewReduceOutput.parse(_reducer());
      final e = parsed.enforce(finalGatesRed: false, findings: const [], decisions: const [_d1], failOn: const ['blocker']);
      expect(e.passed, isFalse);
      expect(e.coverage.single.isUncovered, isTrue);
    });

    test('the reducer input lists the decisions to cover only when there are some', () {
      final withDecisions = ReviewReducePart.buildInput(
        intent: 'i',
        maps: const [],
        seams: '',
        finalGates: '',
        finalGatesRed: false,
        planOverview: 'p',
        coverDecisions: const [_d1],
      );
      expect(withDecisions, contains('DECISIONS TO COVER'));
      expect(withDecisions, contains('- [d1] Auth via bearer token'));
      final without = ReviewReducePart.buildInput(
        intent: 'i',
        maps: const [],
        seams: '',
        finalGates: '',
        finalGatesRed: false,
        planOverview: 'p',
      );
      expect(without, isNot(contains('DECISIONS TO COVER')));
    });
  });
}
