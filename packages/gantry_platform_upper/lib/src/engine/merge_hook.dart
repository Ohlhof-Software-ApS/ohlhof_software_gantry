import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_kernel/gantry_platform_kernel.dart';

import '../gates/seam_check.dart';
import '../sandbox/workspace_sandbox.dart';

/// After the run: pushes or merges the run branches, ALL-OR-NOTHING across
/// repos (assumption a5). Targets always come from the sandbox (remote HEAD
/// or `branch:`), never from an assumed name. Appends a `## Merge` section
/// to REPORT.md and fixes its status line to the final status.
class MergeHook extends RunHook {
  /// Creates the hook; [sandbox] defaults to the registered service.
  MergeHook({this.sandbox});

  /// Blackboard key of the merge record.
  static const String blackboardKey = 'merge';

  /// The workspace sandbox (worktrees, clones, targets).
  final WorkspaceSandbox? sandbox;

  @override
  Future<void> afterRun(StepContext ctx, RunStatus status) async {
    final box = sandbox ?? ctx.services.maybe<WorkspaceSandbox>();
    if (box == null || !box.isPrepared) {
      ctx.emit(RunEventType.info, {'message': 'merge hook: workspace sandbox not prepared - nothing to merge'});
      return;
    }
    final git = box.git;
    final branch = box.runBranch;
    final targets = {for (final p in box.projects) p: box.targetBranch(p)};

    final touched = <String>[];
    for (final p in box.projects) {
      try {
        final out = await git.run(['rev-list', '--count', '${box.baseCommit(p)}..$branch'], cwd: box.repoDir(p));
        if ((int.tryParse(out.trim()) ?? 0) > 0) touched.add(p);
      } catch (error) {
        ctx.emit(RunEventType.warning, {'message': 'merge hook: cannot count commits of $p: $error', 'project': p});
      }
    }

    Map<String, Object?> merge;
    if (touched.isEmpty) {
      merge = {'status': 'nothing_to_merge', 'projects': <String>[]};
    } else if (status != RunStatus.succeeded || ctx.bundle.run.merge == 'manual') {
      final pushed = await _pushRunBranches(ctx, box, touched, branch);
      merge = {
        'status': status == RunStatus.succeeded ? 'manual' : 'not_succeeded',
        'projects': touched,
        'branchesPushed': pushed.pushed,
        'pushFailures': pushed.failed,
      };
    } else {
      merge = await _autoMerge(ctx, box, touched, branch, targets);
    }
    merge['runBranch'] = branch;
    merge['targetBranches'] = targets;
    ctx.blackboard[blackboardKey] = merge;
    ctx.folder.writeArtifacts(ctx.blackboard);
    ctx.emit(RunEventType.info, {
      'message': 'merge: ${merge['status']}',
      'status': merge['status'],
      'projects': touched,
    });
    _appendSection(ctx, status, merge);
  }

  Future<({List<String> pushed, Map<String, String> failed})> _pushRunBranches(
    StepContext ctx,
    WorkspaceSandbox box,
    List<String> projects,
    String branch,
  ) async {
    final pushed = <String>[];
    final failed = <String, String>{};
    for (final p in projects) {
      try {
        await box.git.push(box.repoDir(p), branch);
        pushed.add('$p:$branch');
      } catch (error) {
        failed[p] = '$error';
        ctx.emit(RunEventType.warning, {'message': 'push of $branch in $p failed: $error', 'project': p});
      }
    }
    return (pushed: pushed, failed: failed);
  }

