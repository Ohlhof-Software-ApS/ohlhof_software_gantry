import 'dart:io';

import 'package:ohlhof_software_ai_core/workspace.dart' show ShellRunner;
import 'package:yaml/yaml.dart';

import '../config/machine_config.dart';
import '../config/stack_profile.dart';
import '../config/workspace_config.dart';

final RegExp _placeholder = RegExp(r'\{([A-Za-z0-9_.-]+)\}');

/// Environment variables passed through to child processes when set.
const List<String> kPassthroughEnvNames = ['PUB_CACHE', 'FVM_CACHE_PATH'];

/// System PATH entries appended after the machine's `pathDirs`.
const List<String> kSystemPathDirs = ['/usr/local/bin', '/usr/bin', '/bin'];

/// A command template used a `{name}` the machine does not define.
class UnknownToolchainException implements Exception {
  /// Creates the exception.
  const UnknownToolchainException(this.template, this.placeholder, this.known);

  /// The template.
  final String template;

  /// The unknown placeholder name.
  final String placeholder;

  /// Toolchain names the machine defines.
  final List<String> known;

  /// Human/AI-readable message.
  String get message =>
      'unknown toolchain placeholder {$placeholder} in "$template" '
      '(machine toolchains: ${known.isEmpty ? '(none)' : known.join(', ')})';

  @override
  String toString() => 'UnknownToolchainException: $message';
}

/// A gate template with its placeholders replaced.
class ResolvedCommand {
  /// Creates a resolved command.
  const ResolvedCommand({
    required this.template,
    required this.command,
    required this.toolchains,
    required this.usesFvm,
    required this.fvmrcPresent,
  });

  /// The original template.
  final String template;

  /// The runnable command.
  final String command;

  /// Toolchain names used by the template.
  final List<String> toolchains;

  /// True when a used toolchain runs through `fvm `.
  final bool usesFvm;

  /// True when the project root has a `.fvmrc`.
  final bool fvmrcPresent;

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'template': template,
    'command': command,
    'toolchains': toolchains,
    'usesFvm': usesFvm,
    'fvmrcPresent': fvmrcPresent,
  };
}

/// A minimal `major.minor.patch` version (pre-release suffixes ignored).
class SemVer implements Comparable<SemVer> {
  /// Creates a version.
  const SemVer(this.major, this.minor, this.patch);

  /// Major.
  final int major;

  /// Minor.
  final int minor;

  /// Patch.
  final int patch;

  /// Parses the leading `a.b.c` of [raw], or null.
  static SemVer? tryParse(String raw) {
    final m = RegExp(r'^\s*v?(\d+)\.(\d+)\.(\d+)').firstMatch(raw);
    if (m == null) return null;
    return SemVer(int.parse(m.group(1)!), int.parse(m.group(2)!), int.parse(m.group(3)!));
  }

  @override
  int compareTo(SemVer other) {
    if (major != other.major) return major.compareTo(other.major);
    if (minor != other.minor) return minor.compareTo(other.minor);
    return patch.compareTo(other.patch);
  }

  @override
  String toString() => '$major.$minor.$patch';
}

/// The SDK constraint of a manifest against the toolchain version.
class SdkCheck {
  /// Creates a check.
  const SdkCheck({this.constraint, this.version, this.satisfied, required this.message});

  /// The `environment.sdk` constraint.
  final String? constraint;

  /// The toolchain version.
  final String? version;

  /// true/false, or null when it could not be decided.
  final bool? satisfied;

  /// Explanation.
  final String message;

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'constraint': constraint,
    'version': version,
    'satisfied': satisfied,
    'message': message,
  };
}

/// The output of one `versionCmd`.
class ToolchainVersion {
  /// Creates a version record.
  const ToolchainVersion({
    required this.toolchain,
    required this.command,
    required this.exitCode,
    required this.output,
    this.version,
  });

  /// Toolchain name.
  final String toolchain;

  /// The version command.
  final String command;

  /// Exit code.
  final int exitCode;

  /// Output tail.
  final String output;

  /// Parsed version, or null.
  final String? version;

  /// True when the command succeeded.
  bool get ok => exitCode == 0;

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'toolchain': toolchain,
    'command': command,
    'exitCode': exitCode,
    'version': version,
    'output': output,
  };
}

