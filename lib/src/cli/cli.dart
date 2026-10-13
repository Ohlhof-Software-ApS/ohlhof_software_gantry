import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:http/http.dart' as http;
import 'package:ohlhof_software_ai_core/providers.dart' show StructuredProvider;
import 'package:ohlhof_software_ai_core/workspace.dart' show ShellRunner;

import '../config/config_bundle.dart';
import '../config/machine_config.dart';
import '../config/validation.dart';
import '../config/yaml_loader.dart';
import '../engine/escalation.dart';
import '../engine/merge_hook.dart';
import '../engine/run_engine.dart';
import '../engine/run_state.dart';
import '../engine/step_context.dart';
import '../events/run_folder.dart';
import '../gates/gate_runner.dart';
import '../knowledge/findings_ledger.dart';
import '../notify/run_notifier.dart';
import '../notify/smtp_notifier.dart';
import '../runners/runner.dart';
import '../sandbox/command_allowlist.dart';
import '../sandbox/git_client.dart';
import '../sandbox/repo_cache.dart';
import '../sandbox/toolchain_resolver.dart';
import '../sandbox/workspace_sandbox.dart';
import '../server/run_queue.dart' show processAlive;
import '../steps/implement/wp_executor.dart';
import '../steps/step_registry.dart';
import 'doctor.dart';

/// The Gantry CLI version.
const String kGantryVersion = '0.1.0';

/// Runs the `gantry` CLI with [args] and returns the exit code.
Future<int> runCli(List<String> args, {IOSink? out, IOSink? err}) async {
  final o = out ?? stdout;
  final e = err ?? stderr;
  final runner = GantryCommandRunner(out: o, err: e);
  try {
    return await runner.run(args) ?? 0;
  } on UsageException catch (error) {
    e.writeln(error);
    return 64;
  } on ConfigException catch (error) {
    for (final issue in error.issues) {
      e.writeln(issue.toLabeledString());
    }
    return 2;
  }
}

/// The engine and the services it was built with.
class BuiltEngine {
  /// Creates the record.
  const BuiltEngine({required this.engine, required this.services, required this.sandbox, required this.allowlist});

  /// The engine.
  final RunEngine engine;

  /// The registered services.
  final ServiceRegistry services;

  /// The workspace sandbox (hook + service).
  final WorkspaceSandbox sandbox;

  /// The command allowlist.
  final CommandAllowlist allowlist;
}

/// The single place the engine is assembled; later work packages extend it
/// additively (more steps, hooks, notifier). Without [notifier] the SMTP
/// notifier is used when the machine mail host env is set, else NoOp.
BuiltEngine buildEngine({
  required ConfigBundle bundle,
  required String home,
  CommandAllowlist? allowlist,
  ShellRunner shell = const ShellRunner(),
  Map<String, String>? environment,
  Map<String, StructuredProvider>? providers,
  StepRegistry registry = const StepRegistry(),
  RunNotifier? notifier,
  bool listenSigint = false,
}) {
  final env = environment ?? Platform.environment;
  final toolchains = ToolchainResolver(bundle.machine, shell: shell, parentEnvironment: env);
  final git = GitClient(shell, toolchains.buildEnvironment());
  final repoCache = RepoCache(home: home, git: git);
  final list = allowlist ?? CommandAllowlist.fromBundle(bundle);
  final sandbox = WorkspaceSandbox(git: git, repoCache: repoCache, toolchains: toolchains);
  final runners = RunnerRegistry.fromMachine(
    bundle.machine,
    RunnerDeps(
      shell: shell,
      allowlist: list,
      git: git,
      repoDirOf: sandbox.repoDir,
      workspace: bundle.workspace,
      home: home,
      environment: env,
    ),
  );
  final gates = GateRunner.forSandbox(sandbox, toolchains, runners);
  final wpExecutor = WpExecutor();
  final mergeHook = MergeHook(sandbox: sandbox);
  final services = ServiceRegistry()
    ..register<ShellRunner>(shell)
    ..register<GitClient>(git)
    ..register<RepoCache>(repoCache)
    ..register<ToolchainResolver>(toolchains)
    ..register<CommandAllowlist>(list)
    ..register<RunnerRegistry>(runners)
    ..register<WorkspaceSandbox>(sandbox)
    ..register<GateRunner>(gates)
    ..register<WpExecutor>(wpExecutor)
    ..register<MergeHook>(mergeHook);
  final mail = bundle.machine.mail;
  final resolvedNotifier =
      notifier ??
      (mail != null && SmtpNotifier.isConfigured(bundle.machine, env)
          ? SmtpNotifier(
              mail: mail,
              environment: env,
              workspace: bundle.run.workspace,
              run: bundle.run.name,
              home: home,
            )
          : const NoOpRunNotifier());
  final engine = RunEngine(
    bundle: bundle,
    registry: registry,
    services: services,
    notifier: resolvedNotifier,
    hooks: [sandbox, gates, wpExecutor, mergeHook, RunnerEventsHook(runners), const FindingsLedgerHook()],
    providers: providers,
    env: env,
    listenSigint: listenSigint,
  );
  return BuiltEngine(engine: engine, services: services, sandbox: sandbox, allowlist: list);
}

