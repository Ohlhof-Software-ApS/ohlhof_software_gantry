import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ohlhof_software_ai_core/workspace.dart' show ShellRunner, killProcessTree;

import '../config/machine_config.dart';
import '../engine/run_state.dart';
import '../events/run_event.dart';
import '../sandbox/toolchain_resolver.dart';
import 'run_queue.dart';

/// The PATH-resolved fallback name of the gantry executable.
const String kDefaultGantryBin = 'gantry';

/// True when the last path segment of [executablePath] (split on `/` and `\`) is exactly `gantry`.
bool isCompiledGantryBinary(String executablePath) {
  final p = executablePath.trim();
  if (p.isEmpty) return false;
  final segments = p.split(RegExp(r'[/\\]'));
  return segments.last == 'gantry';
}

/// The gantry executable: [explicit], else `GANTRY_BIN` of [environment], else [executable] (default `Platform.resolvedExecutable`) when it is a compiled gantry binary, else `gantry` via PATH.
String resolveGantryBin({String? explicit, required Map<String, String> environment, String? executable}) {
  final e = (explicit ?? '').trim();
  if (e.isNotEmpty) return e;
  final fromEnv = (environment['GANTRY_BIN'] ?? '').trim();
  if (fromEnv.isNotEmpty) return fromEnv;
  String running;
  if (executable != null) {
    running = executable;
  } else {
    try {
      running = Platform.resolvedExecutable;
    } catch (_) {
      running = '';
    }
  }
  if (isCompiledGantryBinary(running)) return running.trim();
  return kDefaultGantryBin;
}

/// A process the supervisor started.
class SpawnedProcess {
  /// Creates the record.
  const SpawnedProcess({required this.pid, required this.exitCode});

  /// The OS pid.
  final int pid;

  /// Completes with the exit code.
  final Future<int> exitCode;
}

/// Starts OS processes (tests inject fakes).
abstract class Spawner {
  /// Starts [executable] with [arguments] and an explicit [environment].
  Future<SpawnedProcess> spawn(
    String executable,
    List<String> arguments, {
    required Map<String, String> environment,
    required String workingDirectory,
  });
}

/// The real spawner: Process.start without the parent environment; stdout
/// is drained (run.log is the trail), stderr lines go to [log].
class ProcessSpawner implements Spawner {
  /// Creates the spawner.
  const ProcessSpawner({this.log});

  /// Receives child stderr lines (default: server stderr).
  final void Function(String line)? log;

  @override
  Future<SpawnedProcess> spawn(
    String executable,
    List<String> arguments, {
    required Map<String, String> environment,
    required String workingDirectory,
  }) async {
    final p = await Process.start(
      executable,
      arguments,
      environment: environment,
      includeParentEnvironment: false,
      workingDirectory: workingDirectory,
    );
    unawaited(p.stdout.drain<void>());
    final sink = log;
    p.stderr.transform(const Utf8Decoder(allowMalformed: true)).transform(const LineSplitter()).listen((line) {
      if (sink != null) {
        sink(line);
      } else {
        stderr.writeln('[child ${p.pid}] $line');
      }
    }, onError: (Object _) {});
    return SpawnedProcess(pid: p.pid, exitCode: p.exitCode);
  }
}

/// True on Linux when `setsid` is on PATH (an optional extra, never required).
bool detectSetsid() {
  if (!Platform.isLinux) return false;
  try {
    return Process.runSync('/bin/sh', ['-c', 'command -v setsid']).exitCode == 0;
  } catch (_) {
    return false;
  }
}

class _Tracked {
  _Tracked({required this.runId, required this.pid, required this.groupKill});

  final String runId;
  final int pid;
  final bool groupKill;
}

