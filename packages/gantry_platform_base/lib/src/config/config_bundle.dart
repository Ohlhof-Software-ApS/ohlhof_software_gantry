import 'dart:io';

import 'builtin_stacks.dart';
import 'machine_config.dart';
import 'plan_config.dart';
import 'run_config.dart';
import 'stack_profile.dart';
import 'validation.dart';
import 'workspace_config.dart';
import 'yaml_loader.dart';

/// Everything one run needs, loaded and cross-validated: machine,
/// workspace, stacks, run file and optional plan.
class ConfigBundle {
  /// The machine config.
  final MachineConfig machine;

  /// The workspace of the run.
  final WorkspaceConfig workspace;

  /// Stack id -> profile (built-ins overridden by `<config-root>/stacks`).
  final Map<String, StackProfile> stacks;

  /// The run file.
  final RunConfig run;

  /// The plan, when the run names one.
  final PlanConfig? plan;

  /// Absolute path of the run file.
  final String runFilePath;

  /// Absolute config root.
  final String configRoot;

  /// All issues of the load (warnings only, since errors throw).
  final ValidationResult validation;

  const ConfigBundle._({
    required this.machine,
    required this.workspace,
    required this.stacks,
    required this.run,
    required this.plan,
    required this.runFilePath,
    required this.configRoot,
    required this.validation,
  });

  /// The stack profile of [project], or null.
  StackProfile? stackFor(ProjectSpec project) => stacks[project.stack];

  /// Loads and validates the bundle; throws [ConfigException] on errors.
  ///
  /// Machine file: [machineFile] ?? env `GANTRY_MACHINE` ??
  /// `<configRoot>/machine/machine.yaml`. [environment] defaults to the
  /// process environment (tests inject their own).
  static Future<ConfigBundle> load({
    required String configRoot,
    required String runFile,
    String? machineFile,
    Map<String, String>? environment,
  }) async {
    final a = _assemble(
      configRoot: configRoot,
      runFile: runFile,
      machineFile: machineFile,
      environment: environment,
    );
    final bundle = a.bundle;
    if (bundle == null || a.result.hasErrors) throw ConfigException(a.result.issues);
    return bundle;
  }

  /// Validates without throwing and returns every issue (the path
  /// `gantry validate` uses, including the decision coverage check).
  static Future<ValidationResult> validateOnly({
    required String configRoot,
    required String runFile,
    String? machineFile,
    Map<String, String>? environment,
  }) async {
    return _assemble(
      configRoot: configRoot,
      runFile: runFile,
      machineFile: machineFile,
      environment: environment,
    ).result;
  }

  static ({ConfigBundle? bundle, ValidationResult result}) _assemble({
    required String configRoot,
    required String runFile,
    String? machineFile,
    Map<String, String>? environment,
  }) {
    final env = environment ?? Platform.environment;
    final issues = <ValidationIssue>[];
    final root = _absolute(configRoot);
    final runPath = _absolute(runFile);
    if (!Directory(root).existsSync()) {
      issues.add(ValidationIssue.error(root, '', 'config root does not exist'));
    }

    final envMachine = (env['GANTRY_MACHINE'] ?? '').trim();
    final machinePath = _absolute(
      machineFile ?? (envMachine.isNotEmpty ? envMachine : _join(root, 'machine/machine.yaml')),
    );
    final machineMap = loadConfigMap(machinePath, issues);
    final machine = machineMap == null ? null : MachineConfig.fromMap(machineMap, machinePath, issues);

    final runMap = loadConfigMap(runPath, issues);
    final run = runMap == null ? null : RunConfig.fromMap(runMap, runPath, issues);

    WorkspaceConfig? workspace;
    if (run != null) {
      final workspacePath = _join(root, 'workspaces/${run.workspace}/workspace.yaml');
      final workspaceMap = loadConfigMap(workspacePath, issues);
      workspace = workspaceMap == null ? null : WorkspaceConfig.fromMap(workspaceMap, workspacePath, issues);
    }

    final stacks = _loadStacks(root, issues);

    PlanConfig? plan;
    final planRel = run?.planPath;
    if (planRel != null) {
      final planPath = _absolute(_join(_dirname(runPath), planRel));
      final planMap = loadConfigMap(planPath, issues);
      plan = planMap == null ? null : PlanConfig.fromMap(planMap, planPath, issues);
    }

    _crossCheck(
      machine: machine,
      workspace: workspace,
      stacks: stacks,
      run: run,
      plan: plan,
      env: env,
      issues: issues,
    );

    ConfigBundle? bundle;
    if (machine != null && workspace != null && run != null && (planRel == null || plan != null)) {
      bundle = ConfigBundle._(
        machine: machine,
        workspace: workspace,
        stacks: Map.unmodifiable(stacks),
        run: run,
        plan: plan,
        runFilePath: runPath,
        configRoot: root,
        validation: ValidationResult(issues),
      );
    } else if (!issues.any((i) => i.isError)) {
      issues.add(ValidationIssue.error(runPath, '', 'config bundle is incomplete'));
    }
    return (bundle: bundle, result: ValidationResult(issues));
  }