/// Streams new content of a log file to a sink while a run executes.
class LogTailer {
  /// Creates a tailer; [fromEnd] skips the existing content.
  LogTailer(this.path, this.sink, {this.interval = const Duration(milliseconds: 250), bool fromEnd = false})
    : _offset = fromEnd && File(path).existsSync() ? File(path).lengthSync() : 0;

  /// The file.
  final String path;

  /// Where new content goes.
  final IOSink sink;

  /// Poll interval.
  final Duration interval;

  int _offset;
  Timer? _timer;

  /// Starts polling.
  void start() => _timer ??= Timer.periodic(interval, (_) => _poll());

  void _poll() {
    final file = File(path);
    if (!file.existsSync()) return;
    final length = file.lengthSync();
    if (length <= _offset) return;
    final raf = file.openSync();
    try {
      raf.setPositionSync(_offset);
      final bytes = raf.readSync(length - _offset);
      _offset = length;
      sink.write(utf8.decode(bytes, allowMalformed: true));
    } finally {
      raf.closeSync();
    }
  }

  /// Stops polling after a final read.
  Future<void> stop() async {
    _timer?.cancel();
    _timer = null;
    _poll();
  }
}

String _expandHome(String raw) {
  final t = raw.trim();
  final home = Platform.environment['HOME'] ?? '';
  if (t == '~') return home;
  if (t.startsWith('~/')) return '$home${t.substring(1)}';
  return t;
}

String _absolute(String raw) {
  final p = _expandHome(raw);
  return p.startsWith('/') ? p : '${Directory.current.path}/$p';
}

/// True when [pid] is a live (non-zombie) process.
bool isPidAlive(int pid) => processAlive(pid);

/// The step index a failed, cancelled or interrupted run resumes at.
int resumeIndexOf(RunState state) {
  for (final r in state.stepResults) {
    if (r.status == 'failed' || r.status == 'skipped' || r.status == 'running') return r.index;
  }
  return state.currentStepIndex;
}

/// One `gantry status` line: id, status padded to 13, steps, spent/est, the
/// waiting escalation with its class (when known) and a needs_changes hint.
String formatStatusLine(String id, RunState state, {String? escalationClass}) {
  final waiting = state.waitingEscalationId;
  final waitingPart = waiting == null
      ? ''
      : '  waiting: $waiting${escalationClass == null || escalationClass.isEmpty ? '' : ' ($escalationClass)'}';
  final hint = state.status == RunStatus.needsChanges
      ? '  (gates green, review findings left open by a human - see REPORT.md)'
      : '';
  return '$id  ${state.status.jsonName.padRight(13)}  steps ${state.stepResults.length}  '
      'spent ${formatUsd(state.spentUsd)} / est ${formatUsd(state.estimateUsd)}$waitingPart$hint';
}

String? _escalationClassOf(String runDir, String escalationId) {
  final file = File('$runDir/escalations/$escalationId.json');
  if (!file.existsSync()) return null;
  try {
    final decoded = jsonDecode(file.readAsStringSync());
    if (decoded is Map && decoded['escalationClass'] != null) return '${decoded['escalationClass']}';
  } catch (_) {
    // An unreadable escalation file only loses the class label.
  }
  return null;
}

