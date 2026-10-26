import 'dart:convert';
import 'dart:io';

import 'package:ohlhof_software_ai_core/schema.dart';
import 'package:ohlhof_software_ai_core/workspace.dart' show ShellResult, ShellRunner;

import '../config/validation.dart';
import '../config/yaml_loader.dart';
import '../engine/escalation.dart';
import '../events/run_folder.dart';
import '../sandbox/workspace_sandbox.dart';
import '../server/run_queue.dart';
import '../server/supervisor.dart' show resolveGantryBin;
import 'path_roots.dart';
import 'room_command_runner.dart';
import 'room_file_writer.dart';
import 'room_models.dart';
import 'room_redactor.dart';
import 'room_store.dart';
import 'room_tools.dart' show capHeadTail;

/// The refusal reason of a write_file proposal whose content holds the value of a redacted secret.
const String kRoomWriteSecretRefusal =
    'write_file refused: the content contains the value of a redacted secret; it is never written or masked - ask Frank';

/// One parameter of an action kind: its name, what it means and whether the kind requires it.
class RoomActionParam {
  /// Creates a parameter definition.
  const RoomActionParam({required this.name, required this.description, this.required = false});

  /// The parameter name as voices and the API send it.
  final String name;

  /// What the parameter means (shown to voices in the tool schema).
  final String description;

  /// True when the kind cannot be proposed without it.
  final bool required;
}

/// The single definition of one action kind: what it does and exactly which parameters it accepts.
class RoomActionSpec {
  /// Creates an action kind definition.
  const RoomActionSpec({required this.kind, required this.summary, required this.params});

  /// The action kind (an `ActionKind` value).
  final String kind;

  /// One line on what the action does.
  final String summary;

  /// Every parameter the kind accepts, in display order.
  final List<RoomActionParam> params;

  /// Names of the required parameters.
  List<String> get requiredParams => [for (final p in params) if (p.required) p.name];

  /// Names of the optional parameters.
  List<String> get optionalParams => [for (final p in params) if (!p.required) p.name];

  /// Names of every accepted parameter.
  List<String> get paramNames => [for (final p in params) p.name];
}

