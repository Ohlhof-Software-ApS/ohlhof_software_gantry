import 'dart:io';

import 'package:ohlhof_software_ai_core/workspace.dart' show ShellRunner;

import '../engine/cancel_token.dart';
import '../sandbox/command_allowlist.dart';
import 'runner.dart';

/// A glob (`*`, `**`, `?`) as an anchored regular expression over
/// forward-slash relative paths.
RegExp globToRegExp(String glob) {
  var g = glob.trim().replaceAll('\\', '/');
  while (g.startsWith('./')) {
    g = g.substring(2);
  }
  final sb = StringBuffer('^');
  for (var i = 0; i < g.length; i++) {
    final c = g[i];
    if (c == '*') {
      if (i + 1 < g.length && g[i + 1] == '*') {
        if (i + 2 < g.length && g[i + 2] == '/') {
          sb.write('(?:.*/)?');
          i += 2;
        } else {
          sb.write('.*');
          i += 1;
        }
      } else {
        sb.write('[^/]*');
      }
    } else if (c == '?') {
      sb.write('[^/]');
    } else {
      sb.write(RegExp.escape(c));
    }
  }
  sb.write(r'$');
  return RegExp(sb.toString());
}

/// Relative paths of files below [root] matching any of [globs] (no .git).
List<String> collectArtifacts(String root, List<String> globs, {int limit = 500}) {
  if (globs.isEmpty) return const [];
  var prefix = root.replaceAll('\\', '/');
  while (prefix.length > 1 && prefix.endsWith('/')) {
    prefix = prefix.substring(0, prefix.length - 1);
  }
  final dir = Directory(prefix);
  if (!dir.existsSync()) return const [];
  final patterns = [for (final g in globs) globToRegExp(g)];
  final out = <String>[];
  for (final entity in dir.listSync(recursive: true, followLinks: false)) {
    if (entity is! File) continue;
    var rel = entity.path.replaceAll('\\', '/');
    if (rel.startsWith('$prefix/')) rel = rel.substring(prefix.length + 1);
    if (rel.startsWith('.git/') || rel.contains('/.git/')) continue;
    if (patterns.any((p) => p.hasMatch(rel))) {
      out.add(rel);
      if (out.length >= limit) break;
    }
  }
  out.sort();
  return out;
}

/// Runs job commands sequentially on this machine, stopping at the first
/// failure. Commands must pass the allowlist (else env_failure). The result
/// carries the log tail plus the full output (capped at 2 MB) for parsers.
class LocalRunner implements Runner {
  /// Creates a local runner.
  const LocalRunner({this.id = 'local', this.shell = const ShellRunner(), required this.allowlist});

  @override
  final String id;

  /// The process runner.
  final ShellRunner shell;

  /// The command allowlist.
  final CommandAllowlist allowlist;

  @override
  Future<RunnerResult> run(RunnerJob job, CancelToken cancel) async {
    final sw = Stopwatch()..start();
    RunnerResult done(RunnerStatus status, int exitCode, String log) {
      sw.stop();
      final full = capFullOutput(log);
      return RunnerResult(
        status: status,
        exitCode: exitCode,
        log: tailLog(log),
        artifacts: collectArtifacts(job.workingDirectory, job.artifacts),
        durationMs: sw.elapsedMilliseconds,
        fullOutput: full.text,
        outputCapped: full.capped,
      );
    }

    if (!Directory(job.workingDirectory).existsSync()) {
      return done(RunnerStatus.envFailure, -1, '[runner:$id] working directory does not exist: ${job.workingDirectory}');
    }
    for (final command in job.commands) {
      if (!allowlist.isAllowed(command)) {
        return done(
          RunnerStatus.envFailure,
          -1,
          '[runner:$id] command not allowlisted: $command (stack gates are always allowed; '
          'capture/run commands need --accept-commands)',
        );
      }
    }

    final buf = StringBuffer();
    var exitCode = 0;
    for (final command in job.commands) {
      if (cancel.isCancelled) return done(RunnerStatus.cancelled, -1, '$buf[runner:$id] cancelled');
      buf.writeln('\$ $command');
      final r = await shell.run(
        command,
        workingDirectory: job.workingDirectory,
        environment: job.env,
        timeout: job.timeout,
        cancel: cancel.signal,
      );
      buf.write(r.output);
      if (!r.output.endsWith('\n')) buf.writeln();
      exitCode = r.exitCode;
      if (r.cancelled) return done(RunnerStatus.cancelled, r.exitCode, buf.toString());
      if (r.timedOut) return done(RunnerStatus.timeout, r.exitCode, buf.toString());
      if (!r.isSuccess) return done(RunnerStatus.failed, r.exitCode, buf.toString());
    }
    return done(RunnerStatus.passed, exitCode, buf.toString());
  }
}
