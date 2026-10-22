import 'dart:io';

import '../context/surface_map.dart' show normalizeRelPath;
import '../engine/cancel_token.dart';
import '../engine/escalation.dart';
import '../engine/step_context.dart';
import '../events/run_event.dart';
import '../runners/runner.dart';
import '../sandbox/toolchain_resolver.dart';
import '../sandbox/workspace_sandbox.dart';
import 'diagnostics.dart';

/// Chars of gate output kept in a report.
const int kGateTailChars = 8000;

/// Signature code of a capped output whose failures could not be verified.
const String kOutputCappedCode = 'output_capped';

/// The classified result of one gate evaluation.
enum GateStatus {
  /// No new signatures against the baseline.
  green,

  /// New signatures that survived one identical re-run (code problem).
  red,

  /// The environment failed; the output is never sent to a model.
  env,

  /// New signatures disappeared on one identical re-run.
  flaky,
}

/// [raw] reduced to a file-name-safe token.
String gateFileSafe(String raw) {
  final s = raw.replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '-');
  return s.isEmpty ? '-' : s;
}

/// One raw gate command execution and its parse.
class GateExecution {
  /// Creates an execution record.
  const GateExecution({
    required this.command,
    required this.workingDirectory,
    required this.runner,
    required this.result,
    required this.parsed,
    this.envReason,
    this.cappedWithoutSummary = false,
  });

  /// The resolved command ('' when it could not be resolved).
  final String command;

  /// Where it ran.
  final String workingDirectory;

  /// Runner id.
  final String runner;

  /// The runner result.
  final RunnerResult result;

  /// The parsed output.
  final ParsedGateOutput parsed;

  /// Why this is an environment failure (null otherwise).
  final String? envReason;

  /// True when the output was capped, the exit was non-zero and no failing-tests summary (dart block or vitest summary) was parsed.
  final bool cappedWithoutSummary;

  /// The parsed signatures.
  List<Signature> get signatures => parsed.signatures;

  /// True when the command passed and the environment was fine.
  bool get passed => envReason == null && result.passed;
}

/// The gate result on the unchanged base commit of a project.
class GateBaseline {
  /// Creates a baseline.
  const GateBaseline({
    required this.project,
    required this.level,
    required this.status,
    this.command = '',
    this.signatures = const [],
    this.exitCode = 0,
    this.file = '',
    this.envReason,
    this.skipped = false,
  });

  /// A baseline that was not run (new-test-only gates: every failure is new).
  factory GateBaseline.skipped(String project, String level) =>
      GateBaseline(project: project, level: level, status: 'skipped', skipped: true);

  /// Parses a stored baseline.
  factory GateBaseline.fromJson(Map<String, dynamic> json) {
    final raw = json['signatures'];
    final exit = json['exitCode'];
    return GateBaseline(
      project: '${json['project'] ?? ''}',
      level: '${json['level'] ?? ''}',
      status: '${json['status'] ?? 'green'}',
      command: '${json['command'] ?? ''}',
      signatures: [
        if (raw is List)
          for (final s in raw)
            if (s is Map) Signature.fromJson(Map<String, dynamic>.from(s)),
      ],
      exitCode: exit is num ? exit.toInt() : 0,
      file: '${json['file'] ?? ''}',
      envReason: json['envReason'] == null ? null : '${json['envReason']}',
      skipped: json['skipped'] == true,
    );
  }

  /// Project.
  final String project;

  /// Gate level.
  final String level;

  /// green | red | env | skipped.
  final String status;

  /// The command that ran.
  final String command;

  /// Signatures on the base commit.
  final List<Signature> signatures;

  /// Exit code on the base commit.
  final int exitCode;

  /// The baseline file in the run folder.
  final String file;

  /// Environment failure reason of the baseline run.
  final String? envReason;

  /// True when no baseline was run.
  final bool skipped;

  /// True for a red or env baseline (reported, never sent to fix loops).
  bool get isRed => status == 'red' || status == 'env';

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'project': project,
    'level': level,
    'status': status,
    'command': command,
    'exitCode': exitCode,
    'file': file,
    'envReason': envReason,
    'skipped': skipped,
    'signatures': [for (final s in signatures) s.toJson()],
  };
}