  static Map<String, StackProfile> _loadStacks(String root, List<ValidationIssue> issues) {
    final stacks = builtinStacks();
    final dir = Directory(_join(root, 'stacks'));
    if (!dir.existsSync()) return stacks;
    const suffix = '.stack.yaml';
    final files = dir.listSync().whereType<File>().where((f) => f.path.endsWith(suffix)).toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    for (final f in files) {
      final path = f.path.replaceAll('\\', '/');
      final name = path.substring(path.lastIndexOf('/') + 1);
      final stem = name.substring(0, name.length - suffix.length);
      final map = loadConfigMap(path, issues);
      if (map == null) continue;
      final profile = StackProfile.fromMap(map, path, issues);
      if (profile == null) continue;
      if (profile.stack != stem) {
        issues.add(
          ValidationIssue.error(path, 'stack', 'must match the file name "$stem" (got "${profile.stack}")'),
        );
        continue;
      }
      stacks[stem] = profile;
    }
    return stacks;
  }
}

String _sorted(Iterable<String> values) {
  final list = values.toList()..sort();
  return list.isEmpty ? '(none)' : list.join(', ');
}

String _firstSegment(String path) {
  final p = path.replaceAll('\\', '/').trim();
  final idx = p.indexOf('/');
  return idx == -1 ? p : p.substring(0, idx);
}

