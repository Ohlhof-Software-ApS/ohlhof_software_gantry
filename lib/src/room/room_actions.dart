import 'dart:convert';
import 'dart:io';

import 'package:ohlhof_software_ai_core/workspace.dart' show ShellResult, ShellRunner;

import '../config/validation.dart';
import '../config/yaml_loader.dart';
import '../engine/escalation.dart';
import '../events/run_folder.dart';
import '../sandbox/workspace_sandbox.dart';
import '../server/run_queue.dart';
import '../server/supervisor.dart' show kDefaultGantryBin;
import 'path_roots.dart';
import 'room_models.dart';
import 'room_store.dart';

/// The action kinds a voice may propose.
const List<String> kRoomActionKinds = ['answer', 'validate', 'run', 'cancel', 'merge'];

/// Max chars of command output kept with an executed action.
const int kActionOutputTailChars = 4000;

/// Resolves the developer repo path of [project] ('' = the only project) of run [runId]; throws `RoomActionException` (400) when it cannot.
typedef MergeRepoResolver = String Function(String runId, String project);

/// A refused action request; [statusCode] is HTTP-like (400 invalid, 404 unknown, 409 wrong state).
class RoomActionException implements Exception {
  /// Creates the exception.
  const RoomActionException(this.statusCode, this.message);

  /// HTTP-like status code.
  final int statusCode;

  /// Human/AI-readable reason.
  final String message;

  @override
  String toString() => 'RoomActionException($statusCode): $message';
}

/// Approval-gated Gantry actions: voices propose, only [approve] executes (argv, no shell).
class RoomActions {
  /// Creates the action service; [environment] is passed explicitly to every process, `repoResolver` replaces the workspace.yaml lookup of merge (tests).
  RoomActions({
    required this.store,
    required String home,
    required String configRoot,
    this.machineFile,
    String? gantryBin,
    this.shell = const ShellRunner(),
    Map<String, String>? environment,
    this.timeout = const Duration(minutes: 20),
    DateTime Function()? now,
    this._repoResolver,
  }) : home = _trim(home),
       configRoot = _trim(configRoot),
       environment = Map.unmodifiable(environment ?? Platform.environment),
       gantryBin = _bin(gantryBin, environment ?? Platform.environment),
       _now = now ?? _utcNow;

  /// The room store persisting the actions.
  final RoomStore store;

  /// The Gantry home.
  final String home;

  /// The config root run files are relative to.
  final String configRoot;

  /// Machine file passed to the gantry CLI (optional).
  final String? machineFile;

  /// The gantry executable.
  final String gantryBin;

  /// Runs the processes (argv, no shell).
  final ShellRunner shell;

  /// The explicit child environment.
  final Map<String, String> environment;

  /// Timeout of one executed command.
  final Duration timeout;

  final DateTime Function() _now;

  final MergeRepoResolver? _repoResolver;

  static DateTime _utcNow() => DateTime.now().toUtc();

  static String _trim(String raw) {
    var p = raw.trim();
    while (p.length > 1 && p.endsWith('/')) {
      p = p.substring(0, p.length - 1);
    }
    return p;
  }

  static String _bin(String? explicit, Map<String, String> env) {
    final e = (explicit ?? '').trim();
    if (e.isNotEmpty) return e;
    final fromEnv = (env['GANTRY_BIN'] ?? '').trim();
    return fromEnv.isNotEmpty ? fromEnv : kDefaultGantryBin;
  }

  String _iso() => _now().toUtc().toIso8601String();

  static Map<String, Object?> _json(RoomAction a) => Map<String, Object?>.from(a.toJson());

  static String _statusOf(Map<String, Object?> j) => '${j['status'] ?? ''}';

  static Map<String, String> _paramsOf(Object? raw) {
    Object? v = raw;
    if (v is String && v.trim().isNotEmpty) {
      try {
        v = jsonDecode(v);
      } catch (_) {
        v = null;
      }
    }
    return v is Map ? {for (final e in v.entries) '${e.key}': '${e.value ?? ''}'} : <String, String>{};
  }

