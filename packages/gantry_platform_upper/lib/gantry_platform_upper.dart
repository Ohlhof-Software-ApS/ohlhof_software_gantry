/// Platform services above the kernel: context selection and surface extraction, contract diffs, gates and
/// diagnostics, runners, the sandbox applier and workspace sandbox, the merge hook and the findings ledger.
library;

export 'src/context/barrel_surface.dart';
export 'src/context/context_selector.dart';
export 'src/context/contract_diff.dart';
export 'src/context/decision_block.dart';
export 'src/context/import_resolver.dart';
export 'src/context/knowledge_projection.dart';
export 'src/context/output_estimate.dart';
export 'src/context/snapshot_reader.dart';
export 'src/context/surface_extractor.dart';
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