/// Spawns one OS process per queued run (`gantry run --server-mode`),
/// respects maxConcurrentRuns, pulls the config root before spawning and
/// cancels via cancel.request plus a process-tree kill (recursive pgrep,
/// no hard setsid dependency - assumption a4).
class Supervisor {
  /// Creates a supervisor; [setsid] forces the setsid mode on or off
  /// (default: [detectSetsid]).
  Supervisor({
    required this.queue,
    required this.machine,
    required this.configRoot,
    this.machineFile,
    String? gantryBin,
    Spawner? spawner,
    bool? setsid,
    Map<String, String>? environment,
    this.pollInterval = const Duration(seconds: 3),
    this.cancelGrace = const Duration(seconds: 10),
    this.killGrace = const Duration(seconds: 5),
    this.shell = const ShellRunner(),
    void Function(String message)? log,
  }) : environment = environment ?? Platform.environment,
       gantryBin = _resolveBin(gantryBin, environment ?? Platform.environment),
       spawner = spawner ?? const ProcessSpawner(),
       useSetsid = setsid ?? detectSetsid(),
       _log = log ?? _stderrLog {
    _log(
      useSetsid
          ? 'process mode: setsid detected - children start in their own session; cancel adds a group kill'
          : 'process mode: direct spawn (no setsid) - cancel uses the recursive pgrep process-tree kill',
    );
  }

  /// The run queue.
  final RunQueue queue;

  /// The machine config (limits, env names, PATH).
  final MachineConfig machine;

  /// The config root passed to every child.
  final String configRoot;

  /// Machine file passed to every child (optional).
  final String? machineFile;

  /// The gantry executable (see `resolveGantryBin`).
  final String gantryBin;

  /// Starts processes.
  final Spawner spawner;

  /// True when children start through setsid.
  final bool useSetsid;

  /// The server environment (source of the passthrough names).
  final Map<String, String> environment;

  /// Tick interval.
  final Duration pollInterval;

  /// How long cancel waits for a cooperative stop before killing.
  final Duration cancelGrace;

  /// SIGTERM -> SIGKILL grace of the tree kill.
  final Duration killGrace;

  /// Runs `git pull`.
  final ShellRunner shell;

  final void Function(String message) _log;
  final Map<String, _Tracked> _running = {};
  Timer? _timer;
  bool _ticking = false;

  static void _stderrLog(String m) => stderr.writeln('[gantry-server] $m');

  static String _resolveBin(String? explicit, Map<String, String> env) =>
      resolveGantryBin(explicit: explicit, environment: env);

  /// Runs executed in parallel.
  int get maxConcurrentRuns => machine.limits.maxConcurrentRuns;

  /// Ids of runs with a supervised live process.
  List<String> get executing => _running.keys.toList()..sort();

  /// True when [runId] has a supervised process.
  bool isExecuting(String runId) => _running.containsKey(runId);

  /// The pid of the supervised process of [runId], or null.
  int? pidOf(String runId) => _running[runId]?.pid;

  /// Starts ticking every [pollInterval] (plus one tick now).
  void start() {
    if (_timer != null) return;
    unawaited(_safeTick());
    _timer = Timer.periodic(pollInterval, (_) => unawaited(_safeTick()));
  }

  /// Stops ticking (running children are left alone).
  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  Future<void> _safeTick() async {
    try {
      await tick();
    } catch (error) {
      _log('tick failed: $error');
    }
  }

  /// The global arguments every child gets (before the command name).
  List<String> globalArgs() {
    final m = machineFile;
    return ['--config-root', configRoot, '--home', queue.home, if (m != null) ...['--machine', m]];
  }

  /// The executable and arguments for gantry [args] in the active mode.
  ({String executable, List<String> arguments}) launchCommand(List<String> args) => useSetsid
      ? (executable: 'setsid', arguments: [gantryBin, ...args])
      : (executable: gantryBin, arguments: List<String>.of(args));

  /// Environment variable names passed through to children when set.
  Set<String> passthroughNames() => {
    for (final p in machine.providers.values) p.keyEnv,
    for (final r in machine.runners.values)
      if (r.tokenEnv != null) r.tokenEnv!,
    if (machine.mail != null) ...[
      machine.mail!.hostEnv,
      if (machine.mail!.portEnv != null) machine.mail!.portEnv!,
      machine.mail!.userEnv,
      machine.mail!.passEnv,
    ],
    'GANTRY_PUBLIC_URL',
    'TZ',
  };

