/// Gantry - Ohlhof Software's run-file driven AI build engine (library).
///
/// The engine library never imports shelf or any HTTP-server package; the
/// CLI (`bin/gantry.dart`) and the server (`bin/server.dart`) are thin entry
/// points on top of it. The shelf parts of the server (api_router, auth,
/// html_view) are imported directly from lib/src/server by the server entry
/// point and are deliberately not exported here.
library;

export 'package:gantry_platform_base/gantry_platform_base.dart';
export 'package:gantry_platform_kernel/gantry_platform_kernel.dart';
export 'package:gantry_platform_upper/gantry_platform_upper.dart'
    hide
        kNewFileAllowanceChars,
        kSummaryOverheadTokens,
        kHubOutputSharePercent,
        kOutputTokensPer40Chars,
        outputTokensForChars,
        OutputEstimateEntry,
        OutputEstimate,
        estimateTokensOfEntries,
        estimateWpOutput,
        fitsBudget,
        SplitChunk,
        SplitProposal,
        isTestPath,
        pairTestsWithSources,
        proposeWpSplit;

export 'src/cli/cli.dart';
export 'src/cli/doctor.dart';
export 'src/context/snapshot_reader.dart';
export 'src/engine/merge_hook.dart';
export 'src/gates/blast_radius.dart';
export 'src/gates/diagnostics.dart';
export 'src/gates/gate_runner.dart';
export 'src/gates/import_manifest_check.dart';
export 'src/gates/red_first.dart';
export 'src/gates/seam_check.dart';
export 'src/knowledge/findings_ledger.dart';
export 'src/runners/codemagic_client.dart';
export 'src/runners/codemagic_runner.dart';
export 'src/runners/local_runner.dart';
export 'src/runners/runner.dart';
export 'src/sandbox/applier.dart';
export 'src/sandbox/workspace_sandbox.dart';
export 'src/server/run_queue.dart';
export 'src/server/supervisor.dart';
export 'src/steps/capture_step.dart';
export 'src/steps/gate_step.dart';
export 'src/steps/implement/implement_parts.dart';
export 'src/steps/implement/implement_step.dart';
export 'src/steps/implement/manual_tasks.dart';
export 'src/steps/implement/wp_executor.dart';
export 'src/steps/investigate/dossier.dart';
export 'src/steps/investigate/investigate_part.dart';
export 'src/steps/investigate/investigate_step.dart';
export 'src/steps/investigate/investigate_tools.dart';
export 'src/steps/report_step.dart';
export 'src/steps/review/citation_validator.dart';
export 'src/steps/review/review_parts.dart';
export 'src/steps/review/review_step.dart';
export 'src/steps/step_registry.dart';
export 'src/steps/triage/triage_part.dart';
export 'src/steps/triage/triage_step.dart';
