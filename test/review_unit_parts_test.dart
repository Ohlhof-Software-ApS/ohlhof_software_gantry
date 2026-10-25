import 'package:ohlhof_software_gantry/gantry.dart';
import 'package:test/test.dart';

String _mapper({String? unit, List<String>? unitsInFull, List<String>? surfaceUnits, bool explicit = false}) {
  if (!explicit) {
    return ReviewMapPart.buildInput(
      intent: 'Build it.',
      project: 'p',
      planOverview: 'Plan: x',
      diff: 'diff --git a/x b/x',
      gateLines: '',
      contextExplanation: 'ctx',
    );
  }
  return ReviewMapPart.buildInput(
    intent: 'Build it.',
    project: 'p',
    planOverview: 'Plan: x',
    diff: 'diff --git a/x b/x',
    gateLines: '',
    contextExplanation: 'ctx',
    unit: unit,
    unitsInFull: unitsInFull ?? const [],
    surfaceUnits: surfaceUnits ?? const [],
  );
}

String _reducer(List<ReviewMapOutput> maps) => ReviewReducePart.buildInput(
  intent: 'Build it.',
  maps: maps,
  seams: '',
  finalGates: '',
  finalGatesRed: false,
  planOverview: 'Plan: x',
);

void main() {
  group('mapper input', () {
    test('without a unit it equals the input of the old signature', () {
      final old = _mapper();
      final explicit = _mapper(explicit: true);
      expect(explicit, old);
      expect(old, contains('Every file of it is attached in full'));
      expect(old, contains('### REVIEW MAP — project p ###'));
      expect(old, isNot(contains(kReviewSurfaceOnlyInstruction)));
      expect(old, isNot(contains(kUnverifiedSurfacePrefix)));
    });

    test('with unit a it names the unit, the units in full, the surface units and the surface-only rule', () {
      final input = _mapper(explicit: true, unit: 'a', unitsInFull: ['a'], surfaceUnits: ['b', 'rest']);
      expect(input, contains('### REVIEW MAP — project p, unit a ###'));
      expect(input, contains('unit a attached in full'));
      expect(input, contains(kReviewSurfaceOnlyInstruction));
      expect(kReviewSurfaceOnlyInstruction, contains(kUnverifiedSurfacePrefix));
      final surfaceLine = input.split('\n').firstWhere((l) => l.startsWith('Units of this project seen only as surface'));
      expect(surfaceLine, contains('b'));
      expect(surfaceLine, contains('rest'));
      expect(input, isNot(contains('Every file of it is attached in full')));
      expect(input, contains('### CONTEXT YOU HAVE ###'));
    });

    test('an empty unitsInFull defaults to the unit itself; no surface units reads none', () {
      final input = _mapper(explicit: true, unit: 'a');
      expect(input, contains('unit a attached in full'));
      expect(input, contains('(SURFACE MAP): none.'));
    });
  });

  group('reducer input', () {
    test('maps without a unit keep the old text', () {
      final input = _reducer(const [ReviewMapOutput(project: 'p', summary: 'sum')]);
      expect(input, contains('### MAPPER OUTPUTS (one per touched project) ###'));
      expect(input, isNot(contains(kReviewUnitSeamsHeading)));
      expect(input, contains('## Project: p\n'));
    });

    test('unit maps add the unit seams block and both dossiers', () {
      final input = _reducer(const [
        ReviewMapOutput(project: 'p', unit: 'a', summary: 'summary of unit a'),
        ReviewMapOutput(project: 'p', unit: 'b', summary: 'summary of unit b'),
      ]);
      expect(input, contains(kReviewUnitSeamsHeading));
      expect(input, contains('units reviewed separately: a, b'));
      expect(input, contains('### MAPPER OUTPUTS (one per touched project and unit) ###'));
      expect(input, contains('## Project: p / unit a'));
      expect(input, contains('## Project: p / unit b'));
      expect(input, contains('summary of unit a'));
      expect(input, contains('summary of unit b'));
      expect(input.indexOf('### END WORKSPACE SEAMS ###'), lessThan(input.indexOf(kReviewUnitSeamsHeading)));
    });
  });

  group('ReviewMapOutput', () {
    test('toJson carries the unit only for a unit review', () {
      expect(const ReviewMapOutput(project: 'p').toJson().containsKey('unit'), isFalse);
      final withUnit = ReviewMapOutput.parse(const {'summary': 's'}, project: 'p', unit: 'a');
      expect(withUnit.toJson()['unit'], 'a');
      expect(withUnit.withFindings(const []).unit, 'a');
      expect(withUnit.withContributions(const []).unit, 'a');
    });
  });
}
