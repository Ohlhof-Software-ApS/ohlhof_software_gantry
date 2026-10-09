import '../config/run_config.dart';
import '../engine/step_context.dart';

/// Placeholder for a step type this build does not implement yet.
class NotAvailableStep implements RunStep {
  /// Creates the placeholder for [type].
  const NotAvailableStep(this.type);

  @override
  final String type;

  @override
  Future<StepOutcome> run(StepContext ctx) async =>
      StepOutcome.failed('step $type not available in this build yet');
}

/// The report step of this build: writes the minimal REPORT.md and
/// succeeds. The engine rewrites the minimal report with the final status
/// at the end of the run (artifact `reportIsMinimal`).
class MinimalReportStep implements RunStep {
  /// Creates the step.
  const MinimalReportStep();

  @override
  String get type => 'report';

  @override
  Future<StepOutcome> run(StepContext ctx) async {
    ctx.folder.writeMinimalReport(
      ctx.state,
      'Minimal report (this build has no full report step yet); the final status is filled in at the end of the run.',
    );
    return const StepOutcome.succeeded(
      note: 'minimal REPORT.md written',
      artifacts: {'reportIsMinimal': true, 'reportPath': 'REPORT.md'},
    );
  }
}

/// Maps step specs to implementations. Hub file: later work packages
/// replace single branches of [create].
class StepRegistry {
  /// Creates the registry.
  const StepRegistry();

  /// The implementation of [spec].
  RunStep create(StepSpec spec) => switch (spec) {
    ReportSpec() => const MinimalReportStep(),
    _ => NotAvailableStep(spec.type),
  };
}