  /// The explicit child environment: PATH from machine.pathDirs, HOME and
  /// the passthrough names; the server token is never passed on.
  Map<String, String> childEnvironment() {
    final env = ToolchainResolver(machine, parentEnvironment: environment).buildEnvironment();
    for (final name in passthroughNames()) {
      final v = environment[name];
      if (v != null && v.trim().isNotEmpty) env[name] = v;
    }
    return env;
  }

  /// `git -C <root> pull --ff-only` when the config root is a git repo;
  /// failures are logged and the current state is used.
  Future<void> pullConfigRoot() async {
    if (FileSystemEntity.typeSync('$configRoot/.git') == FileSystemEntityType.notFound) return;
    final r = await shell.runProcess(
      'git',
      ['-C', configRoot, 'pull', '--ff-only'],
      workingDirectory: configRoot,
      environment: {
        ...ToolchainResolver(machine, parentEnvironment: environment).buildEnvironment(),
        'GIT_TERMINAL_PROMPT': '0',
      },
      timeout: const Duration(minutes: 2),
    );
    if (!r.isSuccess) {
      _log(
        'git pull --ff-only in $configRoot failed (exit ${r.exitCode}) - continuing with the current state: '
        '${r.tail(lines: 5, chars: 600)}',
      );
    }
  }

  /// Spawns queued runs up to the free capacity and returns their ids.
  Future<List<String>> tick() async {
    if (_ticking) return const <String>[];
    _ticking = true;
    try {
      final free = maxConcurrentRuns - _running.length;
      if (free <= 0) return const <String>[];
      final candidates = queue.queued().where((id) => !_running.containsKey(id)).take(free).toList();
      if (candidates.isEmpty) return const <String>[];
      await pullConfigRoot();
      final spawned = <String>[];
      for (final id in candidates) {
        if (await _spawn(id, [...globalArgs(), 'run', '--server-mode', id])) spawned.add(id);
      }
      return spawned;
    } finally {
      _ticking = false;
    }
  }

  /// Spawns `gantry resume <runId>`; throws StateError when the run cannot
  /// be resumed now (unknown, live, succeeded, queued or at capacity).
  Future<void> resume(String runId) async {
    final state = queue.readState(runId);
    if (state == null) throw StateError('unknown run $runId');
    if (_running.containsKey(runId) || queue.hasLiveProcess(runId, state)) {
      throw StateError('run $runId is still executing');
    }
    if (state.status == RunStatus.succeeded) throw StateError('run $runId already succeeded');
    if (state.status == RunStatus.queued) throw StateError('run $runId is queued - the supervisor starts it');
    if (_running.length >= maxConcurrentRuns) {
      throw StateError('at capacity ($maxConcurrentRuns concurrent run(s)) - retry later');
    }
    if (!await _spawn(runId, [...globalArgs(), 'resume', runId])) {
      throw StateError('could not start the resume process for $runId');
    }
  }

