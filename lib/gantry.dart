/// Gantry - Ohlhof Software's run-file driven AI build engine (library).
///
/// The engine library never imports shelf or any HTTP-server package; the
/// CLI (`bin/gantry.dart`) and the server (`bin/server.dart`) are thin entry
/// points on top of it. The shelf parts of the server (api_router, auth,
/// html_view) are imported directly from lib/src/server by the server entry
/// point and are deliberately not exported here.
library;

export 'src/cli/cli.dart';
export 'src/cli/doctor.dart';
export 'src/config/builtin_stacks.dart';
export 'src/config/config_bundle.dart';
export 'src/config/machine_config.dart';
export 'src/config/model_profile.dart';
export 'src/config/plan_config.dart';
export 'src/config/review_units.dart';
export 'src/config/run_config.dart';
export 'src/config/stack_profile.dart';
export 'src/config/validation.dart';
export 'src/config/workspace_config.dart';
export 'src/config/yaml_loader.dart';
export 'src/context/context_selector.dart';
export 'src/context/contract_diff.dart';
export 'src/context/decision_block.dart';
export 'src/context/import_resolver.dart';
export 'src/context/knowledge_projection.dart';
export 'src/context/snapshot_reader.dart';
export 'src/context/surface_extractor.dart';
export 'src/context/surface_map.dart';
export 'src/context/token_estimate.dart';
export 'src/engine/ai_wiring.dart';
export 'src/engine/artifact_keys.dart';
export 'src/engine/cancel_token.dart';
export 'src/engine/escalation.dart';
export 'src/engine/merge_hook.dart';
export 'src/engine/run_engine.dart';
export 'src/engine/run_state.dart';
export 'src/engine/step_context.dart';
export 'src/engine/step_factory.dart';
export 'src/engine/stop_rules.dart';
export 'src/events/redaction.dart';
export 'src/events/run_event.dart';
export 'src/events/run_folder.dart';
export 'src/gates/blast_radius.dart';
export 'src/gates/diagnostics.dart';
export 'src/gates/gate_runner.dart';
export 'src/gates/import_manifest_check.dart';
export 'src/gates/red_first.dart';
export 'src/gates/seam_check.dart';
export 'src/knowledge/findings_ledger.dart';
export 'src/notify/run_notifier.dart';
export 'src/notify/smtp_notifier.dart';
export 'src/runners/codemagic_client.dart';
export 'src/runners/codemagic_runner.dart';
export 'src/runners/local_runner.dart';
export 'src/runners/runner.dart';
export 'src/sandbox/applier.dart';
export 'src/sandbox/command_allowlist.dart';
export 'src/sandbox/git_client.dart';
export 'src/sandbox/repo_cache.dart';
export 'src/sandbox/toolchain_resolver.dart';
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
