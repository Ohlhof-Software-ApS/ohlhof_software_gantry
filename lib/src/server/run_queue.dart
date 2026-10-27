import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../config/config_bundle.dart';
import '../config/validation.dart';
import '../config/yaml_loader.dart';
import '../engine/run_engine.dart';
import '../engine/run_state.dart';
import '../events/run_event.dart';
import '../events/run_folder.dart';
import '../sandbox/command_allowlist.dart';
import '../steps/step_registry.dart';

/// True when [processId] is a live (non-zombie) process; checked through `ps`.
bool processAlive(int processId) {
  if (processId <= 0) return false;
  try {
    final r = Process.runSync('/bin/sh', ['-c', 'ps -o stat= -p $processId']);
    final stat = '${r.stdout}'.trim();
    return r.exitCode == 0 && stat.isNotEmpty && !stat.startsWith('Z');
  } catch (_) {
    return false;
  }
}

/// Probes whether a pid is alive (injectable for tests).
typedef PidProbe = bool Function(int processId);

/// A queue request that cannot be served; [statusCode] is the HTTP status.
class QueueException implements Exception {
  /// Creates the exception.
  const QueueException(this.statusCode, this.message);

  /// The HTTP status the server answers with.
  final int statusCode;

  /// Human/AI-readable reason.
  final String message;

  @override
  String toString() => 'QueueException($statusCode): $message';
}

/// One run folder as the server lists it.
class RunSummary {
  /// Creates a summary.
  const RunSummary({required this.runId, required this.state, this.workspace = '', this.run = ''});

  /// The run id (= folder name).
  final String runId;

  /// The persisted state.
  final RunState state;

  /// Workspace name from the frozen run.yaml.
  final String workspace;

  /// Run name from the frozen run.yaml.
  final String run;

  /// The run status.
  RunStatus get status => state.status;

  /// When execution first started (null while queued).
  DateTime? get startedAt => state.startedAt;

  /// JSON representation (GET /runs).
  Map<String, Object?> toJson() => {
    'runId': runId,
    'status': state.status.jsonName,
    'workspace': workspace,
    'run': run,
    'createdAt': state.createdAt.toUtc().toIso8601String(),
    'startedAt': state.startedAt?.toUtc().toIso8601String(),
    'updatedAt': state.updatedAt.toUtc().toIso8601String(),
    'spentUsd': state.spentUsd,
    'estimateUsd': state.estimateUsd,
    'steps': state.stepResults.length,
    'waitingEscalationId': state.waitingEscalationId,
    'pid': state.pid,
  };
}

/// The file-based run queue below `<home>/runs`: a queued run is a run
/// folder whose state.json says `queued`. No database; the folders are the
/// truth (assumption a2).
class RunQueue {
  /// Creates a queue below [home]; [environment] is used for validation and
  /// redaction, [isAlive] probes pids.
  RunQueue({required String home, Map<String, String>? environment, PidProbe? isAlive})
    : home = _trim(home),
      environment = environment ?? Platform.environment,
      isAlive = isAlive ?? processAlive;

  /// File holding the per-run callback token (never logged).
  static const String callbackTokenFile = 'callback_token';

  /// File the supervisor writes with the spawned pid.
  static const String supervisorFile = 'supervisor.json';

  /// Length of a callback token.
  static const int callbackTokenLength = 32;