/// Every action kind with its exact parameters; `validate` and the voice proposal schema are both generated from it.
const Map<String, RoomActionSpec> kRoomActionSpecs = {
  ActionKind.answer: RoomActionSpec(
    kind: ActionKind.answer,
    summary: 'answers a waiting Gantry escalation (gantry answer); needs an option or a text (at least one)',
    params: [
      RoomActionParam(
        name: 'escalationId',
        description: 'Escalation id (runId.eN) of the waiting escalation.',
        required: true,
      ),
      RoomActionParam(
        name: 'option',
        description: 'Option id of the answer; answer needs an option or a text (at least one).',
      ),
      RoomActionParam(
        name: 'text',
        description: 'Free text of the answer; answer needs an option or a text (at least one).',
      ),
    ],
  ),
  ActionKind.validate: RoomActionSpec(
    kind: ActionKind.validate,
    summary: 'validates a run file (gantry validate)',
    params: [
      RoomActionParam(
        name: 'runFile',
        description: 'Run file relative to the config root, e.g. workspaces/ws/runs/x.run.yaml.',
        required: true,
      ),
    ],
  ),
  ActionKind.run: RoomActionSpec(
    kind: ActionKind.run,
    summary: 'starts a run from a run file (gantry run)',
    params: [
      RoomActionParam(
        name: 'runFile',
        description: 'Run file relative to the config root, e.g. workspaces/ws/runs/x.run.yaml.',
        required: true,
      ),
    ],
  ),
  ActionKind.cancel: RoomActionSpec(
    kind: ActionKind.cancel,
    summary: 'requests cancellation of a run (gantry cancel)',
    params: [
      RoomActionParam(
        name: 'runId',
        description: 'Run id (the folder name below home/runs).',
        required: true,
      ),
    ],
  ),
  ActionKind.merge: RoomActionSpec(
    kind: ActionKind.merge,
    summary:
        'fast-forward merges the run branch gantry/runId into the developer repo (git merge --ff-only); '
        'the repo path comes from workspace.yaml',
    params: [
      RoomActionParam(
        name: 'runId',
        description: 'Run id (the folder name below home/runs).',
        required: true,
      ),
      RoomActionParam(
        name: 'project',
        description:
            'Workspace project to merge; needed when the workspace has several projects. '
            'The developer repo path comes from workspace.yaml.',
      ),
    ],
  ),
  ActionKind.writeFile: RoomActionSpec(
    kind: ActionKind.writeFile,
    summary: 'write one whole text file inside the write roots (diff shown before approval)',
    params: [
      RoomActionParam(
        name: 'path',
        description:
            'Absolute file path (starting with /) inside the write roots (workspaces, room, stacks or tmp below the '
            'config root); must not contain "..". A relative path is refused as ambiguous - when the location is '
            'unclear, ask Frank instead of guessing.',
        required: true,
      ),
      RoomActionParam(
        name: 'content',
        description: 'The full new file content (the whole file, not a diff); it is written exactly as given.',
        required: true,
      ),
    ],
  ),
  ActionKind.command: RoomActionSpec(
    kind: ActionKind.command,
    summary: 'run one exact shell command line after approval (timeout, output tail returned)',
    params: [
      RoomActionParam(
        name: 'command',
        description: 'The exact shell command line to run after approval.',
        required: true,
      ),
      RoomActionParam(
        name: 'cwd',
        description:
            'Absolute working directory (starting with /) inside the read roots. A relative or missing directory is '
            'refused as ambiguous - when it is unclear, ask Frank instead of guessing.',
        required: true,
      ),
    ],
  ),
};

/// The action kinds a voice may propose (the keys of `kRoomActionSpecs`).
const List<String> kRoomActionKinds = [
  ActionKind.answer,
  ActionKind.validate,
  ActionKind.run,
  ActionKind.cancel,
  ActionKind.merge,
  ActionKind.writeFile,
  ActionKind.command,
];

/// Legacy output cap (4000 chars); only the default of `RoomActions.actionOutputChars` when no room.yaml value is wired in.
const int kActionOutputTailChars = 4000;

/// A string schema property with a description and an optional enum; renders the same in every dialect.
class DescribedStringProperty extends JsonProperty {
  /// Creates the property named [name].
  DescribedStringProperty(String name, {required this.description, this.enumValues = const []})
    : super(name, JsonPropertyType.string);

  /// The description shown to the model.
  final String description;

  /// The allowed values (empty = any string).
  final List<String> enumValues;

  @override
  Map<String, dynamic> toSchema(SchemaDialect d) => {
    'type': 'string',
    'description': description,
    if (enumValues.isNotEmpty) 'enum': List<String>.of(enumValues),
  };
}

/// The voice proposal tool schema: a flat object array with a `kind` enum plus the union of all parameters, generated from `kRoomActionSpecs`.
JsonProperty roomProposalProperty({String name = 'proposedActions'}) {
  final descriptions = <String, String>{};
  final requiredFor = <String, List<String>>{};
  final optionalFor = <String, List<String>>{};
  for (final spec in kRoomActionSpecs.values) {
    for (final p in spec.params) {
      descriptions.putIfAbsent(p.name, () => p.description);
      (p.required ? requiredFor : optionalFor).putIfAbsent(p.name, () => <String>[]).add(spec.kind);
    }
  }
  final kindLines = [
    for (final spec in kRoomActionSpecs.values)
      '${spec.kind} (required: ${spec.requiredParams.isEmpty ? 'none' : spec.requiredParams.join(', ')}'
          '${spec.optionalParams.isEmpty ? '' : '; optional: ${spec.optionalParams.join(', ')}'})',
  ];
  final props = <String, JsonProperty>{
    'kind': DescribedStringProperty(
      'kind',
      description:
          'The action kind. Pick exactly one kind and fill only the parameters that kind needs; every other field '
          'is an empty string. Kinds: ${kindLines.join('; ')}.',
      enumValues: kRoomActionSpecs.keys.toList(),
    ),
  };
  for (final entry in descriptions.entries) {
    final req = requiredFor[entry.key] ?? const <String>[];
    final opt = optionalFor[entry.key] ?? const <String>[];
    final sb = StringBuffer(entry.value);
    if (req.isNotEmpty) sb.write(' Required for: ${req.join(', ')}.');
    if (opt.isNotEmpty) sb.write(' Optional for: ${opt.join(', ')}.');
    sb.write(' Empty string for every other kind.');
    props[entry.key] = DescribedStringProperty(entry.key, description: sb.toString());
  }
  return ArrayProperty(name, itemsType: JsonPropertyType.object, objectProperties: props);
}