void _crossCheck({
  required MachineConfig? machine,
  required WorkspaceConfig? workspace,
  required Map<String, StackProfile> stacks,
  required RunConfig? run,
  required PlanConfig? plan,
  required Map<String, String> env,
  required List<ValidationIssue> issues,
}) {
  void err(String file, String keyPath, String message) =>
      issues.add(ValidationIssue.error(file, keyPath, message));
  void warn(String file, String keyPath, String message) =>
      issues.add(ValidationIssue.warning(file, keyPath, message));

  Set<String> levelsOf(ProjectSpec p) => stacks[p.stack]?.gateLevels ?? <String>{};

  void checkProjectPath(String file, String keyPath, String path, String what) {
    if (workspace == null) return;
    final first = _firstSegment(path);
    if (!workspace.projectNames.contains(first)) {
      err(
        file,
        keyPath,
        '$what "$path" must start with a known project (projects: ${_sorted(workspace.projectNames)})',
      );
    }
  }

  if (workspace != null) {
    final wf = workspace.file;
    for (final p in workspace.projects) {
      final stack = stacks[p.stack];
      if (stack == null) {
        err(
          wf,
          '${p.keyPath}.stack',
          'unknown stack "${p.stack}" (known: ${_sorted(stacks.keys)}; add <config-root>/stacks/${p.stack}.stack.yaml for a custom one)',
        );
      }
      for (final e in p.runners.entries) {
        final kp = '${p.keyPath}.runners.${e.key}';
        if (stack != null && !stack.hasGate(e.key)) {
          err(
            wf,
            kp,
            'gate level "${e.key}" is not defined by stack "${p.stack}" (levels: ${_sorted(stack.gateLevels)})',
          );
        }
        if (machine != null && !machine.runners.containsKey(e.value)) {
          err(wf, kp, 'unknown runner "${e.value}" (machine runners: ${_sorted(machine.runners.keys)})');
        }
      }
    }
    for (final e in workspace.edges) {
      if (workspace.project(e.from) == null) err(wf, '${e.keyPath}.from', 'unknown project "${e.from}"');
      if (workspace.project(e.to) == null) err(wf, '${e.keyPath}.to', 'unknown project "${e.to}"');
    }
    for (final seam in workspace.seams) {
      for (var j = 0; j < seam.paths.length; j++) {
        checkProjectPath(wf, '${seam.keyPath}[$j]', seam.paths[j], 'seam path');
      }
    }
    for (var i = 0; i < workspace.knowledge.length; i++) {
      checkProjectPath(wf, 'knowledge[$i]', workspace.knowledge[i], 'knowledge file');
    }
  }

  if (run != null) {
    final rf = run.file;
    if (machine != null) {
      for (final route in run.routing.values) {
        if (!machine.providers.containsKey(route.providerId)) {
          err(
            rf,
            'routing.${route.role}',
            'unknown provider "${route.providerId}" (machine providers: ${_sorted(machine.providers.keys)})',
          );
        }
      }
      for (final e in run.fallback.entries) {
        for (final route in e.value) {
          if (!machine.providers.containsKey(route.providerId)) {
            err(
              rf,
              'routing.fallback.${e.key}',
              'fallback route ${route.label}: provider "${route.providerId}" is not defined in machine.yaml '
                  '(machine providers: ${_sorted(machine.providers.keys)})',
            );
          }
        }
      }
    }
    if (workspace != null && workspace.name != run.workspace) {
      warn(
        rf,
        'workspace',
        'workspace file declares name "${workspace.name}" but the run names "${run.workspace}"',
      );
    }

    final allLevels = workspace?.projects.expand(levelsOf).toSet();
    void checkLevel(String keyPath, String level) {
      if (allLevels == null || allLevels.contains(level)) return;
      err(
        rf,
        keyPath,
        'unknown gate level "$level" (no workspace project stack defines it; known: ${_sorted(allLevels)})',
      );
    }

    for (final step in run.steps) {
      switch (step) {
        case InvestigateSpec s:
          for (var j = 0; j < s.scope.length; j++) {
            checkProjectPath(rf, '${s.keyPath}.scope[$j]', s.scope[j], 'investigate scope');
          }
        case CaptureSpec s:
          if (machine != null && !machine.runners.containsKey(s.runner)) {
            err(
              rf,
              '${s.keyPath}.runner',
              'unknown runner "${s.runner}" (machine runners: ${_sorted(machine.runners.keys)})',
            );
          }
          warn(rf, '${s.keyPath}.command', 'command needs consent (--accept-commands): ${s.command}');
        case ImplementSpec s:
          for (var k = 0; k < s.perWpGates.length; k++) {
            checkLevel('${s.keyPath}.perWpGates[$k]', s.perWpGates[k]);
          }
        case GateSpec s:
          for (var k = 0; k < s.levels.length; k++) {
            checkLevel('${s.keyPath}.levels[$k]', s.levels[k]);
          }
          if (workspace != null) {
            for (final x in s.extra) {
              final project = workspace.project(x.project);
              if (project == null) {
                err(
                  rf,
                  '${x.keyPath}.project',
                  'unknown project "${x.project}" (projects: ${_sorted(workspace.projectNames)})',
                );
                continue;
              }
              final stack = stacks[project.stack];
              if (stack != null && !stack.hasGate(x.gate)) {
                err(
                  rf,
                  '${x.keyPath}.gate',
                  'gate level "${x.gate}" is not defined by stack "${project.stack}" (levels: ${_sorted(stack.gateLevels)})',
                );
              }
            }
          }
        case TriageSpec() || ReviewSpec() || ReportSpec():
          break;
      }
    }
    for (var i = 0; i < run.commands.length; i++) {
      warn(rf, 'commands[$i]', 'command needs consent (--accept-commands): ${run.commands[i]}');
    }
    for (final k in run.knowledge) {
      checkProjectPath(rf, k.keyPath, k.file, 'knowledge file');
    }
  }

  if (plan != null && workspace != null) {
    final pf = plan.file;
    for (final wp in plan.workPackages) {
      for (var j = 0; j < wp.files.length; j++) {
        _checkPlanPath(wp.files[j], '${wp.keyPath}.files[$j]', workspace, pf, issues);
      }
      for (var j = 0; j < wp.hubFiles.length; j++) {
        _checkPlanPath(wp.hubFiles[j], '${wp.keyPath}.hubFiles[$j]', workspace, pf, issues);
      }
      for (var k = 0; k < wp.acceptance.length; k++) {
        final a = wp.acceptance[k];
        if (!a.isTest || a.project.isEmpty || a.command.isEmpty) continue;
        final kp = '${wp.keyPath}.acceptance[$k]';
        final project = workspace.project(a.project);
        if (project == null) {
          err(
            pf,
            '$kp.project',
            'unknown project "${a.project}" (projects: ${_sorted(workspace.projectNames)})',
          );
          continue;
        }
        final stack = stacks[project.stack];
        if (stack != null && !stack.hasGate(a.command)) {
          err(
            pf,
            '$kp.command',
            'gate level "${a.command}" is not defined by stack "${project.stack}" (levels: ${_sorted(stack.gateLevels)}); '
                'plans name gate levels only - commands come from stack profiles, never from model output',
          );
        }
      }
    }
  }

  if (plan != null && run != null) {
    PlanConfig.validateDecisionCoverage(plan, run.decisions, issues);
  }

  if (machine != null) {
    final used = run == null
        ? machine.providers.keys.toSet()
        : {
            ...run.routing.values.map((r) => r.providerId),
            for (final routes in run.fallback.values)
              for (final r in routes) r.providerId,
          };
    for (final id in used) {
      final provider = machine.providers[id];
      if (provider == null) continue;
      if ((env[provider.keyEnv] ?? '').trim().isEmpty) {
        warn(
          machine.file,
          'providers.$id.keyEnv',
          'environment variable ${provider.keyEnv} is not set - provider "$id" cannot authenticate',
        );
      }
    }
  }
}