  static final RegExp _idPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]*$');

  /// The Gantry home (no trailing slash).
  final String home;

  /// Environment for validation and the redactor.
  final Map<String, String> environment;

  /// Pid liveness probe.
  final PidProbe isAlive;

  static String _trim(String raw) {
    var h = raw.replaceAll('\\', '/').trim();
    while (h.length > 1 && h.endsWith('/')) {
      h = h.substring(0, h.length - 1);
    }
    return h;
  }

  /// True for a safe run or job id (letters, digits, `.`, `_`, `-`; no `..`).
  static bool isValidRunId(String id) => _idPattern.hasMatch(id) && !id.contains('..');

  /// `<home>/runs`.
  String get runsDir => RunFolder.runsDirOf(home);

  /// The folder path of [runId].
  String pathOf(String runId) => '$runsDir/$runId';

  /// True when [runId] is valid and has a state.json.
  bool exists(String runId) => isValidRunId(runId) && File('${pathOf(runId)}/state.json').existsSync();

  /// Every run id below runs/, sorted.
  List<String> runIds() {
    final dir = Directory(runsDir);
    if (!dir.existsSync()) return const <String>[];
    final out = <String>[];
    for (final d in dir.listSync().whereType<Directory>()) {
      final name = d.path.replaceAll('\\', '/').split('/').where((s) => s.isNotEmpty).last;
      if (isValidRunId(name)) out.add(name);
    }
    out.sort();
    return out;
  }

  /// The state of [runId], or null when missing or unreadable.
  RunState? readState(String runId) {
    if (!isValidRunId(runId)) return null;
    final file = File('${pathOf(runId)}/state.json');
    if (!file.existsSync()) return null;
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      return decoded is Map ? RunState.fromJson(Map<String, dynamic>.from(decoded)) : null;
    } catch (_) {
      return null;
    }
  }

  /// Writes [state] to the state.json of [runId] atomically.
  void writeState(String runId, RunState state) {
    final path = '${pathOf(runId)}/state.json';
    final tmp = File('$path.tmp.$pid');
    tmp.writeAsStringSync('${const JsonEncoder.withIndent('  ').convert(state.toJson())}\n', flush: true);
    tmp.renameSync(path);
  }

  /// Opens the run folder of [runId] (no redactor; for events and files).
  Future<RunFolder> open(String runId) => RunFolder.open(home, runId);

  /// The pid the supervisor recorded for [runId], or null.
  int? supervisorPid(String runId) {
    final f = File('${pathOf(runId)}/$supervisorFile');
    if (!f.existsSync()) return null;
    try {
      final d = jsonDecode(f.readAsStringSync());
      final p = d is Map ? d['pid'] : null;
      return p is num ? p.toInt() : null;
    } catch (_) {
      return null;
    }
  }

  /// True when the state pid or the supervisor pid of [runId] is alive.
  bool hasLiveProcess(String runId, [RunState? state]) {
    final s = state ?? readState(runId);
    final pids = <int?>{s?.pid, supervisorPid(runId)}.whereType<int>();
    return pids.any(isAlive);
  }

  /// The summary of [runId], or null.
  RunSummary? summary(String runId) {
    final state = readState(runId);
    if (state == null) return null;
    final frozenPath = '${pathOf(runId)}/run.yaml';
    Map<String, dynamic>? frozen;
    if (File(frozenPath).existsSync()) frozen = loadConfigMap(frozenPath, <ValidationIssue>[]);
    return RunSummary(
      runId: runId,
      state: state,
      workspace: '${frozen?['workspace'] ?? ''}',
      run: '${frozen?['run'] ?? ''}',
    );
  }

  /// All runs, newest first.
  List<RunSummary> list() {
    final out = <RunSummary>[];
    for (final id in runIds()) {
      final s = summary(id);
      if (s != null) out.add(s);
    }
    out.sort((a, b) {
      final c = b.state.createdAt.compareTo(a.state.createdAt);
      return c != 0 ? c : b.runId.compareTo(a.runId);
    });
    return out;
  }

  /// Queued runs without a live process, ordered by creation.
  List<String> queued() {
    final out = <(String, DateTime)>[];
    for (final id in runIds()) {
      final state = readState(id);
      if (state == null || state.status != RunStatus.queued) continue;
      if (hasLiveProcess(id, state)) continue;
      out.add((id, state.createdAt));
    }
    out.sort((a, b) {
      final c = a.$2.compareTo(b.$2);
      return c != 0 ? c : a.$1.compareTo(b.$1);
    });
    return [for (final e in out) e.$1];
  }

  /// The callback token of [runId], or null.
  String? callbackToken(String runId) {
    if (!isValidRunId(runId)) return null;
    final f = File('${pathOf(runId)}/$callbackTokenFile');
    if (!f.existsSync()) return null;
    final t = f.readAsStringSync().trim();
    return t.isEmpty ? null : t;
  }

  /// A random token of [length] letters and digits (Random.secure).
  static String generateToken({int length = callbackTokenLength}) {
    const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
    final rnd = Random.secure();
    return String.fromCharCodes([
      for (var i = 0; i < length; i++) alphabet.codeUnitAt(rnd.nextInt(alphabet.length)),
    ]);
  }

  /// [raw] as a clean path relative to the config root; throws
  /// [QueueException] (400) for absolute paths or `.`/`..` segments.
  static String normalizeRunFileRel(String raw) {
    var p = raw.replaceAll('\\', '/').trim();
    while (p.startsWith('./')) {
      p = p.substring(2);
    }
    final bad =
        p.isEmpty ||
        p.startsWith('/') ||
        p.contains('\u0000') ||
        p.split('/').any((s) => s.isEmpty || s == '.' || s == '..');
    if (bad) {
      throw QueueException(400, 'runFile must be a clean path relative to the config root, got "$raw"');
    }
    return p;
  }

  /// Validates the run file (relative to [configRoot]) and creates a queued
  /// run folder: frozen inputs, state queued, origin.json and a random
  /// callback token. Throws [ConfigException] for invalid configs and
  /// [QueueException] for bad paths or missing command consent.
  Future<String> enqueue({
    required String configRoot,
    required String runFileRel,
    bool acceptCommands = false,
    String? machineFile,
  }) async {
    final rel = normalizeRunFileRel(runFileRel);
    final root = _trim(configRoot);
    final runFile = '$root/$rel';
    if (!File(runFile).existsSync()) throw QueueException(404, 'run file not found: $rel (config root $root)');
    final result = await ConfigBundle.validateOnly(
      configRoot: root,
      runFile: runFile,
      machineFile: machineFile,
      environment: environment,
    );
    if (result.hasErrors) throw ConfigException(result.issues);
    final bundle = await ConfigBundle.load(
      configRoot: root,
      runFile: runFile,
      machineFile: machineFile,
      environment: environment,
    );
    final allowlist = CommandAllowlist.fromBundle(bundle);
    if (allowlist.needsConsent && !acceptCommands) {
      throw QueueException(
        409,
        'the run contains commands that need consent (acceptCommands: true): '
        '${allowlist.pending.map((c) => '${c.keyPath}: ${c.command}').join('; ')}',
      );
    }
    final engine = RunEngine(bundle: bundle, registry: const StepRegistry(), providers: const {}, env: environment);
    final folder = await engine.prepare(home);
    folder.writeJson('origin.json', {
      'runFile': bundle.runFilePath,
      'runFileRel': rel,
      'configRoot': bundle.configRoot,
      'machineFile': machineFile,
      'acceptCommands': acceptCommands,
      'source': 'server',
    });
    if (acceptCommands && allowlist.consentCommands.isNotEmpty) {
      folder.append('commands_accepted', {
        'message': 'human consented to ${allowlist.consentCommands.length} command(s) via acceptCommands',
        'commands': [for (final c in allowlist.consentCommands) c.toJson()],
      });
    }
    File('${folder.path}/$callbackTokenFile').writeAsStringSync(generateToken(), flush: true);
    folder.append(RunEventType.info, {'message': 'queued via the Gantry server', 'runFile': rel});
    return folder.runId;
  }

  /// Marks runs that are running or waiting_human but whose process is gone
  /// as interrupted (with a warning event); returns their ids.
  Future<List<String>> bootRecovery() async {
    final out = <String>[];
    for (final id in runIds()) {
      final state = readState(id);
      if (state == null) continue;
      if (state.status != RunStatus.running && state.status != RunStatus.waitingHuman) continue;
      final p = state.pid;
      if (p != null && isAlive(p)) continue;
      final previous = state.status;
      state.status = RunStatus.interrupted;
      state.waitingEscalationId = null;
      state.updatedAt = DateTime.now().toUtc();
      final folder = await open(id);
      folder.writeState(state);
      folder.append(RunEventType.warning, {
        'message':
            'boot recovery: the executing process ${p ?? '(unknown)'} is gone - '
            '${previous.jsonName} -> interrupted (resume to continue)',
        'pid': p,
        'previousStatus': previous.jsonName,
      });
      out.add(id);
    }
    return out;
  }
}
