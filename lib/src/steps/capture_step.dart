import 'dart:io';

import '../config/run_config.dart';
import '../engine/cancel_token.dart';
import '../engine/escalation.dart';
import '../engine/step_context.dart';
import '../events/run_event.dart';
import '../gates/seam_check.dart';
import '../runners/runner.dart';
import '../sandbox/command_allowlist.dart';
import '../sandbox/toolchain_resolver.dart';

/// The `capture` step: runs ONE consented command from the accepted run
/// file (never from model output) after human approval, through the
/// runner [CaptureSpec.runner], and copies the output globs into
/// `runs/<id>/captures/`. A failed command or missing outputs are red.
class CaptureStep implements RunStep {
  /// Creates the step; [workDir] overrides the run's workspace root (tests).
  CaptureStep(this.spec, {this.workDir});

  /// Blackboard key of the captured output paths.
  static const String capturesKey = 'captures';

  /// The step settings.
  final CaptureSpec spec;

  /// Working directory override (default `runs/<id>/ws`).
  final String? workDir;

  @override
  String get type => 'capture';

  @override
  Future<StepOutcome> run(StepContext ctx) async {
    final command = spec.command.trim();
    final allowlist = ctx.services.maybe<CommandAllowlist>() ?? CommandAllowlist.fromBundle(ctx.bundle);
    if (!allowlist.isAllowed(command)) {
      return StepOutcome.failed('capture command is not allowlisted: $command - consent with --accept-commands');
    }

    if (spec.approve == 'human') {
      final answer = await ctx.escalate(_approval(ctx, command));
      final choice = (answer.optionId ?? answer.text).trim().toLowerCase();
      if (choice == 'skip') return const StepOutcome.skipped('capture skipped by a human');
      if (choice != 'run') return const StepOutcome.failed('capture aborted by a human');
    }

    final cwd = workDir ?? '${ctx.folder.path}/ws';
    if (!Directory(cwd).existsSync()) return StepOutcome.failed('capture working directory does not exist: $cwd');
    final runners =
        ctx.services.maybe<RunnerRegistry>() ?? RunnerRegistry.fromMachine(ctx.bundle.machine, RunnerDeps(allowlist: allowlist));
    final toolchains = ctx.services.maybe<ToolchainResolver>();
    final job = RunnerJob(
      runId: ctx.folder.runId,
      jobId: 'capture_${ctx.folder.nextSeq}',
      project: '',
      branch: '${ctx.blackboard['runBranch'] ?? ''}',
      workingDirectory: cwd,
      commands: [command],
      env: toolchains?.buildEnvironment() ?? const <String, String>{},
      artifacts: spec.outputs,
      timeout: ctx.bundle.machine.limits.commandTimeout,
    );
    ctx.emit(RunEventType.info, {
      'message': 'capture: running `$command` on runner ${spec.runner}',
      'runner': spec.runner,
      'workingDirectory': cwd,
    });
    final result = await runners.runnerFor(spec.runner).run(job, ctx.cancel);
    if (result.status == RunnerStatus.cancelled || ctx.cancel.isCancelled) {
      throw RunCancelled(ctx.cancel.reason ?? 'cancelled during capture');
    }
    final seq = ctx.folder.nextSeq.toString().padLeft(4, '0');
    ctx.folder.writeJson('captures/capture_$seq.json', {'job': job.toJson(), 'result': result.toJson()});

    final copied = <String>[];
    for (final rel in result.artifacts) {
      final src = File('$cwd/$rel');
      if (!src.existsSync()) continue;
      final dst = File('${ctx.folder.path}/captures/$rel');
      dst.parent.createSync(recursive: true);
      src.copySync(dst.path);
      copied.add('captures/$rel');
    }
    final raw = ctx.blackboard[capturesKey];
    final captures = <Object?>[
      if (raw is List) ...raw,
      for (final c in copied)
        if (!(raw is List && raw.contains(c))) c,
    ];
    final artifacts = <String, Object?>{capturesKey: captures};

    if (!result.passed) {
      return StepOutcome.red(
        'capture `$command` ${result.status.jsonName} (exit ${result.exitCode}): ${tailLog(result.log, lines: 5, chars: 400)}',
        artifacts: artifacts,
      );
    }
    if (spec.outputs.isNotEmpty && copied.isEmpty) {
      return StepOutcome.red('capture `$command` matched no output (${spec.outputs.join(', ')})', artifacts: artifacts);
    }
    if (copied.isNotEmpty) {
      recordFinding(
        ctx,
        GateFinding(
          source: 'capture',
          severity: 'info',
          text: 'capture `$command` produced ${copied.length} output(s): ${copied.join(', ')}',
          paths: copied,
        ),
      );
    }
    return StepOutcome.succeeded(note: 'capture: ${copied.length} output(s) copied to captures/', artifacts: artifacts);
  }

  Escalation _approval(StepContext ctx, String command) => Escalation(
    escalationClass: EscalationClass.captureApproval,
    question: 'Run the capture command `$command` on runner ${spec.runner} now?',
    context:
        'Working directory: ${workDir ?? '${ctx.folder.path}/ws'}\n'
        'Outputs collected into captures/: ${spec.outputs.isEmpty ? '(none listed)' : spec.outputs.join(', ')}',
    options: const [
      EscalationOption(id: 'run', label: 'Run', consequence: 'the command runs and its outputs are collected'),
      EscalationOption(id: 'skip', label: 'Skip', consequence: 'the capture step is skipped; the run continues'),
      EscalationOption(id: 'abort', label: 'Abort', consequence: 'the capture step fails'),
    ],
    recommendation: 'run',
    signature: 'capture:$command',
  );
}
