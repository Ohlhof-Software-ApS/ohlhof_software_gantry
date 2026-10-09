/// Gantry - Ohlhof Software's run-file driven AI build engine (library).
///
/// The engine library never imports shelf or any HTTP-server package; the
/// CLI (`bin/gantry.dart`) and the server (`bin/server.dart`) are thin entry
/// points on top of it. Later work packages add their exports here.
library;

export 'src/cli/cli.dart';
export 'src/cli/doctor.dart';
export 'src/config/builtin_stacks.dart';
export 'src/config/config_bundle.dart';
export 'src/config/machine_config.dart';
export 'src/config/plan_config.dart';
export 'src/config/run_config.dart';
export 'src/config/stack_profile.dart';
export 'src/config/validation.dart';
export 'src/config/workspace_config.dart';
export 'src/config/yaml_loader.dart';
export 'src/context/context_selector.dart';
export 'src/context/import_resolver.dart';
export 'src/context/knowledge_projection.dart';
export 'src/context/snapshot_reader.dart';
export 'src/context/surface_extractor.dart';
export 'src/context/surface_map.dart';
export 'src/engine/ai_wiring.dart';
export 'src/engine/cancel_token.dart';
export 'src/engine/escalation.dart';
export 'src/engine/run_engine.dart';
export 'src/engine/run_state.dart';
export 'src/engine/step_context.dart';
export 'src/engine/stop_rules.dart';
export 'src/events/redaction.dart';
export 'src/events/run_event.dart';
export 'src/events/run_folder.dart';
export 'src/notify/run_notifier.dart';
export 'src/runners/local_runner.dart';
export 'src/runners/runner.dart';
export 'src/sandbox/command_allowlist.dart';
export 'src/sandbox/git_client.dart';
export 'src/sandbox/repo_cache.dart';
export 'src/sandbox/toolchain_resolver.dart';
export 'src/sandbox/workspace_sandbox.dart';
export 'src/steps/step_registry.dart';