  static List<String> _argvOf(Object? raw) {
    Object? v = raw;
    if (v is String && v.trim().isNotEmpty) {
      try {
        v = jsonDecode(v);
      } catch (_) {
        v = null;
      }
    }
    return v is List ? [for (final x in v) '$x'] : <String>[];
  }

  static String _req(Map<String, String> params, String key, String kind) {
    final v = (params[key] ?? '').trim();
    if (v.isEmpty) throw RoomActionException(400, 'action $kind needs the parameter $key');
    return v;
  }

  static String _runId(Map<String, String> params, String kind) {
    final id = _req(params, 'runId', kind);
    if (!RunQueue.isValidRunId(id)) throw RoomActionException(400, 'invalid runId "$id"');
    return id;
  }

  static bool _safeName(String name) => name.isNotEmpty && !name.contains('/') && !name.contains('..');

  /// The developer repo path of [project] ('' = the only project) of run [runId], read from the run's workspace.yaml (config root first, then the frozen copy in the run folder); throws [RoomActionException] (400) naming the runId.
  String resolveMergeRepo(String runId, String project) {
    final runDir = '${RunFolder.runsDirOf(home)}/$runId';
    final runYaml = '$runDir/run.yaml';
    if (!File(runYaml).existsSync()) {
      throw RoomActionException(400, 'merge: run $runId is unknown (no run.yaml below $runDir)');
    }
    final run = loadConfigMap(runYaml, <ValidationIssue>[]);
    final workspace = '${run?['workspace'] ?? ''}'.trim();
    if (!_safeName(workspace)) {
      throw RoomActionException(400, 'merge: run $runId names no usable workspace (got "$workspace")');
    }
    Map<String, dynamic>? ws;
    String wsFile = '';
    for (final candidate in ['$configRoot/workspaces/$workspace/workspace.yaml', '$runDir/workspace.yaml']) {
      if (!File(candidate).existsSync()) continue;
      ws = loadConfigMap(candidate, <ValidationIssue>[]);
      if (ws != null) {
        wsFile = candidate;
        break;
      }
    }
    if (ws == null) {
      throw RoomActionException(400, 'merge: workspace.yaml of workspace $workspace (run $runId) not found or unreadable');
    }
    final repos = <String, String>{};
    final raw = ws['projects'];
    if (raw is List) {
      for (final p in raw) {
        if (p is! Map) continue;
        final name = '${p['name'] ?? ''}'.trim();
        if (name.isNotEmpty) repos[name] = '${p['repo'] ?? ''}'.trim();
      }
    }
    if (repos.isEmpty) throw RoomActionException(400, 'merge: $wsFile lists no projects (run $runId)');
    final wanted = project.trim();
    final String name;
    if (wanted.isEmpty) {
      if (repos.length != 1) {
        throw RoomActionException(
          400,
          'merge of run $runId needs the parameter project (workspace $workspace has: ${repos.keys.join(', ')})',
        );
      }
      name = repos.keys.single;
    } else {
      if (!repos.containsKey(wanted)) {
        throw RoomActionException(
          400,
          'merge: unknown project "$wanted" for run $runId (workspace $workspace has: ${repos.keys.join(', ')})',
        );
      }
      name = wanted;
    }
    var repo = repos[name]!;
    final userHome = (environment['HOME'] ?? '').trim();
    if (repo.startsWith('~/') && userHome.isNotEmpty) repo = '$userHome${repo.substring(1)}';
    if (!repo.startsWith('/')) {
      throw RoomActionException(
        400,
        'merge: project $name of run $runId has no local developer repo path in $wsFile (repo "$repo")',
      );
    }
    return _trim(repo);
  }