/// The result of one gate evaluation (baseline vs. now).
class GateReport {
  /// Creates a report.
  const GateReport({
    required this.project,
    required this.level,
    this.label = '',
    required this.status,
    this.command = '',
    this.runner = 'local',
    this.newSignatures = const [],
    this.flakySignatures = const [],
    this.signatureCount = 0,
    this.baselineCount = 0,
    this.persistingCount = 0,
    this.baselineStatus = 'green',
    this.exitCode = 0,
    this.tail = '',
    this.file = '',
    this.envReason,
    this.aborted = false,
    this.rerun = false,
    this.outputCapped = false,
  });

  /// Project.
  final String project;

  /// Gate level.
  final String level;

  /// Why the gate ran (touched, blast radius, extra, acceptance ...).
  final String label;

  /// Classification.
  final GateStatus status;

  /// The command that ran.
  final String command;

  /// Runner id.
  final String runner;

  /// Signatures that are new against the baseline (the code problems).
  final List<Signature> newSignatures;

  /// New signatures that disappeared on the re-run.
  final List<Signature> flakySignatures;

  /// All signatures of the run.
  final int signatureCount;

  /// Signatures of the baseline.
  final int baselineCount;

  /// Signatures present in the baseline and now.
  final int persistingCount;

  /// Status of the baseline (green | red | env | skipped).
  final String baselineStatus;

  /// Exit code of the run.
  final int exitCode;

  /// Output tail (8k chars).
  final String tail;

  /// The report file in the run folder.
  final String file;

  /// Environment failure reason.
  final String? envReason;

  /// True when a human chose abort on the env escalation.
  final bool aborted;

  /// True when the gate was re-run to detect flakiness.
  final bool rerun;

  /// True when the full output exceeded the capture cap (its middle was cut).
  final bool outputCapped;

  /// True for red reports.
  bool get isRed => status == GateStatus.red;

  /// False for env reports: their output must never reach a model.
  bool get modelSafe => status != GateStatus.env;

  /// The text a fix loop may send to a model ('' for env reports).
  String forModel() {
    if (!modelSafe) return '';
    final sb = StringBuffer()
      ..writeln(
        'Gate $level on $project: ${status.name} (${newSignatures.length} new, '
        '$persistingCount persisting from the baseline)',
      );
    for (final s in newSignatures) {
      sb.writeln('- ${s.file} [${s.code}] ${s.message}');
    }
    if (status == GateStatus.red && tail.trim().isNotEmpty) {
      sb
        ..writeln('Output tail:')
        ..writeln(tail);
    }
    return sb.toString();
  }

  /// JSON representation (`gates/<seq>_<project>_<level>.json`).
  Map<String, Object?> toJson({bool includeTail = true}) => {
    'project': project,
    'level': level,
    'label': label,
    'status': status.name,
    'command': command,
    'runner': runner,
    'newSignatures': [for (final s in newSignatures) s.toJson()],
    'flakySignatures': [for (final s in flakySignatures) s.toJson()],
    'signatureCount': signatureCount,
    'baselineCount': baselineCount,
    'persistingCount': persistingCount,
    'baselineStatus': baselineStatus,
    'exitCode': exitCode,
    'envReason': envReason,
    'aborted': aborted,
    'rerun': rerun,
    'outputCapped': outputCapped,
    'file': file,
    if (includeTail) 'tail': tail,
  };
}

/// Runs stack gates baseline-aware: the first evaluation of (project, level)
/// also runs the gate once on the clean base commit, new signatures are
/// current minus baseline, a red result is re-run once to detect flakiness
/// and environment failures are escalated, never sent to a model. Parsers
/// always read the full runner output; reports store the tail only.
///
/// A service and a RunHook: it attaches to the run context in beforeSteps.
class GateRunner extends RunHook {
  /// Creates a gate runner.
  GateRunner({
    required this.toolchains,
    required this.runners,
    required this.projectRootOf,
    required this.baselineRootOf,
  });