  Future<Map<String, Object?>> _autoMerge(
    StepContext ctx,
    WorkspaceSandbox box,
    List<String> touched,
    String branch,
    Map<String, String> targets,
  ) async {
    final git = box.git;
    final checks = <String, MergeCheck>{};
    final errors = <String, String>{};
    for (final p in touched) {
      try {
        await git.fetch(box.repoDir(p));
        checks[p] = await git.mergeDryRun(box.repoDir(p), branch, targets[p]!);
      } catch (error) {
        errors[p] = '$error';
      }
    }
    final conflicts = <String, List<String>>{
      for (final e in checks.entries)
        if (!e.value.clean) e.key: e.value.conflictFiles,
    };

    if (conflicts.isNotEmpty || errors.isNotEmpty) {
      final pushed = await _pushRunBranches(ctx, box, touched, branch);
      for (final e in conflicts.entries) {
        recordFinding(
          ctx,
          GateFinding(
            source: 'merge',
            severity: 'major',
            text:
                'merge conflict in ${e.key} (${e.value.isEmpty ? 'files unknown' : e.value.join(', ')}) — '
                'nothing merged in any repo, run branches pushed',
            paths: [for (final f in e.value) '${e.key}/$f'],
          ),
        );
      }
      for (final e in errors.entries) {
        recordFinding(
          ctx,
          GateFinding(
            source: 'merge',
            severity: 'major',
            text: 'merge check failed in ${e.key}: ${e.value} — nothing merged in any repo, run branches pushed',
          ),
        );
      }
      return {
        'status': conflicts.isNotEmpty ? 'skipped_conflict' : 'skipped_error',
        'projects': touched,
        'conflicts': conflicts,
        'errors': errors,
        'branchesPushed': pushed.pushed,
        'pushFailures': pushed.failed,
      };
    }

    final merged = <String>[];
    final fastForward = <String>[];
    for (final p in touched) {
      final target = targets[p]!;
      try {
        final outcome = await git.mergeInto(box.repoDir(p), branch, target);
        if (!outcome.merged) {
          throw StateError('merge of $branch into $target stopped on conflicts (${outcome.conflictFiles.join(', ')})');
        }
        await git.push(box.repoDir(p), target);
        merged.add(p);
        if (outcome.fastForward) fastForward.add(p);
      } catch (error) {
        final remaining = [
          for (final x in touched)
            if (!merged.contains(x)) x,
        ];
        final pushed = await _pushRunBranches(ctx, box, remaining, branch);
        if (merged.isEmpty) {
          recordFinding(
            ctx,
            GateFinding(
              source: 'merge',
              severity: 'major',
              text: 'merge failed in $p: $error — nothing merged in any repo, run branches pushed',
            ),
          );
          return {
            'status': 'failed',
            'projects': touched,
            'failedProject': p,
            'error': '$error',
            'branchesPushed': pushed.pushed,
          };
        }
        recordFinding(
          ctx,
          GateFinding(
            source: 'merge',
            severity: 'blocker',
            text: 'partial merge: pushed ${merged.join(',')}, failed $p: $error',
          ),
        );
        return {
          'status': 'partial',
          'projects': touched,
          'mergedProjects': merged,
          'failedProject': p,
          'error': '$error',
          'branchesPushed': pushed.pushed,
        };
      }
    }
    return {'status': 'merged', 'projects': merged, 'fastForward': fastForward};
  }

  static String _note(String status) => switch (status) {
    'nothing_to_merge' => 'No project has commits on the run branch - nothing to merge.',
    'manual' => 'merge: manual - the run branches are pushed; merge them by hand after review.',
    'not_succeeded' => 'The run did not succeed - nothing merged; the run branches are pushed for review.',
    'skipped_conflict' => 'A dry-run merge conflicted - nothing merged in any repo (all-or-nothing); run branches pushed.',
    'skipped_error' => 'A merge check failed - nothing merged in any repo (all-or-nothing); run branches pushed.',
    'merged' => 'All touched repos merged and pushed to their target branches.',
    'partial' =>
      'PARTIAL MERGE - some targets were pushed before a failure; this cannot be undone across remotes. Check by hand.',
    'failed' => 'The first merge failed - nothing merged in any repo; run branches pushed.',
    _ => '',
  };

  void _appendSection(StepContext ctx, RunStatus status, Map<String, Object?> merge) {
    final file = File(ctx.folder.reportPath);
    var text = file.existsSync() ? file.readAsStringSync() : '';
    text = text.replaceFirst(RegExp(r'^- Status: .*$', multiLine: true), '- Status: ${status.jsonName}');
    final mergeStatus = '${merge['status']}';
    final sb = StringBuffer()
      ..writeln('## Merge')
      ..writeln()
      ..writeln('- Final run status: ${status.jsonName}')
      ..writeln('- Merge status: $mergeStatus')
      ..writeln('- Run branch: ${merge['runBranch']}');
    final targets = merge['targetBranches'];
    if (targets is Map) {
      for (final e in targets.entries) {
        sb.writeln('- Target branch ${e.key}: ${e.value}');
      }
    }
    final conflicts = merge['conflicts'];
    if (conflicts is Map && conflicts.isNotEmpty) {
      for (final e in conflicts.entries) {
        final files = e.value is List ? (e.value as List).join(', ') : '${e.value}';
        sb.writeln('- Conflict in ${e.key}: $files');
      }
    }
    final pushed = merge['branchesPushed'];
    if (pushed is List && pushed.isNotEmpty) sb.writeln('- Run branches pushed: ${pushed.join(', ')}');
    if (mergeStatus == 'merged') {
      final projects = merge['projects'];
      if (projects is List) sb.writeln('- Merged and pushed: ${projects.join(', ')}');
    }
    if (merge['error'] != null) sb.writeln('- Error: ${merge['error']}');
    final note = _note(mergeStatus);
    if (note.isNotEmpty) {
      sb
        ..writeln()
        ..writeln(note);
    }
    final section = sb.toString();
    ctx.folder.writeText('REPORT.md', text.trim().isEmpty ? section : '${text.trimRight()}\n\n$section');
  }
}