/// The action help text for voices: a header line plus one line per kind, generated from `kRoomActionSpecs`.
String roomActionHelpText() {
  final sb = StringBuffer()
    ..writeln(
      'You may only PROPOSE actions via proposedActions; Frank approves or rejects each one and nothing runs without '
      'his approval. Pick one kind per item, fill only its parameters and leave every unused field an empty string.',
    );
  for (final spec in kRoomActionSpecs.values) {
    final req = spec.requiredParams;
    final opt = spec.optionalParams;
    sb.writeln(
      '- ${spec.kind}: ${spec.summary}; required: ${req.isEmpty ? 'none' : req.join(', ')}; '
      'optional: ${opt.isEmpty ? 'none' : opt.join(', ')}',
    );
  }
  return sb.toString().trimRight();
}

/// Kind and non-empty parameters of one proposal item of the flat schema (`content` kept verbatim); never throws (`validate` refuses bad ones).
({String kind, Map<String, String> params}) proposalFromJson(Map<String, dynamic> item) {
  final kind = '${item['kind'] ?? ''}'.trim();
  final params = <String, String>{};
  for (final e in item.entries) {
    if (e.key == 'kind') continue;
    final v = e.value;
    if (v is! String && v is! num) continue;
    final s = '$v'.trim();
    if (s.isNotEmpty) params[e.key] = e.key == 'content' ? '$v' : s;
  }
  return (kind: kind, params: params);
}

/// The tool-result text of an executed action for the proposing voice: a header line plus the stored (already redacted) output tail or error.
String actionResultText(RoomAction a) {
  final head = 'action #${a.id} ${a.kind} ${a.status}${a.exitCode == null ? '' : ' exit ${a.exitCode}'}';
  final body = a.outputTail.trim().isNotEmpty ? a.outputTail : a.error;
  return body.trim().isEmpty ? head : '$head\n$body';
}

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

/// Approval-gated Gantry actions: voices propose, only [approve] executes.
class RoomActions {
  /// Creates the action service; [environment] is passed explicitly to every process, `repoResolver` replaces the workspace.yaml lookup of merge (tests); write roots, read roots, deny patterns and the redactor default to the decision defaults; [queue] receives approved run actions, [actionOutputChars] caps stored output (head plus tail).
  RoomActions({
    required this.store,
    required String home,
    required String configRoot,
    this.machineFile,
    String? gantryBin,
    this.shell = const ShellRunner(),
    Map<String, String>? environment,
    this.timeout = const Duration(minutes: 20),
    this.commandTimeout = const Duration(seconds: 300),
    List<String>? writeRoots,
    PathRoots? readRoots,
    List<String>? denyPatterns,
    RoomRedactor? redactor,
    DateTime Function()? now,
    this._repoResolver,
    this.queue,
    this.actionOutputChars = kActionOutputTailChars,
  }) : home = _trim(home),
       configRoot = _trim(configRoot),
       environment = Map.unmodifiable(environment ?? Platform.environment),
       gantryBin = _bin(gantryBin, environment ?? Platform.environment),
       writeRoots = List.unmodifiable(writeRoots ?? defaultRoomWriteRoots(_trim(configRoot))),
       readRoots = readRoots ?? PathRoots([_parentOf(_trim(configRoot)), _trim(home)]),
       denyPatterns = List.unmodifiable(denyPatterns ?? kDefaultCommandDenyPatterns),
       redactor = redactor ?? RoomRedactor.fromEnvironment(environment ?? Platform.environment),
       _now = now ?? _utcNow;