  /// A gate runner over the worktrees of [sandbox].
  factory GateRunner.forSandbox(WorkspaceSandbox sandbox, ToolchainResolver toolchains, RunnerRegistry runners) =>
      GateRunner(
        toolchains: toolchains,
        runners: runners,
        projectRootOf: sandbox.projectRoot,
        baselineRootOf: sandbox.baselineRoot,
      );

  /// Blackboard key of the baseline cache (`project|level` -> baseline json).
  static const String baselinesKey = 'gateBaselines';

  /// Placeholder resolution and the child environment.
  final ToolchainResolver toolchains;

  /// Runner id -> runner.
  final RunnerRegistry runners;

  /// The run worktree of a project.
  final String Function(String project) projectRootOf;

  /// The (lazily created) baseline worktree of a project.
  final Future<String> Function(String project) baselineRootOf;

  StepContext? _ctx;

  @override
  Future<void> beforeSteps(StepContext ctx) async => attach(ctx);

  /// Binds the runner to a run context (and registers it as a service).
  void attach(StepContext ctx) {
    _ctx = ctx;
    if (!ctx.services.has<GateRunner>()) ctx.services.register<GateRunner>(this);
  }

  /// The attached run context.
  StepContext get context => _ctx ?? (throw StateError('gate runner is not attached to a run'));

  /// `gates/baseline_<project>_<level>.json`.
  static String baselineFileFor(String project, String level) =>
      'gates/baseline_${gateFileSafe(project)}_${gateFileSafe(level)}.json';

  /// The signature added when a capped output of a failed run has no failing-tests summary.
  static Signature outputCappedSignature(String project) => Signature(
    tool: 'gate',
    file: project,
    code: kOutputCappedCode,
    message: 'output exceeded the capture cap and carries no Failing tests summary - failures may be hidden',
  );

  static List<String> _rootsOf(String dir) {
    final out = <String>{dir};
    try {
      if (Directory(dir).existsSync()) out.add(Directory(dir).resolveSymbolicLinksSync());
    } catch (_) {
      // Unresolvable roots are only a normalization aid.
    }
    return out.toList();
  }

  static GateExecution _envOnly(String workingDirectory, String reason, {String command = '', String runner = 'none'}) =>
      GateExecution(
        command: command,
        workingDirectory: workingDirectory,
        runner: runner,
        result: RunnerResult(status: RunnerStatus.envFailure, log: reason),
        parsed: const ParsedGateOutput(signatures: <Signature>[], unparsed: false),
        envReason: reason,
      );

  /// Runs the [level] gate of [project] once in [workingDirectory] with
  /// [extraArgs] appended (test file paths) and classifies the environment.
  /// Parsing and env classification read the full output. Throws
  /// [RunCancelled] when the run is cancelled.
  Future<GateExecution> execute(
    String project,
    String level,
    String workingDirectory, {
    List<String> extraArgs = const [],
    String jobTag = 'gate',
  }) async {
    final ctx = context;
    final spec = ctx.bundle.workspace.project(project);
    final stack = spec == null ? null : ctx.bundle.stackFor(spec);
    final template = stack?.gates[level];
    if (spec == null) return _envOnly(workingDirectory, 'unknown project "$project"');
    if (stack == null) return _envOnly(workingDirectory, 'unknown stack "${spec.stack}"');
    if (template == null) return _envOnly(workingDirectory, 'stack ${stack.stack} has no gate level "$level"');

    String command;
    try {
      command = toolchains.resolveCommand(template, projectRoot: workingDirectory).command;
    } on UnknownToolchainException catch (error) {
      return _envOnly(workingDirectory, error.message);
    }
    if (extraArgs.isNotEmpty) command = '$command ${extraArgs.join(' ')}';

    final runnerId = spec.runnerFor(level);
    final job = RunnerJob(
      runId: ctx.folder.runId,
      jobId: '${jobTag}_${ctx.folder.nextSeq}_${gateFileSafe(project)}_${gateFileSafe(level)}',
      project: project,
      repoUrl: spec.repo,
      branch: '${ctx.blackboard['runBranch'] ?? ''}',
      workingDirectory: workingDirectory,
      commands: [command],
      env: toolchains.buildEnvironment(),
      timeout: ctx.bundle.machine.limits.commandTimeout,
    );
    final result = await runners.runnerFor(runnerId).run(job, ctx.cancel);
    if (result.status == RunnerStatus.cancelled || ctx.cancel.isCancelled) {
      throw RunCancelled(ctx.cancel.reason ?? 'cancelled during gate $project/$level');
    }
    final output = result.output;
    final roots = _rootsOf(workingDirectory);
    var parsed = GateOutputParser.parse(output, exitCode: result.exitCode, project: project, roots: roots);
    final cappedWithoutSummary = result.outputCapped &&
        result.exitCode != 0 &&
        GateOutputParser.parseTestSummary(output, project: project, roots: roots).isEmpty &&
        !GateOutputParser.hasVitestSummary(output);
    if (cappedWithoutSummary) {
      parsed = ParsedGateOutput(
        signatures: List.unmodifiable([...parsed.signatures, outputCappedSignature(project)]),
        unparsed: false,
      );
    }
    final envReason = envReasonOf(
      status: result.status,
      exitCode: result.exitCode,
      output: output,
      unparsed: parsed.unparsed,
      envPatterns: stack.envPatterns,
    );
    return GateExecution(
      command: command,
      workingDirectory: workingDirectory,
      runner: runnerId,
      result: result,
      parsed: parsed,
      envReason: envReason,
      cappedWithoutSummary: cappedWithoutSummary,
    );
  }