/// The `gantry` command runner with the global options.
class GantryCommandRunner extends CommandRunner<int> {
  /// Creates the runner.
  GantryCommandRunner({required this.out, required this.err})
    : super('gantry', 'Gantry $kGantryVersion - run-file driven AI build engine.') {
    argParser
      ..addOption('config-root', help: 'Config root (env GANTRY_CONFIG_ROOT, default: current directory).')
      ..addOption('home', help: 'Gantry home (env GANTRY_HOME, overrides machine.home).')
      ..addOption('machine', help: 'Machine file (env GANTRY_MACHINE, default <config-root>/machine/machine.yaml).');
    addCommand(ValidateCommand(this));
    addCommand(DoctorCommand(this));
    addCommand(RunCommand(this));
    addCommand(StatusCommand(this));
    addCommand(LogsCommand(this));
    addCommand(CancelCommand(this));
    addCommand(ResumeCommand(this));
    addCommand(AnswerCommand(this));
    addCommand(SubmitCommand(this));
  }

  /// Standard output.
  final IOSink out;

  /// Error output.
  final IOSink err;
}

/// Base of all gantry commands: global option resolution.
abstract class GantryCommand extends Command<int> {
  /// Creates the command.
  GantryCommand(this.cli);

  /// The runner.
  final GantryCommandRunner cli;

  /// Standard output.
  IOSink get out => cli.out;

  /// Error output.
  IOSink get err => cli.err;

  String? _global(String name) {
    final v = globalResults?[name];
    return v is String && v.trim().isNotEmpty ? v.trim() : null;
  }

  String? _env(String name) {
    final v = Platform.environment[name];
    return v != null && v.trim().isNotEmpty ? v.trim() : null;
  }

  /// The absolute config root.
  String get configRoot => _absolute(_global('config-root') ?? _env('GANTRY_CONFIG_ROOT') ?? Directory.current.path);

  /// The explicit machine file, if any.
  String? get machineFile {
    final v = _global('machine');
    return v == null ? null : _absolute(v);
  }

  /// The machine file path to load.
  String get machinePath => machineFile ?? _absolute(_env('GANTRY_MACHINE') ?? '$configRoot/machine/machine.yaml');

  /// The home override (`--home` or GANTRY_HOME).
  String? get homeOverride {
    final v = _global('home') ?? _env('GANTRY_HOME');
    return v == null ? null : _absolute(v);
  }

  /// Loads the machine file; throws ConfigException on errors.
  MachineConfig loadMachine() {
    final issues = <ValidationIssue>[];
    final path = machinePath;
    final map = loadConfigMap(path, issues);
    final machine = map == null ? null : MachineConfig.fromMap(map, path, issues);
    if (machine == null || issues.any((i) => i.isError)) throw ConfigException(issues);
    return machine;
  }

  /// The Gantry home: override, else machine.home.
  String resolveHome([MachineConfig? machine]) => homeOverride ?? _absolute((machine ?? loadMachine()).home);

  /// The positional argument [index] or a usage error naming [what].
  String positional(int index, String what) {
    final rest = argResults!.rest;
    if (rest.length <= index) usageException('missing $what');
    return rest[index];
  }

  /// Opens a run folder below [home].
  Future<RunFolder> openRun(String home, String runId, {RunEngine? engine}) =>
      RunFolder.open(home, runId, redactor: engine?.redactor);
}

/// `gantry validate <run.yaml>`.
class ValidateCommand extends GantryCommand {
  /// Creates the command.
  ValidateCommand(super.cli) {
    argParser.addFlag('accept-commands', negatable: false, help: 'Consent to non-stack commands.');
  }

  @override
  String get name => 'validate';

  @override
  String get description => 'Validate a run file with its workspace, plan, stacks and machine.';

  @override
  Future<int> run() async {
    final runFile = _absolute(positional(0, 'run file'));
    final result = await ConfigBundle.validateOnly(configRoot: configRoot, runFile: runFile, machineFile: machineFile);
    for (final issue in result.issues) {
      out.writeln(issue.toLabeledString());
    }
    if (result.hasErrors) {
      out.writeln('${result.errors.length} error(s), ${result.warnings.length} warning(s) - not runnable.');
      return 2;
    }
    final bundle = await ConfigBundle.load(configRoot: configRoot, runFile: runFile, machineFile: machineFile);
    final allowlist = CommandAllowlist.fromBundle(bundle);
    if (allowlist.needsConsent) {
      final accept = argResults!['accept-commands'] as bool;
      out.writeln('Commands needing consent:');
      for (final c in allowlist.pending) {
        out.writeln('  ${c.keyPath}: ${c.command}');
      }
      if (!accept) out.writeln('`gantry run` will refuse to start without --accept-commands.');
    }
    out.writeln('valid (${result.warnings.length} warning(s)).');
    return 0;
  }
}