  /// The room store persisting the actions.
  final RoomStore store;

  /// The Gantry home.
  final String home;

  /// The config root run files are relative to.
  final String configRoot;

  /// Machine file passed to the gantry CLI (optional).
  final String? machineFile;

  /// The gantry executable (see `resolveGantryBin`).
  final String gantryBin;

  /// Runs the processes.
  final ShellRunner shell;

  /// The explicit child environment.
  final Map<String, String> environment;

  /// Timeout of one executed gantry or git command.
  final Duration timeout;

  /// Timeout of one command action.
  final Duration commandTimeout;

  /// The roots a write_file action may write inside.
  final List<String> writeRoots;

  /// The read roots a command working directory must lie inside.
  final PathRoots readRoots;

  /// The hard-deny patterns that mark a command as dangerous.
  final List<String> denyPatterns;

  /// Redacts secret values before output or errors are stored; write_file content holding a secret is refused instead.
  final RoomRedactor redactor;

  /// The server run queue that approved run actions are enqueued into; null keeps the old foreground `gantry run` path (tests only).
  final RunQueue? queue;

  /// Max chars of action output kept with an executed action (head plus tail, see room.yaml actionOutputChars).
  final int actionOutputChars;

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

  static String _parentOf(String path) {
    final idx = path.lastIndexOf('/');
    if (idx <= 0) return '/';
    return path.substring(0, idx);
  }

  static String _bin(String? explicit, Map<String, String> env) =>
      resolveGantryBin(explicit: explicit, environment: env);

  String _iso() => _now().toUtc().toIso8601String();

  static Map<String, Object?> _json(RoomAction a) => Map<String, Object?>.from(a.toJson());

  static String _statusOf(Map<String, Object?> j) => '${j['status'] ?? ''}';

  static bool _truthy(Object? v) => v == true || '${v ?? ''}'.trim().toLowerCase() == 'true';

  static bool _hasDotDot(String p) => p.replaceAll('\\', '/').split('/').any((s) => s.trim() == '..');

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

  static String _requireAbsoluteCwd(Map<String, String> present) {
    final cwd = (present['cwd'] ?? '').trim();
    if (!isAbsoluteRoomPath(cwd)) {
      throw RoomActionException(400, '$kRoomAmbiguousLocation (working directory: "$cwd")');
    }
    return cwd;
  }

  RoomFileWriter _writer() => RoomFileWriter(configRoot: configRoot, writeRoots: writeRoots, redact: redactor.redact);

  RoomCommandRunner _runner() => RoomCommandRunner(
    readRoots: readRoots,
    denyPatterns: denyPatterns,
    environment: environment,
    redact: redactor.redact,
    shell: shell,
    timeout: commandTimeout,
    tailChars: actionOutputChars,
    keepHead: true,
  );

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