  Map<String, Object?> _baselineCache(StepContext ctx) {
    final raw = ctx.blackboard[baselinesKey];
    if (raw is Map<String, Object?>) return raw;
    final map = <String, Object?>{
      if (raw is Map)
        for (final e in raw.entries) '${e.key}': e.value,
    };
    ctx.blackboard[baselinesKey] = map;
    return map;
  }

  /// The baseline of (project, level): from the blackboard cache, from the
  /// baseline file, or run once on the baseline worktree. Never re-runs.
  Future<GateBaseline> baseline(String project, String level) async {
    final ctx = context;
    final key = '$project|$level';
    final cache = _baselineCache(ctx);
    final cached = cache[key];
    if (cached is Map) return GateBaseline.fromJson(Map<String, dynamic>.from(cached));

    final file = baselineFileFor(project, level);
    final onDisk = ctx.folder.readJson(file);
    if (onDisk is Map) {
      final restored = GateBaseline.fromJson(Map<String, dynamic>.from(onDisk));
      cache[key] = restored.toJson();
      ctx.folder.writeArtifacts(ctx.blackboard);
      return restored;
    }

    final root = await baselineRootOf(project);
    final run = await execute(project, level, root, jobTag: 'baseline');
    final String status;
    if (run.envReason != null) {
      status = 'env';
    } else if (run.result.passed && run.signatures.isEmpty) {
      status = 'green';
    } else {
      status = 'red';
    }
    final result = GateBaseline(
      project: project,
      level: level,
      status: status,
      command: run.command,
      signatures: run.signatures,
      exitCode: run.result.exitCode,
      file: file,
      envReason: run.envReason,
    );
    ctx.folder.writeJson(file, {
      ...result.toJson(),
      'outputCapped': run.result.outputCapped,
      'tail': tailLog(run.result.log, chars: kGateTailChars),
    });
    ctx.emit(RunEventType.gateBaseline, {
      'message': status == 'green'
          ? 'baseline $project/$level is green'
          : 'baseline $project/$level is $status - reported, never sent to fix loops',
      'project': project,
      'level': level,
      'status': status,
      'signatureCount': run.signatures.length,
      'exitCode': run.result.exitCode,
      'envReason': run.envReason,
      'file': file,
    });
    cache[key] = result.toJson();
    ctx.folder.writeArtifacts(ctx.blackboard);
    return result;
  }

