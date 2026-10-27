import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:test/test.dart';

Map<String, dynamic> _machine({Map<String, dynamic>? limits, Map<String, dynamic>? models}) => {
  'gantry': 0,
  'name': 'test',
  'home': '/tmp/gantry-home',
  'providers': {
    'gemini': {'kind': 'gemini', 'keyEnv': 'GEMINI_KEY'},
  },
  'limits': ?limits,
  'models': ?models,
};

Map<String, dynamic> _run(Object reviewStep) => {
  'gantry': 0,
  'run': 'r',
  'intent': 'Review it.',
  'workspace': 'w',
  'routing': {'default': 'gemini:gemini-x'},
  'steps': [reviewStep],
};

List<ValidationIssue> _warnings(List<ValidationIssue> issues) => issues.where((i) => !i.isError).toList();

List<ValidationIssue> _errors(List<ValidationIssue> issues) => issues.where((i) => i.isError).toList();

void main() {
  group('token ratio', () {
    test('estimates with the default 2.2 and with an explicit ratio', () {
      expect(kDefaultCharsPerToken, 2.2);
      expect(estimateTokensForChars(2447503), 1112502);
      expect(estimateTokensForChars(2447503, charsPerToken: 4), 611876);
      expect(estimateTokensForChars(0), 0);
      expect(estimateTokensForChars(-5), 0);
      expect(estimateTokensForChars(22, charsPerToken: 0), 10);
      expect(estimateTokensForChars(22, charsPerToken: double.nan), 10);
      expect(estimateTextTokens('a' * 22), 10);
      expect(estimateTextsTokens(['a' * 11, 'b' * 11]), 10);
    });
  });

  group('review budget', () {
    test('run file wins over machine, machine over the default; non-positive values are ignored', () {
      expect(kDefaultReviewBudgetTokens, 700000);
      expect(resolveReviewBudgetTokens(runValue: 300000, machineValue: 500000), 300000);
      expect(resolveReviewBudgetTokens(machineValue: 500000), 500000);
      expect(resolveReviewBudgetTokens(), 700000);
      expect(resolveReviewBudgetTokens(runValue: 0, machineValue: 500000), 500000);
      expect(resolveReviewBudgetTokens(runValue: 0, machineValue: 0), 700000);
    });

    test('machine limits default without a limits section', () {
      final issues = <ValidationIssue>[];
      final machine = MachineConfig.fromMap(_machine(), 'machine.yaml', issues)!;
      expect(machine.limits.charsPerToken, 2.2);
      expect(machine.limits.reviewBudgetTokens, 700000);
      expect(issues, isEmpty);
    });

    test('machine limits parse charsPerToken and reviewBudgetTokens without warnings', () {
      final issues = <ValidationIssue>[];
      final machine = MachineConfig.fromMap(
        _machine(limits: {'charsPerToken': 3.0, 'reviewBudgetTokens': 500000}),
        'machine.yaml',
        issues,
      )!;
      expect(machine.limits.charsPerToken, 3.0);
      expect(machine.limits.reviewBudgetTokens, 500000);
      expect(_warnings(issues), isEmpty);
      expect(_errors(issues), isEmpty);

      final intIssues = <ValidationIssue>[];
      final intRatio = MachineConfig.fromMap(_machine(limits: {'charsPerToken': 3}), 'machine.yaml', intIssues)!;
      expect(intRatio.limits.charsPerToken, 3.0);
      expect(intIssues, isEmpty);
    });

    test('invalid machine values are errors and fall back to the defaults', () {
      final issues = <ValidationIssue>[];
      final machine = MachineConfig.fromMap(
        _machine(limits: {'charsPerToken': 0, 'reviewBudgetTokens': 0}),
        'machine.yaml',
        issues,
      )!;
      expect(machine.limits.charsPerToken, 2.2);
      expect(machine.limits.reviewBudgetTokens, 700000);
      expect(_errors(issues).map((i) => i.keyPath), containsAll(['limits.charsPerToken', 'limits.reviewBudgetTokens']));
    });

    test('run file review.reviewBudgetTokens is parsed without an unknown-key warning; missing is null', () {
      final issues = <ValidationIssue>[];
      final run = RunConfig.fromMap(_run({'review': {'reviewBudgetTokens': 300000}}), 'r.run.yaml', issues)!;
      final spec = run.stepsOf<ReviewSpec>().single;
      expect(spec.reviewBudgetTokens, 300000);
      expect(issues, isEmpty);
      expect(resolveReviewBudgetTokens(runValue: spec.reviewBudgetTokens, machineValue: 500000), 300000);

      final plainIssues = <ValidationIssue>[];
      final plain = RunConfig.fromMap(_run('review'), 'r.run.yaml', plainIssues)!;
      expect(plain.stepsOf<ReviewSpec>().single.reviewBudgetTokens, isNull);
      expect(plainIssues, isEmpty);

      final badIssues = <ValidationIssue>[];
      final bad = RunConfig.fromMap(_run({'review': {'reviewBudgetTokens': 0}}), 'r.run.yaml', badIssues)!;
      expect(bad.stepsOf<ReviewSpec>().single.reviewBudgetTokens, isNull);
      expect(_errors(badIssues).single.keyPath, 'steps[0].review.reviewBudgetTokens');
    });
  });

  group('review warn limit', () {
    test('defaults to 500000 without a value', () {
      expect(kDefaultReviewWarnTokens, 500000);
      expect(const MachineLimits().reviewWarnTokens, 500000);
      expect(MachineLimits.fromReader(null).reviewWarnTokens, 500000);
      final issues = <ValidationIssue>[];
      final machine = MachineConfig.fromMap(_machine(), 'machine.yaml', issues)!;
      expect(machine.limits.reviewWarnTokens, 500000);
      expect(issues, isEmpty);
    });

    test('a configured limits.reviewWarnTokens is parsed without warnings', () {
      final issues = <ValidationIssue>[];
      final machine = MachineConfig.fromMap(_machine(limits: {'reviewWarnTokens': 120000}), 'machine.yaml', issues)!;
      expect(machine.limits.reviewWarnTokens, 120000);
      expect(machine.limits.reviewBudgetTokens, 700000);
      expect(issues, isEmpty);
    });

    test('an invalid value is an error and falls back to the default', () {
      final issues = <ValidationIssue>[];
      final machine = MachineConfig.fromMap(_machine(limits: {'reviewWarnTokens': 0}), 'machine.yaml', issues)!;
      expect(machine.limits.reviewWarnTokens, 500000);
      expect(_errors(issues).map((i) => i.keyPath), contains('limits.reviewWarnTokens'));
    });

    test('resolveReviewWarnTokens uses a positive machine value, else the default', () {
      expect(resolveReviewWarnTokens(), 500000);
      expect(resolveReviewWarnTokens(machineValue: 7), 7);
      expect(resolveReviewWarnTokens(machineValue: 0), 500000);
      expect(resolveReviewWarnTokens(machineValue: -3), 500000);
    });

    test('estimateReviewInputTokens sums unit and surface chars and adds the allowance', () {
      expect(estimateReviewInputTokens(unitChars: 400, surfaceChars: 0, charsPerToken: 4.0, allowanceTokens: 0), 100);
      expect(estimateReviewInputTokens(unitChars: 200, surfaceChars: 200, charsPerToken: 4.0, allowanceTokens: 0), 100);
      expect(
        estimateReviewInputTokens(unitChars: 400, surfaceChars: 0, charsPerToken: 4.0),
        100 + kReviewPromptAllowanceTokens,
      );
      expect(estimateReviewInputTokens(unitChars: -10, surfaceChars: -10, allowanceTokens: -5), 0);
    });
  });

  group('route input limit', () {
    test('built-in profile and a parsed profile', () {
      expect(kDefaultInputLimitTokens, 1000000);
      expect(ModelProfile.builtIn.effectiveInputLimitTokens, 1000000);
      final issues = <ValidationIssue>[];
      final profile = ModelProfile.fromValue(
        'gemini:gemini-x',
        {'inputLimitTokens': 200000},
        'machine.yaml',
        'models.gemini:gemini-x',
        issues,
      )!;
      expect(profile.inputLimitTokens, 200000);
      expect(profile.effectiveInputLimitTokens, 200000);
      expect(issues, isEmpty);

      final badIssues = <ValidationIssue>[];
      final bad = ModelProfile.fromValue('gemini', {'inputLimitTokens': 0}, 'machine.yaml', 'models.gemini', badIssues)!;
      expect(bad.inputLimitTokens, isNull);
      expect(bad.effectiveInputLimitTokens, 1000000);
      expect(_errors(badIssues).single.keyPath, 'models.gemini.inputLimitTokens');
    });

    test('MachineConfig.inputLimitFor resolves per route with the default as fallback', () {
      final issues = <ValidationIssue>[];
      final machine = MachineConfig.fromMap(
        _machine(models: {
          'gemini:gemini-x': {'inputLimitTokens': 200000},
        }),
        'machine.yaml',
        issues,
      )!;
      expect(issues, isEmpty);
      expect(machine.inputLimitFor('gemini:gemini-x'), 200000);
      expect(machine.inputLimitFor('gemini:gemini-y'), 1000000);
      expect(machine.inputLimitFor('claude:opus'), 1000000);
    });
  });

  test('existing configs without the new keys parse without warnings', () {
    final machineIssues = <ValidationIssue>[];
    MachineConfig.fromMap(
      _machine(
        limits: {'maxConcurrentRuns': 3, 'commandTimeout': '10m'},
        models: {
          'gemini': {'maxOutputTokens': 60000},
        },
      ),
      'machine.yaml',
      machineIssues,
    );
    expect(machineIssues, isEmpty);
    final runIssues = <ValidationIssue>[];
    RunConfig.fromMap(_run({'review': {'fixRounds': 0, 'failOn': ['blocker']}}), 'r.run.yaml', runIssues);
    expect(runIssues, isEmpty);
  });
}