/// Explicit toolchain environments: placeholder resolution, version checks
/// against manifest SDK constraints and the child-process environment
/// (never the inherited PATH).
class ToolchainResolver {
  /// Creates a resolver for [machine]; [parentEnvironment] defaults to the
  /// process environment (only HOME and passthrough names are read).
  ToolchainResolver(this.machine, {this.shell = const ShellRunner(), Map<String, String>? parentEnvironment})
    : parentEnvironment = parentEnvironment ?? Platform.environment;

  /// The machine config.
  final MachineConfig machine;

  /// Runs version commands.
  final ShellRunner shell;

  /// Source of HOME and passthrough variables.
  final Map<String, String> parentEnvironment;

  final Map<String, Future<ToolchainVersion?>> _versions = {};

  /// The environment of every child process: PATH = machine.pathDirs +
  /// system dirs, HOME, PUB_CACHE/FVM_CACHE_PATH when set, CI, LANG.
  Map<String, String> buildEnvironment() {
    final path = <String>[];
    for (final d in [...machine.pathDirs, ...kSystemPathDirs]) {
      final t = d.trim();
      if (t.isNotEmpty && !path.contains(t)) path.add(t);
    }
    final home = parentEnvironment['HOME'] ?? '';
    return {
      'PATH': path.join(':'),
      if (home.isNotEmpty) 'HOME': home,
      for (final name in kPassthroughEnvNames)
        if ((parentEnvironment[name] ?? '').isNotEmpty) name: parentEnvironment[name]!,
      'CI': 'true',
      'LANG': 'C.UTF-8',
    };
  }

  /// Replaces every `{name}` with the machine toolchain command; an
  /// unknown placeholder throws [UnknownToolchainException].
  ResolvedCommand resolveCommand(String template, {String? projectRoot}) {
    final used = <String>[];
    final known = machine.toolchains.keys.toList()..sort();
    final command = template.replaceAllMapped(_placeholder, (m) {
      final name = m.group(1)!;
      final spec = machine.toolchains[name];
      if (spec == null) throw UnknownToolchainException(template, name, known);
      if (!used.contains(name)) used.add(name);
      return spec.cmd;
    });
    final usesFvm = used.any((n) => machine.toolchains[n]!.cmd.trim().startsWith('fvm '));
    final fvmrc = projectRoot != null && File('$projectRoot/.fvmrc').existsSync();
    return ResolvedCommand(
      template: template,
      command: command.trim(),
      toolchains: used,
      usesFvm: usesFvm,
      fvmrcPresent: fvmrc,
    );
  }

  /// Runs the toolchain's `versionCmd` once per (toolchain, project root);
  /// null when the toolchain or its versionCmd is not configured.
  Future<ToolchainVersion?> version(String toolchain, String projectRoot) {
    return _versions.putIfAbsent('$toolchain|$projectRoot', () async {
      final spec = machine.toolchains[toolchain];
      final cmd = spec?.versionCmd;
      if (spec == null || cmd == null || cmd.trim().isEmpty) return null;
      final r = await shell.run(
        cmd,
        workingDirectory: projectRoot,
        environment: buildEnvironment(),
        timeout: const Duration(minutes: 2),
      );
      return ToolchainVersion(
        toolchain: toolchain,
        command: cmd,
        exitCode: r.exitCode,
        output: r.tail(lines: 20, chars: 2000),
        version: r.isSuccess ? parseVersion(r.output) : null,
      );
    });
  }

  /// `Dart SDK version: x.y.z` / `Dart x.y.z`, else the first `x.y.z`.
  static String? parseVersion(String output) {
    final dart = RegExp(r'Dart(?: SDK version:)?\s+v?(\d+\.\d+\.\d+(?:-[0-9A-Za-z.]+)?)').firstMatch(output);
    if (dart != null) return dart.group(1);
    final any = RegExp(r'v?(\d+\.\d+\.\d+)').firstMatch(output);
    return any?.group(1);
  }

  /// `environment.sdk` of `projectRoot/pubspec.yaml`, or null.
  static String? readPubspecSdkConstraint(String projectRoot) {
    final file = File('$projectRoot/pubspec.yaml');
    if (!file.existsSync()) return null;
    return sdkConstraintOf(file.readAsStringSync());
  }

  /// `environment.sdk` of pubspec [content], or null.
  static String? sdkConstraintOf(String content) {
    try {
      final doc = loadYaml(content);
      if (doc is! Map) return null;
      final env = doc['environment'];
      if (env is! Map) return null;
      final sdk = env['sdk'];
      return sdk is String ? sdk.trim() : null;
    } catch (_) {
      return null;
    }
  }

