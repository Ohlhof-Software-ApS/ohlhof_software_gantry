import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:http/http.dart' as http;

import '../config/machine_config.dart';
import '../config/workspace_config.dart';
import '../engine/cancel_token.dart';
import '../events/run_event.dart';
import '../events/run_folder.dart';
import '../sandbox/command_allowlist.dart';
import '../sandbox/git_client.dart';
import 'codemagic_client.dart';
import 'runner.dart';

/// File in the run folder holding the run's callback token (same name as
/// RunQueue.callbackTokenFile; written by the server when it queues a run).
const String kCallbackTokenFileName = 'callback_token';

/// The artifact the gantry-gate workflow writes with status, exitCode, logTail.
const String kGantryResultArtifact = 'gantry-result.json';

typedef _Done = RunnerResult Function(RunnerStatus status, int exitCode, String log, {List<String> artifacts});

/// Runs gate jobs on a Codemagic macOS workflow: pushes `gantry/<runId>`
/// from Gantry's cached clone to the project remote, triggers the workflow
/// with GANTRY_* variables, waits (callback file fast path, getBuild polling
/// fallback), downloads the artifacts into `gates/<jobId>/` and deletes the
/// remote run branch again in a finally - success, failure, timeout and
/// cancel alike. Failures are data (RunnerResult), never exceptions.
class CodemagicRunner implements Runner, EventAwareRunner {
  /// Creates a runner; missing collaborators make every job an env_failure.
  CodemagicRunner({
    required this.id,
    this.client,
    this.git,
    this.repoDirOf,
    this.codemagicOf,
    this.home,
    this.allowlist,
    String publicUrl = '',
    this.unavailableReason,
    this.callbackPollInterval = const Duration(seconds: 5),
    this.buildPollInterval = const Duration(seconds: 60),
    this.artifactGrace = const Duration(minutes: 5),
    this.queueAllowance = const Duration(minutes: 15),
    this.maxWait,
    DateTime Function()? now,
    Future<void> Function(Duration)? sleep,
    void Function(String message)? log,
  }) : publicUrl = _trimSlash(publicUrl),
       _now = now ?? DateTime.now,
       _sleep = sleep ?? _delay,
       _log = log ?? _stderr;

  /// The runner of machine runner [spec] (kind codemagic): token from
  /// `spec.tokenEnv`, codemagic bindings from the workspace projects.
  factory CodemagicRunner.fromDeps(RunnerSpec spec, RunnerDeps deps) {
    final tokenEnv = spec.tokenEnv;
    final token = tokenEnv == null ? '' : (deps.environment[tokenEnv] ?? '').trim();
    final workspace = deps.workspace;
    return CodemagicRunner(
      id: spec.id,
      client: token.isEmpty
          ? null
          : CodemagicClient(httpClient: deps.httpClient ?? http.Client(), token: token, baseUrl: spec.baseUrl),
      unavailableReason: token.isEmpty
          ? 'environment variable ${tokenEnv ?? '(no tokenEnv)'} of runner ${spec.id} is not set'
          : null,
      git: deps.git,
      repoDirOf: deps.repoDirOf,
      codemagicOf: workspace == null ? null : (p) => workspace.project(p)?.codemagic,
      home: deps.home,
      allowlist: deps.allowlist,
      publicUrl: deps.environment['GANTRY_PUBLIC_URL'] ?? '',
    );
  }

  @override
  final String id;

  /// The Codemagic API client (null when the token is missing).
  final CodemagicClient? client;

  /// Pushes and deletes the run branch.
  final GitClient? git;

  /// Project -> Gantry's cached clone (WorkspaceSandbox.repoDir).
  final String Function(String project)? repoDirOf;

  /// Project -> its codemagic {appId, workflow} binding.
  final CodemagicSpec? Function(String project)? codemagicOf;

  /// Gantry home (run folders live in `<home>/runs`).
  final String? home;

  /// Final command check (commands come from stack profiles only).
  final CommandAllowlist? allowlist;

