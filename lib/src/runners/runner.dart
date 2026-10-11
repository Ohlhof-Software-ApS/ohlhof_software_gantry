import 'package:http/http.dart' as http;
import 'package:ohlhof_software_ai_core/workspace.dart' show ShellRunner;

import '../config/machine_config.dart';
import '../config/workspace_config.dart';
import '../engine/cancel_token.dart';
import '../engine/step_context.dart';
import '../sandbox/command_allowlist.dart';
import '../sandbox/git_client.dart';
import 'codemagic_runner.dart';
import 'local_runner.dart';

/// The outcome class of a runner job.
enum RunnerStatus {
  /// Every command exited 0.
  passed('passed'),

  /// A command exited non-zero.
  failed('failed'),

  /// The environment failed (runner unavailable, command not allowed, ...).
  envFailure('env_failure'),

  /// A command exceeded the timeout.
  timeout('timeout'),

  /// The run was cancelled.
  cancelled('cancelled');

  const RunnerStatus(this.jsonName);

  /// The name used in JSON and events.
  final String jsonName;
}

/// The last [lines] lines / [chars] chars of [text].
String tailLog(String text, {int lines = 200, int chars = 16000}) {
  final all = text.replaceAll('\r\n', '\n').split('\n');
  final start = all.length > lines ? all.length - lines : 0;
  var t = all.sublist(start).join('\n').trimRight();
  if (t.length > chars) t = t.substring(t.length - chars);
  return t;
}

/// One unit of work for a runner: resolved commands in a directory.
class RunnerJob {
  /// Creates a job.
  const RunnerJob({
    required this.runId,
    required this.jobId,
    required this.project,
    this.repoUrl = '',
    this.branch = '',
    required this.workingDirectory,
    required this.commands,
    this.env = const {},
    this.artifacts = const [],
    this.timeout = const Duration(minutes: 20),
  });

  /// Run id.
  final String runId;

  /// Job id (unique within the run).
  final String jobId;

  /// Project name.
  final String project;

  /// Repo URL (remote runners clone it).
  final String repoUrl;

  /// Branch to build (remote runners).
  final String branch;

  /// Directory the commands run in (local runner).
  final String workingDirectory;

  /// Already resolved command strings.
  final List<String> commands;

  /// Explicit environment.
  final Map<String, String> env;

  /// Artifact globs relative to [workingDirectory].
  final List<String> artifacts;

  /// Timeout per command.
  final Duration timeout;

  /// JSON representation (env values omitted).
  Map<String, Object?> toJson() => {
    'runId': runId,
    'jobId': jobId,
    'project': project,
    'repoUrl': repoUrl,
    'branch': branch,
    'workingDirectory': workingDirectory,
    'commands': commands,
    'envNames': env.keys.toList(),
    'artifacts': artifacts,
    'timeoutMs': timeout.inMilliseconds,
  };
}

/// What a runner returns.
class RunnerResult {
  /// Creates a result.
  const RunnerResult({
    required this.status,
    this.exitCode = -1,
    this.log = '',
    this.artifacts = const [],
    this.durationMs = 0,
  });

  /// The status.
  final RunnerStatus status;

  /// Exit code of the last command (-1 when none finished).
  final int exitCode;

  /// Log tail.
  final String log;

  /// Collected artifact paths.
  final List<String> artifacts;

  /// Wall time.
  final int durationMs;

  /// True for [RunnerStatus.passed].
  bool get passed => status == RunnerStatus.passed;

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'status': status.jsonName,
    'exitCode': exitCode,
    'durationMs': durationMs,
    'artifacts': artifacts,
    'log': log,
  };
}

/// Executes jobs somewhere (this machine, a CI service).
abstract class Runner {
  /// Runner id.
  String get id;

  /// Runs [job]; failures are data, never exceptions.
  Future<RunnerResult> run(RunnerJob job, CancelToken cancel);
}

