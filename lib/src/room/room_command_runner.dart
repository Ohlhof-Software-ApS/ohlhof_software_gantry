import 'dart:io';

import 'package:ohlhof_software_ai_core/workspace.dart' show ShellResult, ShellRunner;

import 'path_roots.dart';
import 'room_file_writer.dart' show isAbsoluteRoomPath, kRoomAmbiguousLocation;
import 'room_tools.dart' show capHeadTail;

/// Default timeout of one command action.
const Duration kRoomCommandDefaultTimeout = Duration(seconds: 300);

/// Default max chars of the redacted output tail of one command action.
const int kRoomCommandTailChars = 12000;

/// Marker line prepended to an output tail that was cut.
const String kRoomCommandTruncatedMarker = '[... output truncated]';

/// The environment variable holding the server API token; never passed to command actions.
const String kServerTokenEnvName = 'GANTRY_SERVER_TOKEN';

/// Default hard-deny patterns (regex sources, case-insensitive); matching commands need an explicit confirm.
const List<String> kDefaultCommandDenyPatterns = [
  r'\brm\s+(-\S*r\S*f|-\S*f\S*r)',
  r'\bgit\s+push\b',
  r'\bgit\s+reset\b.*--hard\b',
  r'\bgit\s+checkout\b.*\s--(\s|$)',
  r'\bgit\s+clean\b',
  r'\bdocker(\s+|-)compose\s+down\b.*\s-(v\b|-volumes\b)',
  r'(^|\s)--force',
  r'\bsudo\b',
  r'(^|[\s/\x27\x22=<])\.env(\b|\.|$)',
  r'\bsecurity\s+(find-generic-password|find-internet-password|dump-keychain)\b',
  r'\bkeychain\b',
];

/// The outcome of one executed command action; failures are data.
class RoomCommandResult {
  /// Creates a result.
  const RoomCommandResult({
    required this.exitCode,
    required this.outputTail,
    required this.timedOut,
    required this.durationMs,
  });

  /// The exit code; -1 on timeout or start failure.
  final int exitCode;

  /// The redacted, bounded output tail.
  final String outputTail;

  /// True when the command hit its timeout.
  final bool timedOut;

  /// Wall time in milliseconds.
  final int durationMs;

  /// True for exit code 0 without timeout.
  bool get isSuccess => exitCode == 0 && !timedOut;

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'exitCode': exitCode,
    'outputTail': outputTail,
    'timedOut': timedOut,
    'durationMs': durationMs,
  };
}

/// Runs approved command actions through the user's shell with a timeout and a redacted, bounded output tail.
class RoomCommandRunner {
  /// Creates the runner; [environment] defaults to the full server environment (`GANTRY_SERVER_TOKEN` is always removed), [redact] to identity; [keepHead] cuts long output to head plus tail instead of the tail only.
  RoomCommandRunner({
    required this.readRoots,
    List<String> denyPatterns = kDefaultCommandDenyPatterns,
    Map<String, String>? environment,
    String Function(String text)? redact,
    this.shell = const ShellRunner(),
    this.timeout = kRoomCommandDefaultTimeout,
    this.tailChars = kRoomCommandTailChars,
    this._shellPath,
    this.keepHead = false,
  }) : denyPatterns = List.unmodifiable(denyPatterns),
       environment = Map.unmodifiable(_childEnv(environment ?? Platform.environment)),
       _redact = redact ?? _identity,
       _compiled = [for (final p in denyPatterns) _compile(p)];

  /// The read roots the working directory must lie inside.
  final PathRoots readRoots;

  /// The hard-deny pattern sources.
  final List<String> denyPatterns;

  /// The environment every command gets (the server environment minus `GANTRY_SERVER_TOKEN`).
  final Map<String, String> environment;

  /// Runs the shell process.
  final ShellRunner shell;

  /// Timeout of one command.
  final Duration timeout;

  /// Max chars of the output tail.
  final int tailChars;

  /// True when output above [tailChars] keeps its head and tail with a removed-count marker (room actions); false keeps the tail only.
  final bool keepHead;

  final String Function(String text) _redact;
  final String? _shellPath;
  final List<RegExp> _compiled;

  static String _identity(String text) => text;

  static Map<String, String> _childEnv(Map<String, String> env) =>
      Map<String, String>.of(env)..remove(kServerTokenEnvName);

  static RegExp _compile(String pattern) {
    try {
      return RegExp(pattern, caseSensitive: false);
    } on FormatException {
      return RegExp(RegExp.escape(pattern), caseSensitive: false);
    }
  }

  /// The shell executable: the explicit path, else `/bin/zsh` when present, else `/bin/sh`.
  String get shellExecutable {
    final explicit = _shellPath;
    if (explicit != null && explicit.trim().isNotEmpty) return explicit.trim();
    if (File('/bin/zsh').existsSync()) return '/bin/zsh';
    return '/bin/sh';
  }

  /// The trimmed command line; throws `RoomToolDenied` for an empty line or a NUL character.
  String normalizeCommandLine(String raw) {
    final line = raw.trim();
    if (line.isEmpty) throw const RoomToolDenied('empty command');
    if (line.contains('\u0000')) throw const RoomToolDenied('command contains a NUL character');
    return line;
  }

  /// The source of every deny pattern [commandLine] matches.
  List<String> dangerousMatches(String commandLine) => [
    for (var i = 0; i < _compiled.length; i++)
      if (_compiled[i].hasMatch(commandLine)) denyPatterns[i],
  ];

  /// True when [commandLine] matches at least one deny pattern.
  bool isDangerous(String commandLine) => dangerousMatches(commandLine).isNotEmpty;

  /// The resolved existing directory of the absolute [raw] inside the read roots; an empty or relative [raw] is refused as ambiguous; throws `RoomToolDenied` otherwise.
  String resolveWorkingDirectory(String raw) {
    if (!isAbsoluteRoomPath(raw)) {
      throw RoomToolDenied('$kRoomAmbiguousLocation (working directory: "$raw")');
    }
    final resolved = readRoots.resolve(raw.trim());
    if (!FileSystemEntity.isDirectorySync(resolved)) throw RoomToolDenied('not a directory: $raw');
    return resolved;
  }

  String _tailOf(String text) {
    if (text.length <= tailChars) return text;
    if (keepHead) return capHeadTail(text, maxChars: tailChars);
    return '$kRoomCommandTruncatedMarker\n${text.substring(text.length - tailChars)}';
  }

  String _timeoutLabel() => timeout.inSeconds >= 1 ? '${timeout.inSeconds}s' : '${timeout.inMilliseconds}ms';

  /// Runs [commandLine] via `shell -c` in [workingDirectory]; the output is redacted before it is cut (tail only, or head plus tail with [keepHead]).
  Future<RoomCommandResult> run(String commandLine, {required String workingDirectory}) async {
    final line = normalizeCommandLine(commandLine);
    final cwd = resolveWorkingDirectory(workingDirectory);
    final ShellResult r = await shell.runProcess(
      shellExecutable,
      ['-c', line],
      workingDirectory: cwd,
      environment: environment,
      includeParentEnvironment: false,
      timeout: timeout,
    );
    var tail = _tailOf(_redact(r.output));
    if (r.timedOut) {
      final note = '[timed out after ${_timeoutLabel()}]';
      tail = tail.isEmpty ? note : '${tail.trimRight()}\n$note';
    }
    return RoomCommandResult(
      exitCode: r.timedOut ? -1 : r.exitCode,
      outputTail: tail,
      timedOut: r.timedOut,
      durationMs: r.durationMs,
    );
  }
}