/// `gantry doctor [--workspace w] [--gates]`.
class DoctorCommand extends GantryCommand {
  /// Creates the command.
  DoctorCommand(super.cli) {
    argParser
      ..addOption('workspace', help: 'Only check this workspace.')
      ..addFlag(
        'gates',
        negatable: false,
        help:
            'Also run every gate level of each stack except integration (static, unit, build) in a throwaway '
            'worktree; a red unit gate is a WARN listing the failing tests, an environment failure is a FAIL.',
      );
  }

  @override
  String get name => 'doctor';

  @override
  String get description => 'Check the machine, the workspaces and their manifests.';

  @override
  Future<int> run() async {
    final machine = loadMachine();
    final doctor = Doctor(configRoot: configRoot, machine: machine, home: resolveHome(machine));
    final report = await doctor.run(
      workspace: argResults!['workspace'] as String?,
      gates: argResults!['gates'] as bool,
    );
    out.writeln(report.format());
    return report.hasFail ? 1 : 0;
  }
}

/// `gantry run <run.yaml> [--accept-commands]` (foreground) or
/// `gantry run --server-mode <runId>` (execute an existing queued or
/// interrupted run folder; spawned by the server supervisor).
class RunCommand extends GantryCommand {
  /// Creates the command.
  RunCommand(super.cli) {
    argParser
      ..addFlag('accept-commands', negatable: false, help: 'Consent to non-stack commands.')
      ..addOption('server-mode', help: 'Execute the existing queued/interrupted run folder <runId>.');
  }

  @override
  String get name => 'run';

  @override
  String get description => 'Execute a run in the foreground (or a queued run folder with --server-mode).';

  @override
  Future<int> run() async {
    final serverRun = argResults!['server-mode'] as String?;
    if (serverRun != null && serverRun.trim().isNotEmpty) return _serverMode(serverRun.trim());
    final runFile = _absolute(positional(0, 'run file'));
    final bundle = await ConfigBundle.load(configRoot: configRoot, runFile: runFile, machineFile: machineFile);
    for (final w in bundle.validation.warnings) {
      err.writeln(w.toLabeledString());
    }
    final allowlist = CommandAllowlist.fromBundle(bundle);
    final accept = argResults!['accept-commands'] as bool;
    if (allowlist.needsConsent && !accept) {
      err.writeln('This run contains commands that are not part of any stack profile:');
      for (final c in allowlist.pending) {
        err.writeln('  ${c.keyPath}: ${c.command}');
      }
      err.writeln('Re-run with --accept-commands to consent.');
      return 2;
    }
    if (accept) allowlist.accept();
    final home = resolveHome(bundle.machine);
    final built = buildEngine(bundle: bundle, home: home, allowlist: allowlist, listenSigint: true);
    final folder = await built.engine.prepare(home);
    folder.writeJson('origin.json', {
      'runFile': bundle.runFilePath,
      'configRoot': bundle.configRoot,
      'machineFile': machineFile,
    });
    if (accept && allowlist.consentCommands.isNotEmpty) {
      folder.append('commands_accepted', {
        'message': 'human consented to ${allowlist.consentCommands.length} command(s) via --accept-commands',
        'commands': [for (final c in allowlist.consentCommands) c.toJson()],
      });
    }
    out.writeln('run ${folder.runId} -> ${folder.path}');
    final tailer = LogTailer(folder.logPath, out)..start();
    final status = await built.engine.execute(folder);
    await tailer.stop();
    out.writeln('finished: ${status.jsonName} - report: ${folder.reportPath}');
    return status == RunStatus.succeeded ? 0 : 1;
  }