  /// The validated, normalized params of [kind]; throws [RoomActionException] (400) when invalid.
  Map<String, String> validate(String kind, Map<String, String> params) {
    if (!kRoomActionKinds.contains(kind)) {
      throw RoomActionException(400, 'unknown action kind "$kind" (kinds: ${kRoomActionKinds.join(', ')})');
    }
    switch (kind) {
      case 'answer':
        final id = _req(params, 'escalationId', kind);
        final runId = EscalationStore.runIdOf(id);
        if (runId == null || !RunQueue.isValidRunId(runId)) {
          throw RoomActionException(400, 'invalid escalationId "$id"');
        }
        final text = (params['text'] ?? '').trim();
        final option = (params['option'] ?? '').trim();
        if (text.isEmpty && option.isEmpty) throw const RoomActionException(400, 'answer needs a text or an option');
        return {'escalationId': id, if (option.isNotEmpty) 'option': option, if (text.isNotEmpty) 'text': text};
      case 'validate':
      case 'run':
        final raw = _req(params, 'runFile', kind);
        try {
          return {'runFile': RunQueue.normalizeRunFileRel(raw)};
        } on QueueException catch (e) {
          throw RoomActionException(400, e.message);
        }
      case 'cancel':
        return {'runId': _runId(params, kind)};
      default:
        final runId = _runId(params, kind);
        final project = (params['project'] ?? '').trim();
        if (project.isNotEmpty && !kSimpleNamePattern.hasMatch(project)) {
          throw RoomActionException(400, 'invalid project "$project" for merge of run $runId');
        }
        final repoPath = (_repoResolver ?? resolveMergeRepo)(runId, project).trim();
        if (repoPath.isEmpty) throw RoomActionException(400, 'merge: no repo path resolved for run $runId');
        return {'runId': runId, if (project.isNotEmpty) 'project': project, 'repoPath': repoPath};
    }
  }

  /// The exact argv of [kind] with [params] (global gantry options before the command).
  List<String> argvFor(String kind, Map<String, String> params) {
    final m = machineFile;
    final g = [gantryBin, '--config-root', configRoot, '--home', home, if (m != null) ...['--machine', m]];
    switch (kind) {
      case 'answer':
        final option = (params['option'] ?? '').trim();
        final text = (params['text'] ?? '').trim();
        return [
          ...g,
          'answer',
          params['escalationId'] ?? '',
          if (option.isNotEmpty) ...['--option', option],
          if (text.isNotEmpty) ...['--text', text],
        ];
      case 'validate':
        return [...g, 'validate', params['runFile'] ?? ''];
      case 'run':
        return [...g, 'run', params['runFile'] ?? ''];
      case 'cancel':
        return [...g, 'cancel', params['runId'] ?? ''];
      case 'merge':
        return ['git', 'merge', '--ff-only', WorkspaceSandbox.branchFor(params['runId'] ?? '')];
      default:
        throw RoomActionException(400, 'unknown action kind "$kind"');
    }
  }

  /// Stores a proposed action with its argv; never runs anything.
  Future<RoomAction> propose({
    required String kind,
    required Map<String, String> params,
    String proposedBy = 'lead',
    String roomId = kGeneralRoomId,
  }) async {
    final clean = validate(kind.trim(), params);
    final at = _iso();
    final action = RoomAction.fromJson({
      'id': 0,
      'roomId': roomId,
      'kind': kind.trim(),
      'params': clean,
      'argv': argvFor(kind.trim(), clean),
      'status': ActionStatus.proposed,
      'proposedBy': proposedBy,
      'created': at,
      'proposedAt': at,
    });
    return store.saveAction(action);
  }

  Future<RoomAction> _load(String actionId) async {
    final id = int.tryParse(actionId.trim());
    final found = id == null ? null : await store.action(id);
    if (found == null) throw RoomActionException(404, 'unknown action $actionId');
    return found;
  }