  /// Evaluates the [level] gate of [project] against its baseline and
  /// writes `gates/<seq>_<project>_<level>.json` plus gate_result and
  /// classification events. An env run that escalates writes its report
  /// before the escalation. [onlyTestFiles] appends test paths (no
  /// baseline: every failure counts as new); [extraNewSignatures] (e.g.
  /// import violations) are merged in as new signatures.
  Future<GateReport> evaluate(
    String project,
    String level, {
    String label = '',
    Set<String> onlyTestFiles = const {},
    List<Signature> extraNewSignatures = const [],
  }) async {
    final ctx = context;
    final args = onlyTestFiles.map(normalizeRelPath).where((p) => p.isNotEmpty).toSet().toList()..sort();
    final base = args.isEmpty ? await baseline(project, level) : GateBaseline.skipped(project, level);
    final root = projectRootOf(project);
    final extra = diffSignatures(extraNewSignatures, const <Signature>[]);

    while (true) {
      final run = await execute(project, level, root, extraArgs: args);
      final envReason = run.envReason;
      if (envReason != null) {
        ctx.emit(RunEventType.classification, {
          'message': 'environment failure in $project/$level: $envReason (output is never sent to a model)',
          'project': project,
          'level': level,
          'classification': 'env',
          'reason': envReason,
        });
        final signature = 'env:$project:$level:$envReason';
        final mayEscalate =
            ctx.bundle.run.stopRules.envFailure == 'escalate_once' && ctx.stopRules.shouldEscalateEnv(signature);
        if (mayEscalate) {
          final pending = _write(
            project: project,
            level: level,
            label: label,
            status: GateStatus.env,
            run: run,
            base: base,
            emit: false,
          );
          final answer = await ctx.escalate(_envEscalation(project, level, run, envReason, reportFile: pending.file));
          final choice = (answer.optionId ?? answer.text).trim().toLowerCase();
          if (choice == 'retry') continue;
          return _write(
            project: project,
            level: level,
            label: label,
            status: GateStatus.env,
            run: run,
            base: base,
            aborted: true,
          );
        }
        return _write(project: project, level: level, label: label, status: GateStatus.env, run: run, base: base);
      }

      var fresh = diffSignatures(run.signatures, base.signatures);
      var flaky = <Signature>[];
      var status = GateStatus.green;
      var rerun = false;
      if (fresh.isNotEmpty) {
        rerun = true;
        final again = await execute(project, level, root, extraArgs: args, jobTag: 'rerun');
        if (again.envReason == null) {
          final againNew = {for (final s in diffSignatures(again.signatures, base.signatures)) s.key};
          final persisted = [
            for (final s in fresh)
              if (againNew.contains(s.key)) s,
          ];
          if (persisted.isEmpty) {
            flaky = fresh;
            fresh = <Signature>[];
            status = GateStatus.flaky;
          } else {
            flaky = [
              for (final s in fresh)
                if (!againNew.contains(s.key)) s,
            ];
            fresh = persisted;
            status = GateStatus.red;
          }
        } else {
          status = GateStatus.red;
        }
        ctx.emit(RunEventType.classification, {
          'message': status == GateStatus.flaky
              ? '$project/$level: ${flaky.length} new signature(s) disappeared on one identical re-run - flaky'
              : '$project/$level: ${fresh.length} new signature(s) against the baseline - code',
          'project': project,
          'level': level,
          'classification': status == GateStatus.flaky ? 'flaky' : 'code',
          'newCount': fresh.length,
          'flakyCount': flaky.length,
        });
      }
      if (extra.isNotEmpty) {
        fresh = diffSignatures([...fresh, ...extra], const <Signature>[]);
        status = GateStatus.red;
        ctx.emit(RunEventType.classification, {
          'message': '$project/$level: ${extra.length} import check violation(s) merged in',
          'project': project,
          'level': level,
          'classification': 'code',
          'newCount': fresh.length,
        });
      }
      if (run.cappedWithoutSummary && status != GateStatus.red) {
        fresh = diffSignatures([...fresh, outputCappedSignature(project)], const <Signature>[]);
        status = GateStatus.red;
        ctx.emit(RunEventType.classification, {
          'message': '$project/$level: capped output of a failed run without a summary block - never green',
          'project': project,
          'level': level,
          'classification': 'code',
          'newCount': fresh.length,
        });
      }
      return _write(
        project: project,
        level: level,
        label: label,
        status: status,
        run: run,
        base: base,
        fresh: fresh,
        flaky: flaky,
        rerun: rerun,
      );
    }
  }