  Future<int> _serverMode(String runId) async {
    final home = resolveHome();
    final probe = await openRun(home, runId);
    final origin = probe.readJson('origin.json');
    if (origin is! Map || origin['runFile'] is! String) {
      err.writeln('origin.json missing in ${probe.path} - cannot locate the run file.');
      return 2;
    }
    final rawMachine = origin['machineFile'];
    final bundle = await ConfigBundle.load(
      configRoot: '${origin['configRoot'] ?? configRoot}',
      runFile: '${origin['runFile']}',
      machineFile: machineFile ?? (rawMachine is String ? rawMachine : null),
    );
    final state = probe.readState();
    if (state == null) {
      err.writeln('no state.json in ${probe.path}');
      return 2;
    }
    final recorded = state.pid;
    final live =
        (state.status == RunStatus.running || state.status == RunStatus.waitingHuman) &&
        recorded != null &&
        recorded != pid &&
        isPidAlive(recorded);
    if (live) {
      err.writeln('run $runId is still executing (pid $recorded).');
      return 2;
    }
    const executable = {RunStatus.queued, RunStatus.interrupted, RunStatus.running, RunStatus.waitingHuman};
    if (!executable.contains(state.status)) {
      err.writeln('run $runId has status ${state.status.jsonName} - server mode executes queued or interrupted runs.');
      return 2;
    }
    final allowlist = CommandAllowlist.fromBundle(bundle);
    final accepted = origin['acceptCommands'] == true || probe.readEvents().any((e) => e.type == 'commands_accepted');
    if (allowlist.needsConsent && !accepted) {
      err.writeln('run $runId needs command consent that was never given.');
      return 2;
    }
    if (accepted) allowlist.accept();
    final built = buildEngine(bundle: bundle, home: home, allowlist: allowlist);
    final folder = await openRun(home, runId, engine: built.engine);
    if (state.status != RunStatus.queued) {
      final resumeAt = resumeIndexOf(state);
      state.currentStepIndex = resumeAt;
      state.stepResults.removeWhere((r) => r.index >= resumeAt);
      state.status = RunStatus.interrupted;
      folder.writeState(state);
    }
    out.writeln('server mode: executing $runId (pid $pid)');
    final status = await built.engine.execute(folder);
    out.writeln('finished: ${status.jsonName} - report: ${folder.reportPath}');
    return status == RunStatus.succeeded ? 0 : 1;
  }
}

/// `gantry status [id]`.
class StatusCommand extends GantryCommand {
  /// Creates the command.
  StatusCommand(super.cli);

  @override
  String get name => 'status';

  @override
  String get description =>
      'List runs (or one run) with status (incl. needs_changes and the class of a waiting escalation); '
      'dead running runs become interrupted.';

  @override
  Future<int> run() async {
    final home = resolveHome();
    final runsDir = Directory(RunFolder.runsDirOf(home));
    if (!runsDir.existsSync()) {
      out.writeln('no runs below ${runsDir.path}');
      return 0;
    }
    final rest = argResults!.rest;
    final ids = rest.isNotEmpty
        ? [rest.first]
        : (runsDir.listSync().whereType<Directory>().map((d) => d.uri.pathSegments.where((s) => s.isNotEmpty).last).toList()
            ..sort());
    for (final id in ids) {
      final stateFile = File('${runsDir.path}/$id/state.json');
      if (!stateFile.existsSync()) {
        out.writeln('$id  (no state.json)');
        continue;
      }
      RunState state;
      try {
        state = RunState.fromJson(jsonDecode(stateFile.readAsStringSync()) as Map<String, dynamic>);
      } catch (error) {
        out.writeln('$id  (unreadable state.json: $error)');
        continue;
      }
      final live = state.status == RunStatus.running || state.status == RunStatus.waitingHuman;
      final pid = state.pid;
      if (live && (pid == null || !isPidAlive(pid))) {
        state.status = RunStatus.interrupted;
        state.updatedAt = DateTime.now().toUtc();
        (await openRun(home, id)).writeState(state);
      }
      final waiting = state.waitingEscalationId;
      final escalationClass = waiting == null ? null : _escalationClassOf('${runsDir.path}/$id', waiting);
      out.writeln(formatStatusLine(id, state, escalationClass: escalationClass));
      if (rest.isNotEmpty) {
        for (final r in state.stepResults) {
          out.writeln('  ${r.index + 1}. ${r.type.padRight(11)} ${r.status.padRight(9)} ${r.note}');
        }
      }
    }
    return 0;
  }
}

/// `gantry logs <id> [--follow]`.
class LogsCommand extends GantryCommand {
  /// Creates the command.
  LogsCommand(super.cli) {
    argParser.addFlag('follow', abbr: 'f', negatable: false, help: 'Keep printing until the run ends.');
  }

  @override
  String get name => 'logs';