  /// The validated, normalized params of [kind] checked against `kRoomActionSpecs` (blank values count as absent; write_file paths and command working directories must be absolute); throws [RoomActionException] (400) when invalid.
  Map<String, String> validate(String kind, Map<String, String> params) {
    final spec = kRoomActionSpecs[kind];
    if (spec == null) {
      throw RoomActionException(400, 'unknown action kind "$kind" (kinds: ${kRoomActionSpecs.keys.join(', ')})');
    }
    final present = <String, String>{
      for (final e in params.entries)
        if (e.value.trim().isNotEmpty) e.key: e.value,
    };
    final allowed = spec.paramNames;
    for (final key in present.keys) {
      if (!allowed.contains(key)) {
        throw RoomActionException(
          400,
          '$kind does not accept parameter $key (allowed: ${allowed.isEmpty ? 'none' : allowed.join(', ')})',
        );
      }
    }
    if (kind == ActionKind.command) _requireAbsoluteCwd(present);
    for (final name in spec.requiredParams) {
      if (!present.containsKey(name)) {
        throw RoomActionException(400, '$kind requires parameter $name (required: ${spec.requiredParams.join(', ')})');
      }
    }
    switch (kind) {
      case ActionKind.answer:
        final id = _req(present, 'escalationId', kind);
        final runId = EscalationStore.runIdOf(id);
        if (runId == null || !RunQueue.isValidRunId(runId)) {
          throw RoomActionException(400, 'invalid escalationId "$id"');
        }
        final text = (present['text'] ?? '').trim();
        final option = (present['option'] ?? '').trim();
        if (text.isEmpty && option.isEmpty) throw const RoomActionException(400, 'answer needs a text or an option');
        return {'escalationId': id, if (option.isNotEmpty) 'option': option, if (text.isNotEmpty) 'text': text};
      case ActionKind.validate:
      case ActionKind.run:
        final raw = _req(present, 'runFile', kind);
        try {
          return {'runFile': RunQueue.normalizeRunFileRel(raw)};
        } on QueueException catch (e) {
          throw RoomActionException(400, e.message);
        }
      case ActionKind.cancel:
        return {'runId': _runId(present, kind)};
      case ActionKind.writeFile:
        final path = _req(present, 'path', kind);
        if (_hasDotDot(path)) {
          throw RoomActionException(
            400,
            'write_file: path "$path" contains ".." - give a path inside the write roots (${writeRoots.join(', ')})',
          );
        }
        if (!isAbsoluteRoomPath(path)) {
          throw RoomActionException(400, '$kRoomAmbiguousLocation (path: "$path")');
        }
        return {'path': path, 'content': present['content']!};
      case ActionKind.command:
        final line = _req(present, 'command', kind);
        if (line.contains('\u0000')) throw const RoomActionException(400, 'command contains a NUL character');
        final cwd = _requireAbsoluteCwd(present);
        return {'command': line, 'cwd': cwd};
      default:
        final runId = _runId(present, kind);
        final project = (present['project'] ?? '').trim();
        if (project.isNotEmpty && !kSimpleNamePattern.hasMatch(project)) {
          throw RoomActionException(400, 'invalid project "$project" for merge of run $runId');
        }
        final repoPath = (_repoResolver ?? resolveMergeRepo)(runId, project).trim();
        if (repoPath.isEmpty) throw RoomActionException(400, 'merge: no repo path resolved for run $runId');
        return {'runId': runId, if (project.isNotEmpty) 'project': project, 'repoPath': repoPath};
    }
  }

