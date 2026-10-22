import 'package:ohlhof_software_gantry/gantry.dart';
import 'package:test/test.dart';

const _implementRed = StepResult(index: 1, type: 'implement', status: 'red');
const _gateRed = StepResult(index: 2, type: 'gate', status: 'red');
const _triageRed = StepResult(index: 3, type: 'triage', status: 'red');
const _reviewOk = StepResult(index: 4, type: 'review', status: 'succeeded');
const _report = StepResult(index: 5, type: 'report', status: 'succeeded');

void main() {
  group('computeRunStatus', () {
    test('accepted review with green final gates ends succeeded despite earlier red attempts', () {
      final r = computeRunStatus(
        cancelled: false,
        aborted: false,
        results: const [_implementRed, _gateRed, _triageRed, _reviewOk, _report],
        blackboard: {'finalGatesRed': false, ReviewStep.needsChangesKey: false},
      );
      expect(r.status, RunStatus.succeeded);
      expect(r.reason, isNull);

      final absent = computeRunStatus(
        cancelled: false,
        aborted: false,
        results: const [_implementRed, _gateRed, _triageRed, _reviewOk, _report],
        blackboard: const <String, Object?>{},
      );
      expect(absent.status, RunStatus.succeeded);
    });

    test('red final gates still fail', () {
      final r = computeRunStatus(
        cancelled: false,
        aborted: false,
        results: const [_implementRed, _gateRed, _triageRed, _reviewOk, _report],
        blackboard: const {'finalGatesRed': true},
      );
      expect(r.status, RunStatus.failed);
      expect(r.reason, 'red outcomes remain');
    });

    test('no succeeded review: red implement still fails', () {
      final r = computeRunStatus(
        cancelled: false,
        aborted: false,
        results: const [_implementRed],
        blackboard: const <String, Object?>{},
      );
      expect(r.status, RunStatus.failed);
      expect(r.reason, 'red outcomes remain');
    });

    test('red review plus red implement fails', () {
      final r = computeRunStatus(
        cancelled: false,
        aborted: false,
        results: const [_implementRed, StepResult(index: 4, type: 'review', status: 'red')],
        blackboard: const <String, Object?>{},
      );
      expect(r.status, RunStatus.failed);
    });

    test('a red step after the succeeded review fails', () {
      final r = computeRunStatus(
        cancelled: false,
        aborted: false,
        results: const [_reviewOk, StepResult(index: 6, type: 'gate', status: 'red')],
        blackboard: const <String, Object?>{},
      );
      expect(r.status, RunStatus.failed);
    });

    test('a red capture before the review still fails', () {
      final r = computeRunStatus(
        cancelled: false,
        aborted: false,
        results: const [StepResult(index: 0, type: 'capture', status: 'red'), _reviewOk],
        blackboard: const <String, Object?>{},
      );
      expect(r.status, RunStatus.failed);
    });

    test('a human-stopped review still ends needs_changes', () {
      final r = computeRunStatus(
        cancelled: false,
        aborted: false,
        results: const [StepResult(index: 4, type: 'review', status: 'red')],
        blackboard: {ReviewStep.needsChangesKey: true, 'finalGatesRed': false},
      );
      expect(r.status, RunStatus.needsChanges);
    });
  });

  group('accepted findings section', () {
    test('lists the accepted findings', () {
      final text = ReportBuilder.acceptedFindingsSection({
        ReviewStep.acceptedFindingsKey: ['[major] missing guard (proj/lib/a.dart)', '[blocker] x'],
      });
      expect(text, contains('Accepted findings (accepted by a human):'));
      expect(text, contains('- [major] missing guard (proj/lib/a.dart)'));
      expect(text, contains('- [blocker] x'));
      expect(text.endsWith('\n'), isTrue);
    });

    test('empty blackboard gives an empty section', () {
      expect(ReportBuilder.acceptedFindingsSection(const <String, Object?>{}), '');
      expect(
        ReportBuilder.acceptedFindingsSection({
          ReviewStep.reviewKey: {'accepted': true},
        }),
        '',
      );
    });

    test('falls back to an accepted list in the review record', () {
      final text = ReportBuilder.acceptedFindingsSection({
        ReviewStep.reviewKey: {
          'accepted': ['[major] from record'],
        },
      });
      expect(text, contains('Accepted findings (accepted by a human):'));
      expect(text, contains('- [major] from record'));
    });
  });
}
