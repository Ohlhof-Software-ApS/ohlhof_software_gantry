import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_steps/gantry_steps.dart';
import 'package:test/test.dart';

void main() {
  const wp = PlanWorkPackage(
    index: 3,
    title: 'Completeness',
    files: ['app/lib/a.dart', 'app/lib/b.dart', './app/test/a_test.dart'],
    hubFiles: ['app/lib/hub.dart'],
  );

  group('completeness check', () {
    test('all owned files delivered -> no signature', () {
      final missing = WpExecutor.missingOwnedFiles(
        wp,
        delivered: ['app/lib/a.dart', 'app/lib/b.dart', 'app/test/a_test.dart'],
      );
      expect(missing, isEmpty);
      expect(WpExecutor.completenessSignatures(missing), isEmpty);
      expect(WpExecutor.completenessOutputForModel(missing), isEmpty);
    });

    test('hub files are exempt and deleted files count as delivered', () {
      final missing = WpExecutor.missingOwnedFiles(
        wp,
        delivered: ['app/lib/a.dart', 'app/test/a_test.dart'],
        unchanged: const [],
      );
      expect(missing, ['app/lib/b.dart']);
      expect(missing, isNot(contains('app/lib/hub.dart')));
      final withDelete = WpExecutor.missingOwnedFiles(
        wp,
        delivered: ['app/lib/a.dart', 'app/lib/b.dart', 'app/test/a_test.dart'],
      );
      expect(withDelete, isEmpty);
    });

    test('one missing owned file -> red signature and the fix-round input names it', () {
      final missing = WpExecutor.missingOwnedFiles(wp, delivered: ['app/lib/a.dart', 'app/lib/b.dart']);
      expect(missing, ['app/test/a_test.dart']);

      final sigs = WpExecutor.completenessSignatures(missing);
      expect(sigs, hasLength(1));
      expect(sigs.single.tool, kCompletenessTool);
      expect(sigs.single.code, kFileNotDeliveredCode);
      expect(sigs.single.file, 'app/test/a_test.dart');
      expect(sigs.single.message, 'app/test/a_test.dart');

      final text = WpExecutor.completenessOutputForModel(missing);
      expect(text, contains('app/test/a_test.dart'));
      expect(text, contains(kFileNotDeliveredCode));

      final input = ImplementPart.buildInput(
        intent: 'intent',
        wp: wp,
        writePolicy: '',
        contextExplanation: '',
        attempt: 2,
        gateOutput: text,
      );
      expect(input, contains('FIX ROUND 2'));
      expect(input, contains('- app/test/a_test.dart [file_not_delivered] app/test/a_test.dart'));
    });

    test('owned file listed as unchanged with a reason -> green', () {
      final output = ImplementOutput.parse({
        'files': [
          {'fileName': 'app/lib/a.dart', 'code': 'void a() {}'},
        ],
        'unchangedFiles': [
          {'path': 'app/lib/b.dart', 'reason': 'already satisfies the package'},
          {'path': 'app/test/a_test.dart', 'reason': 'tests still match'},
          {'path': 'app/lib/c.dart', 'reason': ''},
        ],
      });
      expect(output.unchangedFiles.map((u) => u.path), ['app/lib/b.dart', 'app/test/a_test.dart']);
      expect(output.unchangedFiles.first.reason, 'already satisfies the package');

      final missing = WpExecutor.missingOwnedFiles(
        wp,
        delivered: [for (final f in output.files) f.fileName],
        unchanged: [for (final u in output.unchangedFiles) u.path],
      );
      expect(missing, isEmpty);
    });

    test('unchanged entry without a reason does not count', () {
      final output = ImplementOutput.parse({
        'unchangedFiles': [
          {'path': 'app/lib/b.dart', 'reason': '  '},
        ],
      });
      expect(output.unchangedFiles, isEmpty);
      final missing = WpExecutor.missingOwnedFiles(
        wp,
        delivered: ['app/lib/a.dart', 'app/test/a_test.dart'],
        unchanged: [for (final u in output.unchangedFiles) u.path],
      );
      expect(missing, ['app/lib/b.dart']);
    });

    test('old responses without unchangedFiles still parse', () {
      final output = ImplementOutput.parse({'files': [], 'summary': 'x'});
      expect(output.unchangedFiles, isEmpty);
      expect(const ImplementPart().properties.map((p) => p.name), contains('unchangedFiles'));
    });

    test('WpResult JSON lists unchanged files with reasons and missing files', () {
      const result = WpResult(
        index: 3,
        title: 'Completeness',
        red: true,
        unchangedFiles: [UnchangedFile(path: 'app/lib/b.dart', reason: 'already correct')],
        missingFiles: ['app/test/a_test.dart'],
      );
      final json = result.toJson();
      expect(json['unchanged'], [
        {'path': 'app/lib/b.dart', 'reason': 'already correct'},
      ]);
      expect(json['missing'], ['app/test/a_test.dart']);
    });
  });
}