  /// Writes a report for signatures that come from no gate command (import
  /// check of a project whose stack has no [level] gate).
  GateReport recordSignatures(String project, String level, List<Signature> signatures, {String label = ''}) {
    final ctx = context;
    final file = _reportFile(ctx, project, level);
    final report = GateReport(
      project: project,
      level: level,
      label: label,
      status: signatures.isEmpty ? GateStatus.green : GateStatus.red,
      runner: 'none',
      newSignatures: List.unmodifiable(signatures),
      signatureCount: signatures.length,
      baselineStatus: 'skipped',
      file: file,
    );
    ctx.folder.writeJson(file, report.toJson());
    _emitResult(ctx, report);
    return report;
  }

  String _reportFile(StepContext ctx, String project, String level) =>
      'gates/${ctx.folder.nextSeq.toString().padLeft(4, '0')}_${gateFileSafe(project)}_${gateFileSafe(level)}.json';

  GateReport _write({
    required String project,
    required String level,
    required String label,
    required GateStatus status,
    required GateExecution run,
    required GateBaseline base,
    List<Signature> fresh = const [],
    List<Signature> flaky = const [],
    bool aborted = false,
    bool rerun = false,
    bool emit = true,
  }) {
    final ctx = context;
    final baseKeys = {for (final s in base.signatures) s.key};
    final persisting = run.signatures.where((s) => baseKeys.contains(s.key)).length;
    final file = _reportFile(ctx, project, level);
    final report = GateReport(
      project: project,
      level: level,
      label: label,
      status: status,
      command: run.command,
      runner: run.runner,
      newSignatures: List.unmodifiable(fresh),
      flakySignatures: List.unmodifiable(flaky),
      signatureCount: run.signatures.length,
      baselineCount: base.signatures.length,
      persistingCount: persisting,
      baselineStatus: base.status,
      exitCode: run.result.exitCode,
      tail: tailLog(run.result.log, chars: kGateTailChars),
      file: file,
      envReason: run.envReason,
      aborted: aborted,
      rerun: rerun,
      outputCapped: run.result.outputCapped,
    );
    ctx.folder.writeJson(file, report.toJson());
    if (emit) _emitResult(ctx, report);
    return report;
  }

  void _emitResult(StepContext ctx, GateReport report) {
    ctx.emit(RunEventType.gateResult, {
      'message':
          '${report.project}/${report.level}: ${report.status.name} (${report.newSignatures.length} new, '
          'baseline ${report.baselineStatus} with ${report.baselineCount}, ${report.persistingCount} persisting)',
      'project': report.project,
      'level': report.level,
      'label': report.label,
      'status': report.status.name,
      'newCount': report.newSignatures.length,
      'baselineCount': report.baselineCount,
      'persistingCount': report.persistingCount,
      'exitCode': report.exitCode,
      'aborted': report.aborted,
      'file': report.file,
    });
  }

  Escalation _envEscalation(String project, String level, GateExecution run, String reason, {String reportFile = ''}) {
    final context = StringBuffer()
      ..writeln('Command: `${run.command.isEmpty ? '(not resolved)' : run.command}` in ${run.workingDirectory}')
      ..writeln('Runner: ${run.runner}, status ${run.result.status.jsonName}, exit ${run.result.exitCode}');
    if (reportFile.isNotEmpty) context.writeln('Gate report: $reportFile');
    context
      ..writeln()
      ..writeln(
        'This is an environment failure (toolchain, SDK, network, runner), not a code problem. '
        'Fix the environment and answer retry, or abort the gate step.',
      )
      ..writeln()
      ..writeln('Output tail (for you only - never sent to a model):')
      ..writeln('```')
      ..writeln(tailLog(run.result.log, lines: 40, chars: 3000))
      ..writeln('```');
    return Escalation(
      escalationClass: EscalationClass.envFailure,
      question: 'The $level gate of $project could not run cleanly ($reason). Retry or abort the gate step?',
      context: context.toString(),
      options: const [
        EscalationOption(id: 'retry', label: 'Retry', consequence: 'the gate runs again (fix the environment first)'),
        EscalationOption(id: 'abort', label: 'Abort', consequence: 'the gate step fails'),
      ],
      recommendation: 'retry',
    );
  }
}