  @override
  String get description => 'Print run.log of a run.';

  @override
  Future<int> run() async {
    final home = resolveHome();
    final folder = await openRun(home, positional(0, 'run id'));
    final follow = argResults!['follow'] as bool;
    if (!follow) {
      final file = File(folder.logPath);
      if (file.existsSync()) out.write(file.readAsStringSync());
      return 0;
    }
    final tailer = LogTailer(folder.logPath, out)..start();
    while (true) {
      await Future<void>.delayed(const Duration(seconds: 1));
      final state = folder.readState();
      final live = state != null && (state.status == RunStatus.running || state.status == RunStatus.waitingHuman || state.status == RunStatus.queued);
      final pid = state?.pid;
      if (!live || (state.status != RunStatus.queued && (pid == null || !isPidAlive(pid)))) break;
    }
    await tailer.stop();
    return 0;
  }
}

/// `gantry cancel <id>`.
class CancelCommand extends GantryCommand {
  /// Creates the command.
  CancelCommand(super.cli);

  @override
  String get name => 'cancel';

  @override
  String get description => 'Request cancellation of a run (writes cancel.request).';

  @override
  Future<int> run() async {
    final folder = await openRun(resolveHome(), positional(0, 'run id'));
    folder.requestCancel('cancel requested via gantry cancel');
    out.writeln('cancel requested: ${folder.cancelRequestPath}');
    return 0;
  }
}

/// `gantry resume <id>`.
class ResumeCommand extends GantryCommand {
  /// Creates the command.
  ResumeCommand(super.cli) {
    argParser.addFlag('accept-commands', negatable: false, help: 'Consent to non-stack commands.');
  }

  @override
  String get name => 'resume';

  @override
  String get description => 'Resume a failed, cancelled or interrupted run at its first unfinished step.';

  @override
  Future<int> run() async {
    final runId = positional(0, 'run id');
    final home = resolveHome();
    final probe = await openRun(home, runId);
    final origin = probe.readJson('origin.json');
    if (origin is! Map || origin['runFile'] is! String) {
      err.writeln('origin.json missing in ${probe.path} - cannot locate the run file to resume.');
      return 2;
    }
    final rawMachine = origin['machineFile'];
    final bundle = await ConfigBundle.load(
      configRoot: '${origin['configRoot'] ?? configRoot}',
      runFile: '${origin['runFile']}',
      machineFile: machineFile ?? (rawMachine is String ? rawMachine : null),
    );
    final state = probe.readState();
    if (state == null) {
      err.writeln('no state.json in ${probe.path}');
      return 2;
    }
    if (state.status == RunStatus.succeeded) {
      out.writeln('run $runId already succeeded - nothing to resume.');
      return 0;
    }
    final pid = state.pid;
    if ((state.status == RunStatus.running || state.status == RunStatus.waitingHuman) && pid != null && isPidAlive(pid)) {
      err.writeln('run $runId is still executing (pid $pid).');
      return 2;
    }

    final allowlist = CommandAllowlist.fromBundle(bundle);
    final accepted =
        (argResults!['accept-commands'] as bool) || probe.readEvents().any((e) => e.type == 'commands_accepted');
    if (allowlist.needsConsent && !accepted) {
      err.writeln('This run needs --accept-commands (no earlier consent recorded).');
      return 2;
    }
    if (accepted) allowlist.accept();

    final built = buildEngine(bundle: bundle, home: home, allowlist: allowlist, listenSigint: true);
    final folder = await openRun(home, runId, engine: built.engine);
    final cancelFile = File(folder.cancelRequestPath);
    if (cancelFile.existsSync()) cancelFile.deleteSync();

    final resumeAt = resumeIndexOf(state);
    state.currentStepIndex = resumeAt;
    state.stepResults.removeWhere((r) => r.index >= resumeAt);
    state.status = RunStatus.interrupted;
    folder.writeState(state);

    out.writeln('resuming $runId at step ${resumeAt + 1}');
    final tailer = LogTailer(folder.logPath, out, fromEnd: true)..start();
    final status = await built.engine.execute(folder);
    await tailer.stop();
    out.writeln('finished: ${status.jsonName} - report: ${folder.reportPath}');
    return status == RunStatus.succeeded ? 0 : 1;
  }
}