  /// Writes cancel.request; after [cancelGrace] a still living process is
  /// killed with the recursive process-tree kill (plus a group kill in
  /// setsid mode). Returns not_running, stopped or killed.
  Future<String> cancel(String runId) async {
    final folder = await queue.open(runId);
    folder.requestCancel('cancel requested via the Gantry server');
    final tracked = _running[runId];
    final state = folder.readState();
    final processId = tracked?.pid ?? queue.supervisorPid(runId) ?? state?.pid;
    if (processId == null || !queue.isAlive(processId)) {
      if (state != null && !state.status.isTerminal) {
        final previous = state.status;
        state.status = RunStatus.cancelled;
        state.waitingEscalationId = null;
        state.updatedAt = DateTime.now().toUtc();
        folder.writeState(state);
        folder.append(RunEventType.cancelRequested, {
          'message': 'cancelled via the Gantry server while no process executed it (was ${previous.jsonName})',
          'reason': 'server cancel',
        });
      }
      return 'not_running';
    }
    final deadline = DateTime.now().add(cancelGrace);
    while (DateTime.now().isBefore(deadline) && queue.isAlive(processId)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (!queue.isAlive(processId)) return 'stopped';
    _log('cancel $runId: pid $processId still alive after ${cancelGrace.inMilliseconds} ms - killing the process tree');
    await killProcessTree(processId, grace: killGrace);
    if (tracked?.groupKill ?? useSetsid) await _groupKill(processId);
    return 'killed';
  }

  Future<void> _groupKill(int processId) async {
    try {
      await Process.run('/bin/sh', ['-c', 'kill -TERM -$processId 2>/dev/null']);
      await Future<void>.delayed(killGrace > const Duration(seconds: 2) ? const Duration(seconds: 2) : killGrace);
      await Process.run('/bin/sh', ['-c', 'kill -KILL -$processId 2>/dev/null']);
    } catch (_) {
      // The group is already gone.
    }
  }

  Future<bool> _spawn(String runId, List<String> args) async {
    final launch = launchCommand(args);
    SpawnedProcess proc;
    try {
      proc = await spawner.spawn(
        launch.executable,
        launch.arguments,
        environment: childEnvironment(),
        workingDirectory: configRoot,
      );
    } catch (error) {
      _log('spawn of $runId failed: $error');
      await _markFailedToStart(runId, error);
      return false;
    }
    final tracked = _Tracked(runId: runId, pid: proc.pid, groupKill: useSetsid);
    _running[runId] = tracked;
    _recordPid(runId, proc.pid, launch.executable);
    _log('spawned $runId as pid ${proc.pid} (${useSetsid ? 'setsid' : 'direct'})');
    unawaited(
      proc.exitCode.then(
        (code) => _onExit(tracked, code),
        onError: (Object error) => _onExit(tracked, -1),
      ),
    );
    return true;
  }

  void _recordPid(String runId, int processId, String executable) {
    try {
      File('${queue.pathOf(runId)}/${RunQueue.supervisorFile}').writeAsStringSync(
        jsonEncode({
          'pid': processId,
          'mode': useSetsid ? 'setsid' : 'direct',
          'executable': executable,
          'spawnedAt': DateTime.now().toUtc().toIso8601String(),
        }),
        flush: true,
      );
      final state = queue.readState(runId);
      if (state != null && (state.status == RunStatus.queued || state.status == RunStatus.interrupted)) {
        state.pid = processId;
        state.updatedAt = DateTime.now().toUtc();
        queue.writeState(runId, state);
      }
    } catch (error) {
      _log('could not record pid $processId for $runId: $error');
    }
  }

  Future<void> _markFailedToStart(String runId, Object error) async {
    try {
      final folder = await queue.open(runId);
      final state = folder.readState();
      if (state == null) return;
      state.status = RunStatus.failed;
      state.updatedAt = DateTime.now().toUtc();
      folder.writeState(state);
      folder.append(RunEventType.warning, {'message': 'the supervisor could not start the run process: $error'});
    } catch (e) {
      _log('could not mark $runId failed: $e');
    }
  }

  Future<void> _onExit(_Tracked tracked, int code) async {
    if (identical(_running[tracked.runId], tracked)) _running.remove(tracked.runId);
    try {
      final folder = await queue.open(tracked.runId);
      final state = folder.readState();
      if (state == null) return;
      final open = state.status == RunStatus.queued ||
          state.status == RunStatus.running ||
          state.status == RunStatus.waitingHuman;
      _log('pid ${tracked.pid} of ${tracked.runId} exited with $code (status ${state.status.jsonName})');
      if (!open) return;
      final next = folder.cancelRequested ? RunStatus.cancelled : RunStatus.interrupted;
      final previous = state.status;
      state.status = next;
      state.waitingEscalationId = null;
      state.updatedAt = DateTime.now().toUtc();
      folder.writeState(state);
      folder.append(RunEventType.warning, {
        'message':
            'process ${tracked.pid} exited with code $code without a final status - '
            '${previous.jsonName} -> ${next.jsonName}',
        'pid': tracked.pid,
        'exitCode': code,
      });
    } catch (error) {
      _log('exit bookkeeping of ${tracked.runId} failed: $error');
    }
  }
}