  /// GANTRY_PUBLIC_URL without trailing slash ('' = local mode, polling only).
  final String publicUrl;

  /// Why the runner cannot work (e.g. token not set).
  final String? unavailableReason;

  /// How often the callback file is checked.
  final Duration callbackPollInterval;

  /// How often getBuild is polled (fallback).
  final Duration buildPollInterval;

  /// How long to wait for the terminal build status after the callback.
  final Duration artifactGrace;

  /// Added to the command timeouts for the Codemagic queue.
  final Duration queueAllowance;

  /// Fixed wait limit (default: timeout x commands + [queueAllowance]).
  final Duration? maxWait;

  final DateTime Function() _now;
  final Future<void> Function(Duration) _sleep;
  final void Function(String message) _log;
  RunnerEventSink? _events;

  static Future<void> _delay(Duration d) => Future<void>.delayed(d);

  static void _stderr(String m) => stderr.writeln(m);

  static String _trimSlash(String raw) {
    var s = raw.trim();
    while (s.endsWith('/')) {
      s = s.substring(0, s.length - 1);
    }
    return s;
  }

  @override
  void bindEvents(RunnerEventSink? sink) => _events = sink;

  /// `<home>/runs/<runId>`.
  static String runDirOf(String home, String runId) => '${RunFolder.runsDirOf(home)}/$runId';

  /// The run's callback token, or null (local runs have none).
  static String? readCallbackToken(String runDir) {
    final f = File('$runDir/$kCallbackTokenFileName');
    if (!f.existsSync()) return null;
    final t = f.readAsStringSync().trim();
    return t.isEmpty ? null : t;
  }

  /// `<publicUrl>/callbacks/codemagic/<jobId>`.
  static String callbackUrl(String publicUrl, String jobId) =>
      '${_trimSlash(publicUrl)}/callbacks/codemagic/${Uri.encodeComponent(jobId)}';

  /// GANTRY_JOB: base64 JSON of {jobId, project, commands, artifacts}.
  static String encodeJob(RunnerJob job) => base64Encode(
    utf8.encode(
      jsonEncode({'jobId': job.jobId, 'project': job.project, 'commands': job.commands, 'artifacts': job.artifacts}),
    ),
  );

  /// The decoded GANTRY_JOB value.
  static Map<String, dynamic> decodeJob(String encoded) =>
      Map<String, dynamic>.from(jsonDecode(utf8.decode(base64Decode(encoded))) as Map);

