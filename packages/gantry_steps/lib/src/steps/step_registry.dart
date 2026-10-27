import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_kernel/gantry_platform_kernel.dart';

import 'capture_step.dart';
import 'gate_step.dart';
import 'implement/implement_step.dart';
import 'investigate/investigate_step.dart';
import 'report_step.dart';
import 'review/review_step.dart';
import 'triage/triage_step.dart';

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

/// A report step that only writes the minimal REPORT.md and succeeds. The
/// engine rewrites the minimal report with the final status at the end of
/// the run (artifact `reportIsMinimal`). Kept for tests and fallbacks; the
/// registry uses the full ReportStep.
class MinimalReportStep implements RunStep {
  /// Creates the step.
  const MinimalReportStep();

  @override
  String get type => 'report';

  @override
  Future<StepOutcome> run(StepContext ctx) async {
    ctx.folder.writeMinimalReport(
      ctx.state,
      'Minimal report; the final status is filled in at the end of the run.',
    );
    return const StepOutcome.succeeded(
      note: 'minimal REPORT.md written',
      artifacts: {'reportIsMinimal': true, 'reportPath': 'REPORT.md'},
    );
  }
}

/// Maps step specs to implementations; the default step factory the shell injects into the engine. Hub file: later
/// work packages replace single branches of [create].
class StepRegistry implements StepFactory {
  /// Creates the registry.
  const StepRegistry();

  /// The implementation of [spec].
  @override
  RunStep create(StepSpec spec) => switch (spec) {
    InvestigateSpec s => InvestigateStep(s),
    CaptureSpec s => CaptureStep(s),
    ImplementSpec s => ImplementStep(s),
    GateSpec s => GateStep(s),
    TriageSpec s => TriageStep(s),
    ReviewSpec s => ReviewStep(s),
    ReportSpec s => ReportStep(s),
  };
}