  /// Approves a proposed action and executes it; failures are recorded as data.
  Future<RoomAction> approve(String actionId) async {
    final current = _json(await _load(actionId));
    final status = _statusOf(current);
    if (status != ActionStatus.proposed) {
      throw RoomActionException(409, 'action $actionId is $status - only proposed actions can be approved');
    }
    current['status'] = ActionStatus.approved;
    current['approvedAt'] = _iso();
    final approved = _json(await store.saveAction(RoomAction.fromJson(current)));
    final kind = '${approved['kind'] ?? current['kind'] ?? ''}';
    final params = _paramsOf(approved['params'] ?? current['params']);
    var argv = _argvOf(approved['argv'] ?? current['argv']);
    if (argv.isEmpty) argv = argvFor(kind, params);

    final ({int exitCode, String tail}) outcome;
    if (kind == 'merge') {
      outcome = await _merge(argv, params['repoPath'] ?? '');
    } else {
      final r = await shell.runProcess(
        argv.first,
        argv.sublist(1),
        workingDirectory: configRoot,
        environment: environment,
        includeParentEnvironment: false,
        timeout: timeout,
      );
      outcome = (exitCode: r.exitCode, tail: r.tail(chars: kActionOutputTailChars));
    }
    approved
      ..['status'] = ActionStatus.executed
      ..['executedAt'] = _iso()
      ..['exitCode'] = outcome.exitCode
      ..['outputTail'] = _cap(outcome.tail);
    return store.saveAction(RoomAction.fromJson(approved));
  }

  static String _cap(String text) =>
      text.length <= kActionOutputTailChars ? text : text.substring(text.length - kActionOutputTailChars);

  static String _resolved(String path) {
    final n = PathRoots.normalize(path);
    try {
      if (FileSystemEntity.typeSync(n) != FileSystemEntityType.notFound) {
        return PathRoots.normalize(Directory(n).resolveSymbolicLinksSync());
      }
    } catch (_) {
      // Fall back to the lexical path.
    }
    return n;
  }

  Future<({int exitCode, String tail})> _merge(List<String> argv, String rawRepo) async {
    final repoPath = rawRepo.trim();
    if (!repoPath.startsWith('/')) {
      return (exitCode: 1, tail: 'refused: repoPath "$repoPath" is not absolute');
    }
    if (!Directory(repoPath).existsSync()) {
      return (exitCode: 1, tail: 'refused: repoPath $repoPath is not an existing directory');
    }
    final repo = _resolved(repoPath);
    final cache = _resolved('$home/repos');
    if (repo == cache || repo.startsWith('$cache/')) {
      return (exitCode: 1, tail: 'refused: $repoPath is Gantry\'s cache clone below $cache - merge only in the developer repo');
    }
    final env = {...environment, 'GIT_TERMINAL_PROMPT': '0'};
    final ShellResult status = await shell.runProcess(
      'git',
      const ['status', '--porcelain'],
      workingDirectory: repoPath,
      environment: env,
      includeParentEnvironment: false,
      timeout: timeout,
    );
    if (status.exitCode != 0) {
      return (
        exitCode: 1,
        tail: 'refused: git status --porcelain failed in $repoPath (exit ${status.exitCode}): ${status.tail(chars: 2000)}',
      );
    }
    if (status.output.trim().isNotEmpty) {
      return (exitCode: 1, tail: 'refused: working tree of $repoPath is not clean\n${status.tail(chars: 2000)}');
    }
    final r = await shell.runProcess(
      argv.first,
      argv.sublist(1),
      workingDirectory: repoPath,
      environment: env,
      includeParentEnvironment: false,
      timeout: timeout,
    );
    return (exitCode: r.exitCode, tail: r.tail(chars: kActionOutputTailChars));
  }

  /// Rejects a proposed action for good; it never executes.
  Future<RoomAction> reject(String actionId) async {
    final current = _json(await _load(actionId));
    final status = _statusOf(current);
    if (status != ActionStatus.proposed) {
      throw RoomActionException(409, 'action $actionId is $status - only proposed actions can be rejected');
    }
    current
      ..['status'] = ActionStatus.rejected
      ..['rejectedAt'] = _iso();
    return store.saveAction(RoomAction.fromJson(current));
  }

  /// Actions newest first, optionally filtered by [status].
  Future<List<RoomAction>> list({String? status}) => store.listActions(status: status);
}
