import 'package:ohlhof_software_gantry/gantry.dart';
import 'package:test/test.dart';

void main() {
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
