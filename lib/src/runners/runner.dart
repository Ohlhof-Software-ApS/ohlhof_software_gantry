import 'package:ohlhof_software_ai_core/workspace.dart' show ShellRunner;

import '../config/machine_config.dart';
import '../engine/cancel_token.dart';
import '../sandbox/command_allowlist.dart';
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
  /// Creates the deps.
  const RunnerDeps({this.shell = const ShellRunner(), required this.allowlist});

  /// The process runner.
  final ShellRunner shell;

  /// The command allowlist (final check before every command).
  final CommandAllowlist allowlist;
}

/// Runner id -> runner, built from the machine config.
class RunnerRegistry {
  /// Creates a registry from [runners].
  RunnerRegistry(Map<String, Runner> runners) : _runners = Map.unmodifiable(runners);

  /// local -> LocalRunner; other kinds -> UnavailableRunner (codemagic in WP13).
  factory RunnerRegistry.fromMachine(MachineConfig machine, RunnerDeps deps) {
    final out = <String, Runner>{};
    for (final spec in machine.runners.values) {
      out[spec.id] = spec.kind == 'local'
          ? LocalRunner(id: spec.id, shell: deps.shell, allowlist: deps.allowlist)
          : UnavailableRunner(spec.id, 'runner kind ${spec.kind} not available in this build');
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
}
