import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:http/http.dart' as http;
import 'package:ohlhof_software_ai_core/providers.dart' show StructuredProvider;
import 'package:ohlhof_software_ai_core/workspace.dart' show ShellRunner;

import '../config/config_bundle.dart';
import '../config/machine_config.dart';
import '../config/run_config.dart';
import '../config/validation.dart';
import '../config/yaml_loader.dart';
import '../engine/ai_wiring.dart' show RunStageResolver;
import '../engine/artifact_keys.dart' show kRejectedCitationsKey, kReviewKey, kReviewNeedsChangesKey;
import '../engine/escalation.dart';
import '../engine/merge_hook.dart';
import '../engine/run_engine.dart';
import '../engine/run_state.dart';
import '../engine/step_context.dart';
import '../engine/step_factory.dart';
import '../events/run_event.dart' show RunEventType;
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
import '../steps/review/review_step.dart' show ReviewStep;
import '../steps/step_registry.dart';
import 'doctor.dart';
import 'serve_command.dart';

/// The Gantry CLI version.
const String kGantryVersion = '0.1.0';

/// Runs the `gantry` CLI with [args] and returns the exit code; [providers] replaces the machine providers of
/// commands that make AI calls (tests).
Future<int> runCli(
  List<String> args, {
  IOSink? out,
  IOSink? err,
  Map<String, StructuredProvider>? providers,
}) async {
  final o = out ?? stdout;
  final e = err ?? stderr;
  final runner = GantryCommandRunner(out: o, err: e, providers: providers);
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
/// additively (more steps, hooks, notifier). The default step factory (the
/// const StepRegistry) is created here, in the shell. Without [notifier] the
/// SMTP notifier is used when the machine mail host env is set, else NoOp.
BuiltEngine buildEngine({
  required ConfigBundle bundle,
  required String home,
  CommandAllowlist? allowlist,
  ShellRunner shell = const ShellRunner(),
  Map<String, String>? environment,
  Map<String, StructuredProvider>? providers,
  StepFactory registry = const StepRegistry(),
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

/// The file-name label of a review-only route: `providerId:model` with the colon replaced by `_`, then made safe.
String reviewOnlyLabel(String routeLabel) => RunFolder.safeName(routeLabel.replaceAll(':', '_'));

/// The outcome of one review-only pass (`gantry review`).
class ReviewOnlyResult {
  /// Creates the record.
  const ReviewOnlyResult({
    required this.mdPath,
    required this.jsonPath,
    required this.passed,
    required this.costUsd,
    required this.calls,
    required this.commits,
  });

  /// The written `review-label.md` file.
  final String mdPath;

  /// The written `review-label.json` file.
  final String jsonPath;

  /// True when the re-review passed.
  final bool passed;

  /// Cost of the review-only calls in USD.
  final double costUsd;

  /// Number of AI calls of the review-only pass.
  final int calls;

  /// Project to the commit that was reviewed.
  final Map<String, String> commits;
}

Map<String, String> _strings(Object? raw) =>
    raw is Map ? {for (final e in raw.entries) '${e.key}': '${e.value}'} : <String, String>{};

int _intOf(Object? v) => v is num ? v.toInt() : 0;

Map<String, String> _storedPreFixCommits(RunFolder run, Map<String, Object?> original) {
  final direct = _strings(original[ReviewStep.preFixCommitsKey]);
  if (direct.isNotEmpty) return direct;
  final record = original[kReviewKey];
  if (record is Map) {
    final fromRecord = _strings(record['preFixCommits']);
    if (fromRecord.isNotEmpty) return fromRecord;
  }
  final reviewJson = run.readJson('review.json');
  if (reviewJson is Map) return _strings(reviewJson['preFixCommits']);
  return <String, String>{};
}

/// The run file a review-only pass of [run] loads: the frozen `run.yaml` copy of the run folder; when it names a
/// plan, a temporary JSON copy whose `plan` points at the frozen plan copy (the caller deletes `tmp`).
({String path, Directory? tmp}) _frozenRunFile(RunFolder run) {
  final frozen = '${run.path}/run.yaml';
  if (!File(frozen).existsSync()) {
    throw StateError('no frozen run.yaml in ${run.path} - cannot re-review run ${run.runId}');
  }
  final map = loadConfigMap(frozen, <ValidationIssue>[]);
  if (map == null || map['plan'] == null) return (path: frozen, tmp: null);
  final plan = [
    for (final name in const ['plan.json', 'plan.yaml'])
      if (File('${run.path}/$name').existsSync()) '${run.path}/$name',
  ].firstOrNull;
  if (plan == null) {
    throw StateError('run ${run.runId} names a plan but its run folder has no frozen plan copy');
  }
  final tmp = Directory.systemTemp.createTempSync('gantry-review-run-');
  final path = '${tmp.path}/run.json';
  File(path).writeAsStringSync(jsonEncode({...map, 'plan': plan}));
  return (path: path, tmp: tmp);
}

/// Re-runs the review mapper and reducer of the finished run [run] on [route] against its run branch HEAD (or,
/// with [beforeFix], the commits before the first review fix WP) in temporary detached worktrees. All AI calls
/// land in a scratch run below the run folder; the run itself only gains `review-label[-before-fix].md/.json`.
/// Refusals and failures throw a StateError.
Future<ReviewOnlyResult> runReviewOnly({
  required ConfigBundle bundle,
  required RunFolder run,
  required GitClient git,
  required String home,
  required RouteSpec route,
  bool beforeFix = false,
  Map<String, StructuredProvider>? providers,
  Map<String, String>? environment,
}) async {
  final runId = run.runId;
  final state = run.readState();
  if (state == null || !state.status.isTerminal) {
    throw StateError(
      'run $runId is not finished (status ${state?.status.jsonName ?? 'unknown'}); review-only needs a finished run',
    );
  }
  final reviewSpec = bundle.run.stepsOf<ReviewSpec>().firstOrNull;
  if (reviewSpec == null) throw StateError('run $runId has no review step - nothing to re-review');
  if (!bundle.machine.providers.containsKey(route.providerId)) {
    throw StateError(
      'unknown provider "${route.providerId}" in --route (machine providers: ${bundle.machine.providers.keys.join(', ')})',
    );
  }

  final original = run.readArtifacts();
  final bases = _strings(original['baseCommits']);
  if (bases.isEmpty) {
    final env = run.readJson('env.json');
    final projects = env is Map ? env['projects'] : null;
    if (projects is Map) {
      for (final e in projects.entries) {
        final v = e.value;
        if (v is Map && v['baseCommit'] != null) bases['${e.key}'] = '${v['baseCommit']}';
      }
    }
  }
  final preFix = _storedPreFixCommits(run, original);
  final cache = RepoCache(home: home, git: git);
  final repoDirs = <String, String>{};
  final commits = <String, String>{};
  var anyPreFix = false;
  for (final spec in bundle.workspace.projects) {
    final p = spec.name;
    final base = bases[p];
    if (base == null) continue;
    final repoDir = cache.dirFor(p);
    if (!Directory(repoDir).existsSync()) continue;
    final head = await WorkspaceSandbox.runBranchHead(git, repoDir, runId);
    String? commit = head;
    if (beforeFix) {
      final found = preFix[p] ?? await WorkspaceSandbox.preFixCommitFromHistory(git, repoDir, runId, base);
      if (found != null) {
        anyPreFix = true;
        commit = found;
      }
    }
    if (commit == null) continue;
    repoDirs[p] = repoDir;
    commits[p] = commit;
  }
  if (beforeFix && !anyPreFix) {
    throw StateError(
      'run $runId has no pre-fix record and no review fix commit (WP 2xx); nothing to review before the fix',
    );
  }
  final reviewed = [
    for (final e in commits.entries)
      if (e.value != bases[e.key]) e.key,
  ];
  if (reviewed.isEmpty) {
    throw StateError('run $runId has no committed change against its base commits - nothing to review');
  }

  final label = reviewOnlyLabel(route.label);
  final baseName = 'review-$label${beforeFix ? '-before-fix' : ''}';
  final tmp = Directory.systemTemp.createTempSync('gantry-review-');
  final created = <String>[];
  try {
    for (final p in commits.keys) {
      await WorkspaceSandbox.addDetachedWorktree(git, repoDirs[p]!, '${tmp.path}/$p', commits[p]!);
      created.add(p);
    }

    final scratchHome = Directory('${run.path}/$baseName');
    if (scratchHome.existsSync()) scratchHome.deleteSync(recursive: true);
    scratchHome.createSync(recursive: true);

    final seed = Map<String, Object?>.of(original)
      ..remove(kReviewKey)
      ..remove(kReviewNeedsChangesKey)
      ..remove(kRejectedCitationsKey)
      ..['touchedProjects'] = reviewed;
    final step = _ReviewOnlyStep(
      spec: reviewSpec,
      seed: seed,
      decisions: state.decisions,
      route: route,
      rootOf: (p) => '${tmp.path}/$p',
      diffOf: (p) => WorkspaceSandbox.commitDiff(
        git,
        repoDirs[p]!,
        bases[p]!,
        commits[p]!,
        maxChars: ReviewStep.diffCapChars,
      ),
    );
    final engine = RunEngine(
      bundle: bundle,
      registry: _ReviewOnlyRegistry(reviewSpec, step),
      services: ServiceRegistry(),
      hooks: const [],
      notifier: const NoOpRunNotifier(),
      providers: providers,
      env: environment,
    );
    final scratch = await engine.prepare(scratchHome.path);
    final status = await engine.execute(scratch);

    final reviewJson = scratch.readJson('review.json');
    if (reviewJson is! Map) {
      throw StateError(
        'review-only of $runId produced no review.json (scratch run ${status.jsonName}) - see ${scratch.logPath}',
      );
    }
    final mdFile = File('${scratch.path}/review.md');
    var scratchMd = mdFile.existsSync() ? mdFile.readAsStringSync() : '';
    final costUsd = scratch.readState()?.spentUsd ?? 0;
    var calls = 0;
    var inputTokens = 0;
    var outputTokens = 0;
    for (final e in scratch.readEvents()) {
      if (e.type != RunEventType.callFinished) continue;
      calls++;
      inputTokens += _intOf(e.data['inputTokens']);
      outputTokens += _intOf(e.data['outputTokens']) + _intOf(e.data['thoughtsTokens']);
    }
    final passed = reviewJson['passed'] == true;

    if (!scratchMd.contains('## Decision coverage')) {
      final rows = reviewJson['coverage'];
      final sb = StringBuffer()
        ..writeln()
        ..writeln('## Decision coverage')
        ..writeln()
        ..writeln('| decision | status | evidence | note |')
        ..writeln('|---|---|---|---|');
      if (rows is List) {
        for (final r in rows) {
          if (r is! Map) continue;
          final evidence = r['evidence'] is List ? (r['evidence'] as List).join(', ') : '';
          sb.writeln('| ${r['decisionId']} | ${r['status']} | $evidence | ${r['note'] ?? ''} |');
        }
      }
      scratchMd = '$scratchMd${sb.toString()}';
    }

    final jsonName = '$baseName.json';
    final mdName = '$baseName.md';
    run.writeJson(jsonName, {
      'runId': runId,
      'route': route.label,
      'label': label,
      'beforeFix': beforeFix,
      'reviewedState': beforeFix ? 'before the first review fix WP' : 'run branch HEAD',
      'commits': commits,
      'baseCommits': {
        for (final p in commits.keys)
          if (bases[p] != null) p: bases[p],
      },
      'reviewedProjects': reviewed,
      'passed': passed,
      'review': reviewJson,
      'cost': {'usd': costUsd, 'calls': calls, 'inputTokens': inputTokens, 'outputTokens': outputTokens},
      'scratchFolder': scratch.path,
      'scratchStatus': status.jsonName,
      'note':
          'review-only: no fix round ran and the run is unchanged; the gate results are the run\'s recorded final gates',
    });
    final header = StringBuffer()
      ..writeln('# Review-only — $runId')
      ..writeln()
      ..writeln('- Route: ${route.label}')
      ..writeln('- Reviewed state: ${beforeFix ? 'before the first review fix WP' : 'run branch HEAD'}');
    for (final e in commits.entries) {
      header.writeln('- Commit ${e.key}: ${e.value} (base ${bases[e.key] ?? '?'})');
    }
    header
      ..writeln('- Result: ${passed ? 'PASSED' : 'NOT PASSED'}')
      ..writeln('- Cost: ${formatUsd(costUsd, digits: 4)} in $calls call(s)')
      ..writeln('- No fix round, run unchanged (state, artifacts, review.md and the run branch are untouched)')
      ..writeln('- Gate results: the run\'s recorded final gates')
      ..writeln('- Scratch run: ${scratch.path}')
      ..writeln()
      ..writeln('---')
      ..writeln();
    run.writeText(mdName, '${header.toString()}$scratchMd');
    return ReviewOnlyResult(
      mdPath: '${run.path}/$mdName',
      jsonPath: '${run.path}/$jsonName',
      passed: passed,
      costUsd: costUsd,
      calls: calls,
      commits: Map.unmodifiable(commits),
    );
  } finally {
    for (final p in created) {
      await WorkspaceSandbox.removeDetachedWorktree(git, repoDirs[p]!, '${tmp.path}/$p');
    }
    try {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    } catch (_) {
      // Temp leftovers are harmless.
    }
  }
}

class _ReviewOnlyRegistry extends StepRegistry {
  _ReviewOnlyRegistry(this.reviewSpec, this.reviewStep);

  final ReviewSpec reviewSpec;

  final RunStep reviewStep;

  @override
  RunStep create(StepSpec spec) =>
      spec is ReviewSpec && spec.index == reviewSpec.index ? reviewStep : _SkippedStep(spec.type);
}

class _SkippedStep implements RunStep {
  const _SkippedStep(this.type);

  @override
  final String type;

  @override
  Future<StepOutcome> run(StepContext ctx) async => const StepOutcome.skipped('review-only');
}

class _ReviewOnlyStep implements RunStep {
  _ReviewOnlyStep({
    required this.spec,
    required this.seed,
    required this.decisions,
    required this.route,
    required this.rootOf,
    required this.diffOf,
  });

  final ReviewSpec spec;
  final Map<String, Object?> seed;
  final List<RunDecision> decisions;
  final RouteSpec route;
  final String Function(String project) rootOf;
  final Future<String> Function(String project) diffOf;

  @override
  String get type => 'review';

  @override
  Future<StepOutcome> run(StepContext ctx) async {
    ctx.blackboard.addAll(seed);
    final known = {for (final d in ctx.state.decisions) d.id};
    for (final d in decisions) {
      if (known.add(d.id)) ctx.state.decisions.add(d);
    }
    ctx.state.routeOverrides['review'] = route.label;
    ctx.folder.writeRoutingOverrides({...ctx.folder.readRoutingOverrides(), 'review': route.label});
    ctx.persistState();
    ctx.folder.writeArtifacts(ctx.blackboard);
    return ReviewStep(spec, reviewOnly: true, projectRootOf: rootOf, diffOf: diffOf).run(ctx);
  }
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
  /// Creates the runner; [providers] replaces the machine providers of AI commands (tests).
  GantryCommandRunner({required this.out, required this.err, this.providers})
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
    addCommand(ReviewCommand(this));
    addCommand(ServeCommand(this));
  }

  /// Standard output.
  final IOSink out;

  /// Error output.
  final IOSink err;

  /// Injected AI providers by machine provider id (null builds them from the machine and the environment).
  final Map<String, StructuredProvider>? providers;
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

/// `gantry doctor [--workspace w] [--gates] [--units]`.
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
      )
      ..addFlag(
        'units',
        negatable: false,
        help: 'List review units per project: files, estimated tokens, budget, rest files, overlaps.',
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
      units: argResults!['units'] as bool,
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

/// `gantry review <runId> --route <providerId:model> [--before-fix]`: re-reviews a finished run on another route,
/// with the run spec of the frozen `run.yaml` copy in the run folder.
class ReviewCommand extends GantryCommand {
  /// Creates the command.
  ReviewCommand(super.cli) {
    argParser
      ..addOption('route', help: 'providerId:model')
      ..addFlag(
        'before-fix',
        negatable: false,
        help: 'Review each project at its last commit before the first review fix WP.',
      );
  }

  @override
  String get name => 'review';

  @override
  String get description => 'Re-reviews a finished run on another route (no fix round, run unchanged).';

  @override
  Future<int> run() async {
    final home = resolveHome();
    final runId = positional(0, 'runId');
    final raw = argResults!['route'] as String?;
    if (raw == null || raw.trim().isEmpty) usageException('give --route <providerId:model>');
    final route = RunStageResolver.parseRoute('review', raw);
    if (route == null) usageException('--route must be providerId:model, got "$raw"');
    final beforeFix = argResults!['before-fix'] as bool;
    try {
      final run = await openRun(home, runId);
      final origin = run.readJson('origin.json');
      final originMap = origin is Map ? origin : const <String, Object?>{};
      final rawMachine = originMap['machineFile'];
      final frozen = _frozenRunFile(run);
      try {
        final bundle = await ConfigBundle.load(
          configRoot: '${originMap['configRoot'] ?? configRoot}',
          runFile: frozen.path,
          machineFile: machineFile ?? (rawMachine is String ? rawMachine : null),
        );
        final env = Platform.environment;
        const shell = ShellRunner();
        final toolchains = ToolchainResolver(bundle.machine, shell: shell, parentEnvironment: env);
        final git = GitClient(shell, toolchains.buildEnvironment());
        final result = await runReviewOnly(
          bundle: bundle,
          run: run,
          git: git,
          home: home,
          route: route,
          beforeFix: beforeFix,
          providers: cli.providers,
          environment: env,
        );
        out
          ..writeln('review-only of $runId on ${route.label}${beforeFix ? ' (before fix)' : ''}: '
              '${result.passed ? 'PASSED' : 'NOT PASSED'}')
          ..writeln('cost: ${formatUsd(result.costUsd, digits: 4)} in ${result.calls} call(s)')
          ..writeln('markdown: ${result.mdPath}')
          ..writeln('json: ${result.jsonPath}');
        return 0;
      } finally {
        final tmp = frozen.tmp;
        try {
          if (tmp != null && tmp.existsSync()) tmp.deleteSync(recursive: true);
        } catch (_) {
          // Temp leftovers are harmless.
        }
      }
    } on UsageException {
      rethrow;
    } on ConfigException catch (error) {
      for (final issue in error.issues) {
        err.writeln(issue.toLabeledString());
      }
      return 1;
    } catch (error) {
      err.writeln('review-only failed: $error');
      return 1;
    }
  }
}