  /// Compares [version] with [constraint] (`^a.b.c`, `>=a.b.c <d.e.f`,
  /// exact, `any`); undecidable inputs give satisfied == null.
  static SdkCheck checkSdk(String? constraint, String? version) {
    final c = (constraint ?? '').trim();
    if (c.isEmpty) {
      return SdkCheck(version: version, message: 'no environment.sdk constraint');
    }
    if (version == null) {
      return SdkCheck(constraint: c, message: 'toolchain version unknown - cannot check $c');
    }
    final v = SemVer.tryParse(version);
    if (v == null) {
      return SdkCheck(constraint: c, version: version, message: 'cannot parse version "$version"');
    }
    bool? ok;
    if (c == 'any') {
      ok = true;
    } else if (c.startsWith('^')) {
      final base = SemVer.tryParse(c.substring(1));
      if (base != null) {
        final upper = base.major > 0 ? SemVer(base.major + 1, 0, 0) : SemVer(0, base.minor + 1, 0);
        ok = v.compareTo(base) >= 0 && v.compareTo(upper) < 0;
      }
    } else {
      final tokens = RegExp(r'(>=|<=|>|<|=)?\s*(\d+\.\d+\.\d+[^\s<>=]*)').allMatches(c).toList();
      if (tokens.isNotEmpty) {
        ok = true;
        for (final t in tokens) {
          final bound = SemVer.tryParse(t.group(2)!)!;
          final cmp = v.compareTo(bound);
          final pass = switch (t.group(1)) {
            '>=' => cmp >= 0,
            '<=' => cmp <= 0,
            '>' => cmp > 0,
            '<' => cmp < 0,
            _ => cmp == 0,
          };
          if (!pass) ok = false;
        }
      }
    }
    if (ok == null) {
      return SdkCheck(constraint: c, version: version, message: 'cannot interpret constraint "$c"');
    }
    return SdkCheck(
      constraint: c,
      version: version,
      satisfied: ok,
      message: ok
          ? 'SDK $version satisfies $c'
          : 'SDK mismatch: toolchain has $version but the manifest requires $c',
    );
  }

  /// The env.json entry of one project: toolchain, resolved gate commands,
  /// version output, SDK check and env issues.
  Future<Map<String, Object?>> describeProject({
    required ProjectSpec project,
    required StackProfile? stack,
    required String projectRoot,
  }) async {
    final issues = <String>[];
    final out = <String, Object?>{'project': project.name, 'stack': project.stack};
    if (stack == null) {
      issues.add('unknown stack "${project.stack}"');
      out['issues'] = issues;
      return out;
    }
    final toolchainName = stack.toolchain;
    final spec = machine.toolchains[toolchainName];
    final fvmrc = File('$projectRoot/.fvmrc').existsSync();
    final usesFvm = spec != null && spec.cmd.trim().startsWith('fvm ');
    out['toolchain'] = toolchainName;
    out['toolchainCommand'] = spec?.cmd;
    out['fvmrc'] = fvmrc;
    out['usesFvm'] = usesFvm;
    if (fvmrc && usesFvm) {
      out['fvmNote'] = 'fvm picks the SDK version from .fvmrc in the project root (cwd of every gate)';
    }
    if (spec == null) {
      issues.add('toolchain "$toolchainName" is not defined in machine.yaml toolchains');
    }
    final gates = <String, Object?>{};
    for (final e in stack.gates.entries) {
      try {
        final r = resolveCommand(e.value, projectRoot: projectRoot);
        gates[e.key] = {'template': e.value, 'command': r.command};
      } on UnknownToolchainException catch (error) {
        gates[e.key] = {'template': e.value, 'error': error.message};
        issues.add('gate ${e.key}: ${error.message}');
      }
    }
    out['gates'] = gates;
    if (spec != null) {
      final v = await version(toolchainName, projectRoot);
      out['version'] = v?.toJson();
      if (v != null && !v.ok) {
        issues.add('versionCmd of "$toolchainName" failed (exit ${v.exitCode})');
      }
      if (stack.manifest == 'pubspec.yaml') {
        final sdk = checkSdk(readPubspecSdkConstraint(projectRoot), v?.version);
        out['sdk'] = sdk.toJson();
        if (sdk.satisfied == false) issues.add(sdk.message);
      }
    }
    out['issues'] = issues;
    return out;
  }
}