void _checkPlanPath(
  String raw,
  String keyPath,
  WorkspaceConfig workspace,
  String file,
  List<ValidationIssue> issues,
) {
  void err(String message) => issues.add(ValidationIssue.error(file, keyPath, message));
  var p = raw.replaceAll('\\', '/').trim();
  while (p.startsWith('./')) {
    p = p.substring(2);
  }
  final segments = p.split('/');
  if (p.startsWith('/') ||
      RegExp(r'^[A-Za-z]:/').hasMatch(p) ||
      segments.any((s) => s.isEmpty || s == '.' || s == '..')) {
    err('"$raw" must be a clean project-prefixed relative path (no absolute paths, no "." or ".." segments)');
    return;
  }
  final project = workspace.project(segments.first);
  if (project == null || segments.length < 2) {
    err('"$raw" must start with "<project>/" (projects: ${_sorted(workspace.projectNames)})');
    return;
  }
  final rel = segments.sublist(1).join('/');
  if (project.writeScopes.isEmpty) {
    err('"$raw" cannot be written: project "${project.name}" has no write scopes');
    return;
  }
  if (!project.isWritable(rel)) {
    err(
      '"$raw" is outside the write scopes of project "${project.name}" (write: ${project.writeScopes.join(', ')})',
    );
    return;
  }
  if (workspace.isManualFile(p)) {
    err('"${segments.last}" is a manual file (read-only for writes; changes become manual tasks)');
  }
}

bool _isAbsolute(String p) => p.startsWith('/') || RegExp(r'^[A-Za-z]:/').hasMatch(p);

String _join(String base, String rel) {
  final r = rel.replaceAll('\\', '/').trim();
  if (_isAbsolute(r)) return r;
  var b = base.replaceAll('\\', '/');
  while (b.length > 1 && b.endsWith('/')) {
    b = b.substring(0, b.length - 1);
  }
  return '$b/$r';
}

String _dirname(String path) {
  final p = path.replaceAll('\\', '/');
  final idx = p.lastIndexOf('/');
  if (idx < 0) return '.';
  if (idx == 0) return '/';
  return p.substring(0, idx);
}

String _absolute(String path) => _collapse(_join(Directory.current.path, path.trim()));

String _collapse(String path) {
  final absolute = path.startsWith('/');
  final out = <String>[];
  for (final seg in path.split('/')) {
    if (seg.isEmpty || seg == '.') continue;
    if (seg == '..') {
      if (out.isNotEmpty && out.last != '..') {
        out.removeLast();
      } else if (!absolute) {
        out.add('..');
      }
      continue;
    }
    out.add(seg);
  }
  final joined = out.join('/');
  if (absolute) return '/$joined';
  return joined.isEmpty ? '.' : joined;
}