/// `gantry answer <escalationId> <option or free text...>`.
class AnswerCommand extends GantryCommand {
  /// Creates the command.
  AnswerCommand(super.cli) {
    argParser
      ..addOption('option', help: 'The chosen option id.')
      ..addOption(
        'text',
        help: 'Free text answer or note; for reroute on a call_failure the new route as <providerId>:<model>.',
      );
  }

  @override
  String get name => 'answer';

  @override
  String get description =>
      'Answer an escalation (writes answers/<id>.json). call_failure: retry | abort | '
      'reroute with --text "<providerId>:<model>"; review_red: fix | accept | stop.';

  @override
  Future<int> run() async {
    final id = positional(0, 'escalation id');
    final home = resolveHome();
    final path = EscalationStore.locate(home, id);
    if (path == null) {
      err.writeln('no run folder found for escalation $id below ${RunFolder.runsDirOf(home)}');
      return 2;
    }
    final runId = EscalationStore.runIdOf(id)!;
    final folder = await openRun(home, runId);
    final store = EscalationStore(folder);
    final escalation = store.read(id);
    if (escalation == null) {
      err.writeln('escalation $id not found in ${folder.escalationsDir}');
      return 2;
    }
    final words = argResults!.rest.skip(1).toList();
    var optionId = argResults!['option'] as String?;
    var text = (argResults!['text'] as String?) ?? '';
    if (optionId == null && words.length == 1 && escalation.options.any((o) => o.id == words.single)) {
      optionId = words.single;
    } else if (words.isNotEmpty) {
      text = [if (text.isNotEmpty) text, words.join(' ')].join(' ');
    }
    if (optionId != null && escalation.options.isNotEmpty && !escalation.options.any((o) => o.id == optionId)) {
      err.writeln('unknown option "$optionId" (options: ${escalation.options.map((o) => o.id).join(', ')})');
      return 2;
    }
    if (optionId == null && text.trim().isEmpty) usageException('give an option id or free text');
    store.writeAnswer(EscalationAnswer(escalationId: id, optionId: optionId, text: text, at: DateTime.now().toUtc()));
    out.writeln('answered $id${optionId == null ? '' : ' with $optionId'}');
    return 0;
  }
}

/// `gantry submit <run.yaml> --server <url>`: posts the run file path
/// (relative to the config root) to the Gantry server. URL from --server or
/// GANTRY_SERVER_URL, token from GANTRY_SERVER_TOKEN.
class SubmitCommand extends GantryCommand {
  /// Creates the command.
  SubmitCommand(super.cli) {
    argParser
      ..addOption('server', help: 'Server base URL (env GANTRY_SERVER_URL).')
      ..addFlag('accept-commands', negatable: false, help: 'Consent to non-stack commands.');
  }

  @override
  String get name => 'submit';

  @override
  String get description => 'Submit a run to the Gantry server.';

  @override
  Future<int> run() async {
    final runFile = _absolute(positional(0, 'run file'));
    var root = configRoot;
    while (root.length > 1 && root.endsWith('/')) {
      root = root.substring(0, root.length - 1);
    }
    if (!runFile.startsWith('$root/')) {
      err.writeln('$runFile is not inside the config root $root (set --config-root or GANTRY_CONFIG_ROOT).');
      return 2;
    }
    final rel = runFile.substring(root.length + 1);
    final server = (argResults!['server'] as String?)?.trim() ?? _env('GANTRY_SERVER_URL');
    if (server == null || server.isEmpty) usageException('give --server <url> or set GANTRY_SERVER_URL');
    final token = _env('GANTRY_SERVER_TOKEN');
    if (token == null) {
      err.writeln('GANTRY_SERVER_TOKEN is not set.');
      return 2;
    }
    var base = server;
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    try {
      final res = await http.post(
        Uri.parse('$base/runs'),
        headers: {'authorization': 'Bearer $token', 'content-type': 'application/json'},
        body: jsonEncode({'runFile': rel, 'acceptCommands': argResults!['accept-commands'] as bool}),
      );
      if (res.statusCode == 202) {
        final decoded = jsonDecode(res.body);
        final runId = decoded is Map ? decoded['runId'] : null;
        out.writeln('queued $runId on $base (UI: $base/ui/runs/$runId)');
        return 0;
      }
      err.writeln('server answered ${res.statusCode}: ${res.body}');
      return 1;
    } catch (error) {
      err.writeln('submit to $base failed: $error');
      return 1;
    }
  }
}
