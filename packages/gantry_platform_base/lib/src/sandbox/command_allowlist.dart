import '../config/config_bundle.dart';
import '../config/run_config.dart';
import '../config/validation.dart';

/// A command that needs consent (`--accept-commands`): a capture command
/// or an entry of the run file's `commands`.
class ConsentCommand {
  /// Creates a consent command.
  const ConsentCommand({required this.command, required this.file, required this.keyPath});

  /// The command string.
  final String command;

  /// The run file it comes from.
  final String file;

  /// Key path inside the run file.
  final String keyPath;

  /// JSON representation.
  Map<String, Object?> toJson() => {'command': command, 'keyPath': keyPath};
}

/// Which shell commands may run at all. Stack gate templates (and their
/// rendered forms) are always allowed, also with appended test file paths
/// (red-first, new-test runs); capture and run commands only after consent.
/// Commands never come from model output.
class CommandAllowlist {
  /// Creates an allowlist.
  CommandAllowlist({Iterable<String> stackCommands = const [], List<ConsentCommand> consentCommands = const []})
    : stackCommands = Set.unmodifiable(stackCommands.map((c) => c.trim()).where((c) => c.isNotEmpty)),
      consentCommands = List.unmodifiable(consentCommands);

  /// The allowlist of a loaded bundle.
  factory CommandAllowlist.fromBundle(ConfigBundle bundle) {
    final stack = <String>{};
    for (final project in bundle.workspace.projects) {
      final profile = bundle.stacks[project.stack];
      if (profile == null) continue;
      for (final level in profile.gates.keys) {
        stack.add(profile.gates[level]!.trim());
        final rendered = profile.renderGate(level, bundle.machine.toolchainCommands);
        if (rendered != null) stack.add(rendered.trim());
      }
    }
    final run = bundle.run;
    final consent = <ConsentCommand>[
      for (final c in run.stepsOf<CaptureSpec>())
        ConsentCommand(command: c.command.trim(), file: run.file, keyPath: '${c.keyPath}.command'),
      for (var i = 0; i < run.commands.length; i++)
        ConsentCommand(command: run.commands[i].trim(), file: run.file, keyPath: 'commands[$i]'),
    ];
    return CommandAllowlist(stackCommands: stack, consentCommands: consent);
  }

  static final RegExp _safePathArg = RegExp(r'^[A-Za-z0-9_][A-Za-z0-9_./-]*$');

  /// Commands from stack profiles (always allowed).
  final Set<String> stackCommands;

  /// Commands that need consent.
  final List<ConsentCommand> consentCommands;

  bool _accepted = false;

  /// True once [accept] was called.
  bool get accepted => _accepted;

  /// Consent commands that are not stack commands.
  List<ConsentCommand> get pending =>
      [for (final c in consentCommands) if (!stackCommands.contains(c.command)) c];

  /// True when the run needs `--accept-commands`.
  bool get needsConsent => pending.isNotEmpty;

  /// Records the human consent for every consent command.
  void accept() => _accepted = true;

  /// One warning per non-stack command (validate prints them).
  List<ValidationIssue> warnings() => [
    for (final c in pending)
      ValidationIssue.warning(c.file, c.keyPath, 'non-stack command needs consent (--accept-commands): ${c.command}'),
  ];

  /// True for a plain relative test file path (`test/x_test.dart`,
  /// `src/x.test.ts`): no shell metacharacters, no `..`, no options.
  static bool isSafeTestPathArg(String arg) =>
      _safePathArg.hasMatch(arg) &&
      !arg.split('/').contains('..') &&
      (arg.endsWith('_test.dart') || arg.endsWith('.test.ts') || arg.endsWith('.test.tsx'));

  /// The final check runners make before executing [command]: a stack
  /// command, a stack command followed only by safe test file paths, or a
  /// consented command.
  bool isAllowed(String command) {
    final t = command.trim();
    if (t.isEmpty) return false;
    if (stackCommands.contains(t)) return true;
    if (_accepted && consentCommands.any((c) => c.command == t)) return true;
    return _isStackCommandWithTestFiles(t);
  }

  bool _isStackCommandWithTestFiles(String command) {
    for (final base in stackCommands) {
      if (!command.startsWith('$base ')) continue;
      final args = command.substring(base.length + 1).trim().split(RegExp(r'\s+'));
      if (args.isNotEmpty && args.every(isSafeTestPathArg)) return true;
    }
    return false;
  }
}