/// Receives runner events (type + data) for the run trail.
typedef RunnerEventSink = void Function(String type, Map<String, Object?> data);

/// A runner that can report events (e.g. warnings) into the run trail.
abstract interface class EventAwareRunner {
  /// Binds [sink] (null unbinds; the runner then logs to stderr).
  void bindEvents(RunnerEventSink? sink);
}

/// A runner kind this build cannot execute; every job is an env failure.
class UnavailableRunner implements Runner {
  /// Creates the placeholder.
  const UnavailableRunner(this.id, this.reason);

  @override
  final String id;

  /// Why the runner is unavailable.
  final String reason;

  @override
  Future<RunnerResult> run(RunnerJob job, CancelToken cancel) async =>
      RunnerResult(status: RunnerStatus.envFailure, log: reason);
}

/// Dependencies runners are built from.
class RunnerDeps {
  /// Creates the deps; the optional ones feed remote runners (codemagic).
  const RunnerDeps({
    this.shell = const ShellRunner(),
    required this.allowlist,
    this.git,
    this.repoDirOf,
    this.workspace,
    this.home,
    this.environment = const {},
    this.httpClient,
  });

  /// The process runner.
  final ShellRunner shell;

  /// The command allowlist (final check before every command).
  final CommandAllowlist allowlist;

  /// Git client (push / delete of run branches).
  final GitClient? git;

  /// Project -> Gantry's cached clone (WorkspaceSandbox.repoDir).
  final String Function(String project)? repoDirOf;

  /// The workspace (codemagic bindings of the projects).
  final WorkspaceConfig? workspace;

  /// Gantry home (run folders).
  final String? home;

  /// Environment (runner tokens by name, GANTRY_PUBLIC_URL).
  final Map<String, String> environment;

  /// HTTP client for remote runners (tests inject a mock).
  final http.Client? httpClient;
}

/// Runner id -> runner, built from the machine config.
class RunnerRegistry {
  /// Creates a registry from [runners].
  RunnerRegistry(Map<String, Runner> runners) : _runners = Map.unmodifiable(runners);

  /// local -> LocalRunner, codemagic -> CodemagicRunner, other kinds ->
  /// UnavailableRunner.
  factory RunnerRegistry.fromMachine(MachineConfig machine, RunnerDeps deps) {
    final out = <String, Runner>{};
    for (final spec in machine.runners.values) {
      out[spec.id] = switch (spec.kind) {
        'local' => LocalRunner(id: spec.id, shell: deps.shell, allowlist: deps.allowlist),
        'codemagic' => CodemagicRunner.fromDeps(spec, deps),
        _ => UnavailableRunner(spec.id, 'runner kind ${spec.kind} not available in this build'),
      };
    }
    out.putIfAbsent('local', () => LocalRunner(shell: deps.shell, allowlist: deps.allowlist));
    return RunnerRegistry(out);
  }

  final Map<String, Runner> _runners;

  /// Registered runner ids.
  Iterable<String> get ids => _runners.keys;

  /// The runner [id], or an UnavailableRunner explaining the miss.
  Runner runnerFor(String id) =>
      _runners[id] ?? UnavailableRunner(id, 'unknown runner "$id" (machine runners: ${_runners.keys.join(', ')})');

  /// Binds [sink] to every event-aware runner.
  void bindEvents(RunnerEventSink? sink) {
    for (final r in _runners.values) {
      if (r is EventAwareRunner) (r as EventAwareRunner).bindEvents(sink);
    }
  }
}

/// Routes runner events (codemagic warnings) into the run's events.jsonl.
class RunnerEventsHook extends RunHook {
  /// Creates the hook for [registry].
  RunnerEventsHook(this.registry);

  /// The runners of the run.
  final RunnerRegistry registry;

  @override
  Future<void> beforeSteps(StepContext ctx) async {
    registry.bindEvents((type, data) {
      ctx.emit(type, data);
    });
  }
}