  /// The exact argv of [kind] with [params] (global gantry options before the command; display argv for write_file and command).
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
      case ActionKind.writeFile:
        return ['write_file', params['path'] ?? ''];
      case ActionKind.command:
        return [params['command'] ?? ''];
      default:
        throw RoomActionException(400, 'unknown action kind "$kind"');
    }
  }

  Map<String, Object?> _prepareWrite(Map<String, String> clean) {
    final raw = clean['path'] ?? '';
    final content = clean['content'] ?? '';
    if (redactor.redact(content) != content) {
      throw const RoomActionException(400, kRoomWriteSecretRefusal);
    }
    if (_hasDotDot(raw)) {
      throw RoomActionException(400, 'write_file: path "$raw" contains ".."');
    }
    final RoomWritePlan plan;
    try {
      plan = _writer().prepare(raw, content);
    } on RoomToolDenied catch (e) {
      throw RoomActionException(
        400,
        'write_file refused for "$raw": ${e.reason} (write roots: ${writeRoots.join(', ')})',
      );
    } on FileSystemException catch (e) {
      throw RoomActionException(400, 'write_file refused for "$raw": ${e.message}');
    }
    return {
      'path': plan.path,
      'content': content,
      'diff': redactor.redact(plan.diff),
      'newFile': plan.isNewFile,
      'bytes': plan.byteCount,
    };
  }

  Map<String, Object?> _prepareCommand(Map<String, String> clean) {
    final runner = _runner();
    final String line;
    try {
      line = runner.normalizeCommandLine(clean['command'] ?? '');
    } on RoomToolDenied catch (e) {
      throw RoomActionException(400, 'command refused: ${e.reason}');
    }
    final cwdRaw = clean['cwd'] ?? '';
    final String cwd;
    try {
      cwd = runner.resolveWorkingDirectory(cwdRaw);
    } on RoomToolDenied catch (e) {
      throw RoomActionException(
        400,
        'command: working directory "$cwdRaw" refused: ${e.reason} (read roots: ${readRoots.roots.join(', ')})',
      );
    }
    final matches = runner.dangerousMatches(line);
    return {
      'command': line,
      'cwd': cwd,
      'dangerous': matches.isNotEmpty,
      'matchedPattern': matches.isEmpty ? '' : matches.first,
    };
  }

  /// Stores a proposed action with its argv (write_file with its diff and exact content, command with its dangerous flag); never runs anything.
  Future<RoomAction> propose({
    required String kind,
    required Map<String, String> params,
    String proposedBy = 'lead',
    String roomId = kGeneralRoomId,
  }) async {
    final k = kind.trim();
    final clean = validate(k, params);
    final Map<String, Object?> stored;
    final List<String> argv;
    if (k == ActionKind.writeFile) {
      stored = _prepareWrite(clean);
      argv = argvFor(k, {'path': '${stored['path']}'});
    } else if (k == ActionKind.command) {
      stored = _prepareCommand(clean);
      argv = argvFor(k, {'command': '${stored['command']}'});
    } else {
      stored = clean;
      argv = argvFor(k, clean);
    }
    final at = _iso();
    final action = RoomAction.fromJson({
      'id': 0,
      'roomId': roomId,
      'kind': k,
      'params': stored,
      'argv': argv,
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

  /// Approves a proposed action and executes it (a run with a queue is only enqueued); a dangerous command needs [confirm], failures are recorded as data.
  Future<RoomAction> approve(String actionId, {bool confirm = false}) async {
    final loaded = await _load(actionId);
    final current = _json(loaded);
    final status = _statusOf(current);
    if (status != ActionStatus.proposed) {
      throw RoomActionException(409, 'action $actionId is $status - only proposed actions can be approved');
    }
    if (loaded.kind == ActionKind.command && _truthy(loaded.params['dangerous']) && !confirm) {
      final pattern = '${loaded.params['matchedPattern'] ?? ''}';
      throw RoomActionException(400, 'dangerous command (matches "$pattern") needs an approval with confirm');
    }
    current['status'] = ActionStatus.approved;
    current['approvedAt'] = _iso();
    final approved = _json(await store.saveAction(RoomAction.fromJson(current)));
    final kind = '${approved['kind'] ?? current['kind'] ?? ''}';
    if (kind == ActionKind.writeFile) return _executeWrite(approved, loaded);
    if (kind == ActionKind.command) return _executeCommand(approved, loaded);

    final params = _paramsOf(approved['params'] ?? current['params']);
    final q = queue;
    if (kind == ActionKind.run && q != null) return _enqueueRun(approved, params, q);

    var argv = _argvOf(approved['argv'] ?? current['argv']);
    if (argv.isEmpty) argv = argvFor(kind, params);

    final ({int exitCode, String tail}) outcome;
    if (kind == 'merge') {
      outcome = await _merge(argv, params['repoPath'] ?? '');
    } else {
      // Kind run without a queue keeps the foreground gantry run path (tests only).
      final r = await shell.runProcess(
        argv.first,
        argv.sublist(1),
        workingDirectory: configRoot,
        environment: environment,
        includeParentEnvironment: false,
        timeout: timeout,
      );
      outcome = (exitCode: r.exitCode, tail: r.output);
    }
    approved
      ..['status'] = ActionStatus.executed
      ..['executedAt'] = _iso()
      ..['exitCode'] = outcome.exitCode
      ..['outputTail'] = _cap(redactor.redact(outcome.tail));
    return store.saveAction(RoomAction.fromJson(approved));
  }

  Future<RoomAction> _enqueueRun(Map<String, Object?> approved, Map<String, String> params, RunQueue q) async {
    final runFile = params['runFile'] ?? '';
    void failed(String error) {
      approved
        ..['status'] = ActionStatus.failed
        ..['executedAt'] = _iso()
        ..['exitCode'] = -1
        ..['error'] = redactor.redact(error);
    }

    try {
      final runId = await q.enqueue(
        configRoot: configRoot,
        runFileRel: runFile,
        machineFile: machineFile,
        acceptCommands: false,
      );
      approved
        ..['status'] = ActionStatus.executed
        ..['executedAt'] = _iso()
        ..['exitCode'] = 0
        ..['outputTail'] = _cap(redactor.redact('queued run $runId'));
    } on ConfigException catch (e) {
      failed('run file invalid:\n${e.issues.map((i) => i.toLabeledString()).join('\n')}');
    } on QueueException catch (e) {
      failed('enqueue refused (${e.statusCode}): ${e.message}');
    } catch (e) {
      failed('enqueue failed: $e');
    }
    return store.saveAction(RoomAction.fromJson(approved));
  }

  Future<RoomAction> _executeWrite(Map<String, Object?> approved, RoomAction action) async {
    final path = '${action.params['path'] ?? ''}';
    final content = '${action.params['content'] ?? ''}';
    final storedDiff = '${action.params['diff'] ?? ''}';
    try {
      final r = await _writer().write(path, content);
      final diff = r.diff.isEmpty ? storedDiff : r.diff;
      approved
        ..['status'] = ActionStatus.executed
        ..['executedAt'] = _iso()
        ..['exitCode'] = 0
        ..['outputTail'] = _cap(redactor.redact('wrote ${r.path} (${r.byteCount} bytes)\n$diff'));
    } catch (e) {
      final message = e is RoomToolDenied ? e.reason : '$e';
      approved
        ..['status'] = ActionStatus.failed
        ..['executedAt'] = _iso()
        ..['error'] = redactor.redact('write_file $path failed: $message');
    }
    return store.saveAction(RoomAction.fromJson(approved));
  }

  Future<RoomAction> _executeCommand(Map<String, Object?> approved, RoomAction action) async {
    final line = '${action.params['command'] ?? ''}';
    final cwd = '${action.params['cwd'] ?? ''}';
    try {
      final r = await _runner().run(line, workingDirectory: cwd);
      approved
        ..['executedAt'] = _iso()
        ..['exitCode'] = r.exitCode
        ..['outputTail'] = _cap(redactor.redact(r.outputTail));
      if (r.isSuccess) {
        approved['status'] = ActionStatus.executed;
      } else {
        approved
          ..['status'] = ActionStatus.failed
          ..['error'] = r.timedOut ? 'timed out after ${commandTimeout.inSeconds}s' : 'exit ${r.exitCode}';
      }
    } catch (e) {
      final message = e is RoomToolDenied ? e.reason : '$e';
      approved
        ..['status'] = ActionStatus.failed
        ..['executedAt'] = _iso()
        ..['error'] = redactor.redact('command failed: $message');
    }
    return store.saveAction(RoomAction.fromJson(approved));
  }

  String _cap(String text) => capHeadTail(text, maxChars: actionOutputChars);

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
    return (exitCode: r.exitCode, tail: r.output);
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