  /// [raw] reduced to a file-name-safe token.
  static String safeName(String raw) {
    final s = raw.replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '-').replaceAll(RegExp(r'^[.-]+'), '');
    return s.isEmpty ? 'artifact' : s;
  }

  static Map<String, Object?>? _readJsonMap(File f) {
    try {
      if (!f.existsSync()) return null;
      final d = jsonDecode(f.readAsStringSync());
      return d is Map ? d.map((k, v) => MapEntry('$k', v)) : null;
    } catch (_) {
      return null;
    }
  }

  static int? _int(Object? v) => v is num ? v.toInt() : int.tryParse('${v ?? ''}'.trim());

  void _emit(String type, Map<String, Object?> data) {
    final sink = _events;
    if (sink == null) {
      _log('[runner:$id] $type: ${data['message']}');
      return;
    }
    try {
      sink(type, {...data, 'runner': id});
    } catch (_) {
      // An event sink must never break a gate.
    }
  }

  String? _precheck(RunnerJob job) {
    if (client == null) return unavailableReason ?? 'no Codemagic API client';
    if (git == null || repoDirOf == null) {
      return 'no git client or clone resolver (the runner was built without a workspace sandbox)';
    }
    if (home == null) return 'no Gantry home configured';
    final binding = job.project.isEmpty ? null : codemagicOf?.call(job.project);
    if (binding == null) {
      return 'project "${job.project}" has no codemagic {appId, workflow} binding in workspace.yaml';
    }
    if (job.commands.isEmpty) return 'the job has no commands';
    final list = allowlist;
    if (list != null) {
      for (final c in job.commands) {
        if (!list.isAllowed(c)) return 'command not allowlisted: $c';
      }
    }
    return null;
  }

  @override
  Future<RunnerResult> run(RunnerJob job, CancelToken cancel) async {
    final sw = Stopwatch()..start();
    RunnerResult done(RunnerStatus status, int exitCode, String log, {List<String> artifacts = const []}) {
      sw.stop();
      final full = capFullOutput(log);
      return RunnerResult(
        status: status,
        exitCode: exitCode,
        log: tailLog(log),
        artifacts: artifacts,
        durationMs: sw.elapsedMilliseconds,
        fullOutput: full.text,
        outputCapped: full.capped,
      );
    }

    final problem = _precheck(job);
    if (problem != null) return done(RunnerStatus.envFailure, -1, '[runner:$id] $problem');
    if (cancel.isCancelled) return done(RunnerStatus.cancelled, -1, '[runner:$id] cancelled before the build');
    final branch = job.branch.trim().isEmpty ? 'gantry/${job.runId}' : job.branch.trim();
    String repoDir;
    try {
      repoDir = repoDirOf!(job.project);
    } catch (error) {
      return done(RunnerStatus.envFailure, -1, '[runner:$id] cannot locate the clone of ${job.project}: $error');
    }

    try {
      try {
        await git!.push(repoDir, '$branch:refs/heads/$branch');
      } catch (error) {
        return done(
          RunnerStatus.envFailure,
          -1,
          '[runner:$id] push of $branch to the remote of ${job.project} failed - no build triggered: $error',
        );
      }
      _emit(RunEventType.info, {
        'message': 'codemagic: pushed $branch of ${job.project} for ${job.jobId}',
        'project': job.project,
        'branch': branch,
      });
      return await _build(job, branch, cancel, done);
    } finally {
      await _deleteBranch(repoDir, branch, job);
    }
  }

  Future<RunnerResult> _build(RunnerJob job, String branch, CancelToken cancel, _Done done) async {
    final api = client!;
    final binding = codemagicOf!(job.project)!;
    final runDir = runDirOf(home!, job.runId);
    final token = readCallbackToken(runDir);
    final callbackMode = publicUrl.isNotEmpty && token != null;
    final variables = <String, String>{
      'GANTRY_RUN_ID': job.runId,
      'GANTRY_JOB': encodeJob(job),
      if (callbackMode) 'GANTRY_CALLBACK_URL': callbackUrl(publicUrl, job.jobId),
      if (callbackMode) 'GANTRY_CALLBACK_TOKEN': token,
    };

    final String buildId;
    try {
      buildId = await api.triggerBuild(
        appId: binding.appId,
        workflowId: binding.workflow,
        branch: branch,
        variables: variables,
      );
    } catch (error) {
      return done(RunnerStatus.envFailure, -1, '[runner:$id] Codemagic trigger failed: $error');
    }
    _emit(RunEventType.info, {
      'message':
          'codemagic build $buildId triggered for ${job.jobId} '
          '(${callbackMode ? 'callback fast path + polling' : 'polling only'})',
      'buildId': buildId,
      'appId': binding.appId,
      'workflow': binding.workflow,
      'jobId': job.jobId,
    });

    final callbackFile = File('$runDir/callbacks/${job.jobId}.json');
    final limit = maxWait ?? job.timeout * math.max(1, job.commands.length) + queueAllowance;
    final start = _now();
    var lastPoll = start;
    Map<String, Object?>? callback;
    DateTime? callbackAt;
    CodemagicBuild? build;

    while (true) {
      if (cancel.isCancelled) {
        await _cancelBuild(buildId);
        return done(RunnerStatus.cancelled, -1, '[runner:$id] cancelled - cancel of Codemagic build $buildId requested');
      }
      if (callbackMode && callback == null) {
        callback = _readJsonMap(callbackFile);
        if (callback != null) {
          callbackAt = _now();
          _emit(RunEventType.info, {'message': 'codemagic callback received for ${job.jobId}', 'buildId': buildId});
        }
      }
      if (callback != null || !_now().isBefore(lastPoll.add(buildPollInterval))) {
        lastPoll = _now();
        try {
          build = await api.getBuild(buildId);
        } catch (error) {
          _log('[runner:$id] polling Codemagic build $buildId failed: $error');
        }
        if (build != null && build.isTerminal) break;
      }
      final at = callbackAt;
      if (at != null && !_now().isBefore(at.add(artifactGrace))) {
        _emit(RunEventType.warning, {
          'message':
              'codemagic build $buildId did not finish within ${artifactGrace.inMinutes} min after the callback - '
              'using the callback result without artifacts',
          'buildId': buildId,
        });
        build = null;
        break;
      }
      if (!_now().isBefore(start.add(limit))) {
        await _cancelBuild(buildId);
        return done(
          RunnerStatus.envFailure,
          -1,
          '[runner:$id] Codemagic build $buildId timed out after ${limit.inMinutes} min '
          '(last status ${build?.status ?? 'unknown'})',
        );
      }
      await Future.any<void>([_sleep(callbackMode ? callbackPollInterval : buildPollInterval), cancel.whenCancelled]);
    }

    final finished = build;
    final artifacts = <String>[];
    Map<String, Object?>? result;
    if (finished != null) {
      final jobDir = 'gates/${safeName(job.jobId)}';
      for (final a in finished.artifacts) {
        final name = safeName(a.name.isEmpty ? Uri.parse(a.url).pathSegments.lastOrNull ?? 'artifact' : a.name);
        final file = File('$runDir/$jobDir/$name');
        try {
          await api.download(a.url, file);
          artifacts.add('$jobDir/$name');
          if (name.endsWith(kGantryResultArtifact)) result = _readJsonMap(file);
        } catch (error) {
          _emit(RunEventType.warning, {
            'message': 'codemagic: download of artifact $name of build $buildId failed: $error',
            'buildId': buildId,
          });
        }
      }
    }
    final body = callback?['body'];
    result ??= body is Map ? body.map((k, v) => MapEntry('$k', v)) : null;

    final buildStatus = finished?.status ?? 'unknown';
    final header = StringBuffer()
      ..writeln('[runner:$id] Codemagic build $buildId (${binding.workflow} on $branch): $buildStatus');
    final r = result;
    if (r != null) {
      final reported = '${r['status'] ?? ''}'.trim().toLowerCase();
      final exit = _int(r['exitCode']) ?? (reported == 'passed' ? 0 : 1);
      final passed = exit == 0 && reported != 'failed' && !(finished?.isFailure ?? false);
      header.writeln('[runner:$id] gantry-result: status=${reported.isEmpty ? '(none)' : reported} exitCode=$exit');
      return done(
        passed ? RunnerStatus.passed : RunnerStatus.failed,
        passed ? 0 : (exit == 0 ? 1 : exit),
        '$header${r['logTail'] ?? ''}',
        artifacts: artifacts,
      );
    }
    if (finished != null && finished.isSuccess) {
      return done(
        RunnerStatus.passed,
        0,
        '$header[runner:$id] no $kGantryResultArtifact artifact - judged by the build status',
        artifacts: artifacts,
      );
    }
    return done(
      RunnerStatus.failed,
      1,
      '$header[runner:$id] the build ended $buildStatus without a $kGantryResultArtifact',
      artifacts: artifacts,
    );
  }

  Future<void> _cancelBuild(String buildId) async {
    try {
      await client!.cancelBuild(buildId);
    } catch (error) {
      _log('[runner:$id] cancel of Codemagic build $buildId failed: $error');
    }
  }

  Future<void> _deleteBranch(String repoDir, String branch, RunnerJob job) async {
    try {
      await git!.deleteRemoteBranch(repoDir, branch);
    } catch (error) {
      _emit(RunEventType.warning, {
        'message':
            'codemagic: deleting the remote branch $branch of ${job.project} failed: $error '
            '(the gate result is unchanged)',
        'project': job.project,
        'branch': branch,
      });
    }
  }
}
