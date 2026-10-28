import 'dart:io';
import 'dart:math' as math;

import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_upper/gantry_platform_upper.dart';
import 'package:ohlhof_software_ai_core/workspace.dart' show ShellRunner;

/// Severity of one doctor row.
enum DoctorLevel {
  /// Fine.
  ok('OK'),

  /// Worth a look, not blocking.
  warn('WARN'),

  /// Broken; doctor exits 1.
  fail('FAIL'),

  /// Information only.
  info('INFO');

  const DoctorLevel(this.label);

  /// Table label.
  final String label;
}

/// One doctor finding.
class DoctorRow {
  /// Creates a row.
  const DoctorRow(this.level, this.check, this.detail);

  /// Severity.
  final DoctorLevel level;

  /// What was checked (`git`, `workspace/project`, ...).
  final String check;

  /// The finding.
  final String detail;

  @override
  String toString() => '${level.label} $check: $detail';
}

/// All rows of one doctor pass.
class DoctorReport {
  /// Creates a report.
  DoctorReport(List<DoctorRow> rows) : rows = List.unmodifiable(rows);

  /// The rows in check order.
  final List<DoctorRow> rows;

  /// True when any row failed.
  bool get hasFail => rows.any((r) => r.level == DoctorLevel.fail);

  /// The OK/WARN/FAIL/INFO table.
  String format() {
    final width = math.min(40, rows.fold<int>(5, (m, r) => math.max(m, r.check.length)));
    final sb = StringBuffer()..writeln('${'LEVEL'.padRight(5)}  ${'CHECK'.padRight(width)}  DETAIL');
    for (final r in rows) {
      final lines = r.detail.split('\n');
      sb.writeln('${r.level.label.padRight(5)}  ${r.check.padRight(width)}  ${lines.first}');
      for (final extra in lines.skip(1)) {
        sb.writeln('${''.padRight(5)}  ${''.padRight(width)}  $extra');
      }
    }
    final fails = rows.where((r) => r.level == DoctorLevel.fail).length;
    final warns = rows.where((r) => r.level == DoctorLevel.warn).length;
    sb.writeln();
    sb.write('$fails FAIL, $warns WARN, ${rows.length} checks');
    return sb.toString();
  }
}

/// A structural manifest problem: key path plus message.
class ManifestProblem {
  /// Creates a problem.
  const ManifestProblem(this.keyPath, this.message);

  /// Key path inside the manifest ('' for the document).
  final String keyPath;

  /// What is wrong.
  final String message;

  @override
  String toString() => keyPath.isEmpty ? message : '$keyPath: $message';
}

const List<String> _pubspecDepKeys = ['dependencies', 'dev_dependencies', 'dependency_overrides'];
const List<String> _packageJsonDepKeys = ['dependencies', 'devDependencies', 'peerDependencies'];

/// Gate levels doctor --gates reports as INFO when a stack lacks them.
const List<String> kDoctorExpectedGateLevels = ['static', 'unit'];

/// Order in which doctor --gates runs the known gate levels (others follow sorted).
const List<String> kDoctorGateOrder = ['static', 'unit', 'build'];

/// Gate levels doctor --gates never runs (slow, need devices).
const Set<String> kDoctorSkippedGateLevels = {'integration'};

/// Max failing test names listed in one doctor row.
const int kDoctorMaxListedFailures = 20;

/// Max rest-unit paths listed in one doctor --units row.
const int kDoctorMaxListedRestFiles = 50;

/// The marker a doctor --units row carries for a unit declared review: false (gated, never sent to a review mapper).
const String kDoctorReviewSkipMarker = 'review: false (not reviewed)';

/// Structural checks of a pubspec.yaml (YAML syntax errors with line info).
List<ManifestProblem> checkPubspec(String content) {
  final issues = <ValidationIssue>[];
  final doc = loadYamlString(content, 'pubspec.yaml', issues);
  if (issues.isNotEmpty) return [for (final i in issues) ManifestProblem('', i.message)];
  if (doc is! Map) return [ManifestProblem('', 'must be a map, got ${describeType(doc)}')];
  final out = <ManifestProblem>[];
  final name = doc['name'];
  if (name is! String || name.trim().isEmpty) {
    out.add(ManifestProblem('name', 'must be a non-empty string, got ${describeType(name)}'));
  }
  if (doc.containsKey('environment') && doc['environment'] != null) {
    final env = doc['environment'];
    if (env is! Map) {
      out.add(ManifestProblem('environment', 'must be a map, got ${describeType(env)}'));
    } else if (env.containsKey('sdk') && env['sdk'] is! String) {
      out.add(
        ManifestProblem('environment.sdk', 'must be a string like "^3.5.0", got ${describeType(env['sdk'])}'),
      );
    }
  }
  for (final key in _pubspecDepKeys) {
    final value = doc[key];
    if (value == null) continue;
    if (value is! Map) {
      out.add(ManifestProblem(key, 'must be a map of package -> version, got ${describeType(value)}'));
      continue;
    }
    for (final e in value.entries) {
      final v = e.value;
      if (v == null || v is String || v is Map) continue;
      out.add(
        ManifestProblem('$key.${e.key}', 'must be a version string, null or a map, got ${describeType(v)}'),
      );
    }
  }
  return out;
}

/// Structural checks of a package.json (JSON syntax errors with line info).
List<ManifestProblem> checkPackageJson(String content) {
  final issues = <ValidationIssue>[];
  final doc = loadJsonString(content, 'package.json', issues);
  if (issues.isNotEmpty) return [for (final i in issues) ManifestProblem('', i.message)];
  if (doc is! Map) return [ManifestProblem('', 'must be an object, got ${describeType(doc)}')];
  final out = <ManifestProblem>[];
  if (doc.containsKey('name') && doc['name'] is! String) {
    out.add(ManifestProblem('name', 'must be a string, got ${describeType(doc['name'])}'));
  }
  for (final key in _packageJsonDepKeys) {
    final value = doc[key];
    if (value == null) continue;
    if (value is! Map) {
      out.add(ManifestProblem(key, 'must be an object of package -> version, got ${describeType(value)}'));
      continue;
    }
    for (final e in value.entries) {
      if (e.value is! String) {
        out.add(ManifestProblem('$key.${e.key}', 'must be a version string, got ${describeType(e.value)}'));
      }
    }
  }
  return out;
}

/// Structural checks of [fileName] by its basename (unknown files pass).
List<ManifestProblem> checkManifest(String fileName, String content) {
  final base = fileName.replaceAll('\\', '/').split('/').last.toLowerCase();
  if (base == 'pubspec.yaml') return checkPubspec(content);
  if (base == 'package.json') return checkPackageJson(content);
  return const [];
}

/// Built-in stacks overridden by `<configRoot>/stacks/<stack>.stack.yaml`.
Map<String, StackProfile> loadStackProfiles(String configRoot, List<ValidationIssue> issues) {
  final stacks = builtinStacks();
  final dir = Directory('$configRoot/stacks');
  if (!dir.existsSync()) return stacks;
  const suffix = '.stack.yaml';
  final files = dir.listSync().whereType<File>().where((f) => f.path.endsWith(suffix)).toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  for (final f in files) {
    final path = f.path.replaceAll('\\', '/');
    final stem = path.substring(path.lastIndexOf('/') + 1, path.length - suffix.length);
    final map = loadConfigMap(path, issues);
    if (map == null) continue;
    final profile = StackProfile.fromMap(map, path, issues);
    if (profile == null) continue;
    if (profile.stack != stem) {
      issues.add(ValidationIssue.error(path, 'stack', 'must match the file name "$stem"'));
      continue;
    }
    stacks[stem] = profile;
  }
  return stacks;
}

/// The gate levels doctor --gates runs for [stack]: every defined level
/// except integration, known levels first (static, unit, build), then the
/// rest sorted.
List<String> doctorGateLevels(StackProfile stack) {
  final defined = stack.gates.keys.where((l) => !kDoctorSkippedGateLevels.contains(l)).toSet();
  final known = [for (final l in kDoctorGateOrder) if (defined.contains(l)) l];
  final rest = defined.where((l) => !kDoctorGateOrder.contains(l)).toList()..sort();
  return [...known, ...rest];
}

/// The doctor --units rows of one project: per review unit (declared order, `rest` last) the file count, the
/// estimated tokens of its files in full at [charsPerToken] and the [budgetTokens] flag, then the rest files when
/// units are declared and one FAIL row per overlap; uses the shared membership function only. Per unit it also
/// reports the estimated review mapper input (unit in full, surface of the other units - barrel surfaces for
/// single-package units via the shared `renderOtherUnitsSurface` - prompt allowance) and WARN above
/// [reviewWarnTokens]. Units declared `review: false` are marked with `kDoctorReviewSkipMarker` and never warn on
/// budget or review input (they get no mapper call).
List<DoctorRow> doctorUnitRows({
  required String check,
  required ProjectSpec project,
  required List<SourceFile> files,
  required double charsPerToken,
  required int budgetTokens,
  int reviewWarnTokens = kDefaultReviewWarnTokens,
}) {
  final byRel = <String, SourceFile>{for (final f in files) normalizeRelPath(f.relPath): f};
  final membership = computeUnitMembership(project, byRel.keys);
  final specs = <String, ReviewUnitSpec>{for (final u in project.units) u.name: u};
  final ratio = effectiveCharsPerToken(charsPerToken);
  final surfaceMap = SurfaceExtractor.buildMap(files);
  final unitFiles = <String, List<String>>{};
  for (final unit in membership.unitNames) {
    final prefixed = <String>[];
    for (final p in membership.filesOf(unit)) {
      final f = byRel[normalizeRelPath(p)];
      if (f != null) prefixed.add(normalizeRelPath(f.path));
    }
    unitFiles[unit] = prefixed;
  }
  final rows = <DoctorRow>[];
  for (final unit in membership.unitNames) {
    final paths = membership.filesOf(unit);
    final label = '$check/$unit';
    final skipReview = specs[unit]?.review == false;
    if (paths.isEmpty && membership.declared) {
      if (unit != kRestUnitName) {
        rows.add(
          DoctorRow(
            DoctorLevel.info,
            label,
            skipReview
                ? '0 files (no file matches its paths); $kDoctorReviewSkipMarker'
                : '0 files (no file matches its paths)',
          ),
        );
      }
      continue;
    }
    var tokens = 0;
    var unitChars = 0;
    final unitPaths = <String>{};
    for (final p in paths) {
      final f = byRel[normalizeRelPath(p)];
      if (f == null) continue;
      tokens += estimateTokensForChars(f.content.length + f.path.length, charsPerToken: ratio);
      unitChars += f.content.length;
      unitPaths.add(normalizeRelPath(f.path));
    }
    final surfaceChars = membership.declared
        ? renderOtherUnitsSurface(
            map: surfaceMap,
            files: files,
            unitPaths: unitPaths,
            otherUnits: {
              for (final e in unitFiles.entries)
                if (e.key != unit && e.value.isNotEmpty) e.key: e.value,
            },
          ).chars
        : surfaceMap.render(excludePaths: unitPaths).length;
    final estimate = estimateReviewInputTokens(
      unitChars: unitChars,
      surfaceChars: surfaceChars,
      charsPerToken: ratio,
    );
    final unitTokens = estimateTokensForChars(unitChars, charsPerToken: ratio);
    final surfaceTokens = estimateTokensForChars(surfaceChars, charsPerToken: ratio);
    final over = tokens > budgetTokens;
    final warnInput = !skipReview && estimate > reviewWarnTokens;
    final level = !skipReview && (over || warnInput) ? DoctorLevel.warn : DoctorLevel.ok;
    rows.add(
      DoctorRow(
        level,
        label,
        '${paths.length} files in full, ~$tokens tokens at $ratio chars/token, budget $budgetTokens: '
        '${over ? 'EXCEEDS reviewBudgetTokens' : 'within budget'}'
        '; review input ~$estimate tokens (unit $unitTokens + surface $surfaceTokens + prompt '
        '$kReviewPromptAllowanceTokens)${warnInput ? ' WARN > $reviewWarnTokens' : ''}'
        '${skipReview ? '; $kDoctorReviewSkipMarker' : ''}',
      ),
    );
  }
  if (membership.declared) {
    final rest = [...membership.filesOf(kRestUnitName)]..sort();
    if (rest.isNotEmpty) {
      final shown = rest.take(kDoctorMaxListedRestFiles).join(', ');
      final more = rest.length - kDoctorMaxListedRestFiles;
      rows.add(DoctorRow(DoctorLevel.info, '$check/rest files', more > 0 ? '$shown ... +$more more' : shown));
    }
  }
  for (final o in membership.overlaps) {
    rows.add(DoctorRow(DoctorLevel.fail, '$check/units', '${o.path} matched by units ${o.first} and ${o.second}'));
  }
  return rows;
}

/// A project whose manifest is valid and whose throwaway worktree exists.
class _PreparedProject {
  const _PreparedProject({
    required this.check,
    required this.project,
    required this.stack,
    required this.handle,
    required this.worktree,
    required this.manifest,
  });

  final String check;
  final ProjectSpec project;
  final StackProfile stack;
  final RepoHandle handle;
  final String worktree;
  final String manifest;
}

typedef _Add = void Function(DoctorLevel level, String check, String detail);

/// Checks the machine and every workspace project: git/pgrep, provider
/// keys (names only), toolchains, runners, then per project reachability,
/// MANIFEST STRUCTURE FIRST, detect files and toolchain vs SDK constraint.
class Doctor {
  Doctor._({
    required this.configRoot,
    required this.machine,
    required this.home,
    required this.shell,
    required this.environment,
    required this.toolchains,
    required this.git,
    required this.repoCache,
    required this.stacks,
    required this.stackIssues,
  });

  /// Creates a doctor; [environment] defaults to the process environment.
  factory Doctor({
    required String configRoot,
    required MachineConfig machine,
    required String home,
    ShellRunner shell = const ShellRunner(),
    Map<String, String>? environment,
    Map<String, StackProfile>? stacks,
  }) {
    final env = environment ?? Platform.environment;
    final issues = <ValidationIssue>[];
    final toolchains = ToolchainResolver(machine, shell: shell, parentEnvironment: env);
    final git = GitClient(shell, toolchains.buildEnvironment());
    return Doctor._(
      configRoot: configRoot,
      machine: machine,
      home: home,
      shell: shell,
      environment: env,
      toolchains: toolchains,
      git: git,
      repoCache: RepoCache(home: home, git: git),
      stacks: stacks ?? loadStackProfiles(configRoot, issues),
      stackIssues: issues,
    );
  }

  /// Config root.
  final String configRoot;

  /// Machine config.
  final MachineConfig machine;

  /// Gantry home (clones live in `home/repos`).
  final String home;

  /// Process runner.
  final ShellRunner shell;

  /// Environment the provider key names are checked in.
  final Map<String, String> environment;

  /// Toolchain resolver.
  final ToolchainResolver toolchains;

  /// Git client.
  final GitClient git;

  /// Clone cache.
  final RepoCache repoCache;

  /// Stack profiles.
  final Map<String, StackProfile> stacks;

  /// Issues of the stack override files.
  final List<ValidationIssue> stackIssues;

  /// Runs all checks; [workspace] limits to one workspace, [gates] also
  /// runs every gate level except integration in a throwaway worktree
  /// (red unit gates are WARN with the failing test names, env is FAIL),
  /// [units] adds the review unit rows per project (files, estimated tokens,
  /// budget flag, review input estimate, rest files, overlaps).
  Future<DoctorReport> run({String? workspace, bool gates = false, bool units = false}) async {
    final rows = <DoctorRow>[];
    void add(DoctorLevel level, String check, String detail) => rows.add(DoctorRow(level, check, detail));
    for (final i in stackIssues) {
      add(i.isError ? DoctorLevel.fail : DoctorLevel.warn, 'stacks', i.toString());
    }
    await _globalChecks(add);
    for (final file in _workspaceFiles(workspace, add)) {
      await _checkWorkspace(file, gates, units, add);
    }
    return DoctorReport(rows);
  }

  Future<String?> _which(String name, Map<String, String> env) async {
    final r = await shell.run(
      'command -v $name',
      workingDirectory: Directory.systemTemp.path,
      environment: env,
      timeout: const Duration(seconds: 15),
    );
    final out = r.output.trim();
    return r.isSuccess && out.isNotEmpty ? out.split('\n').first : null;
  }

  Future<void> _globalChecks(_Add add) async {
    final env = toolchains.buildEnvironment();
    final gitVersion = await git.version();
    add(
      gitVersion.isSuccess ? DoctorLevel.ok : DoctorLevel.fail,
      'git',
      gitVersion.isSuccess
          ? gitVersion.output.trim().split('\n').first
          : 'git not found on PATH ${env['PATH']} - clones, worktrees and merges need git',
    );
    final pgrep = await _which('pgrep', env);
    add(
      pgrep != null ? DoctorLevel.ok : DoctorLevel.fail,
      'pgrep',
      pgrep ?? 'not found - process-tree kill (cancel, timeouts) depends on pgrep; install procps',
    );
    final setsid = await _which('setsid', env);
    add(
      DoctorLevel.info,
      'setsid',
      setsid == null
          ? 'not present (optional Linux extra, not required)'
          : 'present at $setsid (optional extra)',
    );
    for (final p in machine.providers.values) {
      final set = (environment[p.keyEnv] ?? '').trim().isNotEmpty;
      add(
        set ? DoctorLevel.ok : DoctorLevel.warn,
        'provider ${p.id}',
        set ? '${p.keyEnv} is set' : '${p.keyEnv} is not set - provider "${p.id}" cannot authenticate',
      );
    }
    for (final t in machine.toolchains.values) {
      final cmd = t.versionCmd;
      if (cmd == null) {
        add(DoctorLevel.info, 'toolchain ${t.name}', '${t.cmd} (no versionCmd configured)');
        continue;
      }
      final r = await shell.run(
        cmd,
        workingDirectory: Directory.current.path,
        environment: env,
        timeout: const Duration(minutes: 2),
      );
      final version = r.isSuccess ? ToolchainResolver.parseVersion(r.output) : null;
      add(
        r.isSuccess ? DoctorLevel.ok : DoctorLevel.warn,
        'toolchain ${t.name}',
        r.isSuccess
            ? '${t.cmd} -> ${version ?? r.tail(lines: 1)}'
            : '`$cmd` failed (exit ${r.exitCode}): ${r.tail(lines: 3, chars: 400)}',
      );
    }
    for (final r in machine.runners.values) {
      if (r.kind == 'local') {
        add(DoctorLevel.ok, 'runner ${r.id}', 'local runner available');
      } else if (r.kind == 'codemagic') {
        final token = r.tokenEnv;
        final set = token != null && (environment[token] ?? '').trim().isNotEmpty;
        add(
          set ? DoctorLevel.ok : DoctorLevel.warn,
          'runner ${r.id}',
          set ? 'codemagic: $token is set' : 'codemagic: ${token ?? '(no tokenEnv)'} is not set',
        );
      } else {
        add(DoctorLevel.info, 'runner ${r.id}', 'kind ${r.kind}');
      }
    }
  }

  List<String> _workspaceFiles(String? workspace, _Add add) {
    final root = '$configRoot/workspaces';
    if (workspace != null) {
      final file = '$root/$workspace/workspace.yaml';
      if (!File(file).existsSync()) {
        add(DoctorLevel.fail, 'workspace $workspace', 'not found: $file');
        return const [];
      }
      return [file];
    }
    final dir = Directory(root);
    if (!dir.existsSync()) {
      add(DoctorLevel.warn, 'workspaces', 'no workspaces folder at $root');
      return const [];
    }
    final out = [
      for (final d in dir.listSync().whereType<Directory>())
        if (File('${d.path}/workspace.yaml').existsSync()) '${d.path}/workspace.yaml',
    ]..sort();
    if (out.isEmpty) add(DoctorLevel.warn, 'workspaces', 'no workspace.yaml below $root');
    return out;
  }

  Future<void> _checkWorkspace(String file, bool gates, bool units, _Add add) async {
    final issues = <ValidationIssue>[];
    final map = loadConfigMap(file, issues);
    final ws = map == null ? null : WorkspaceConfig.fromMap(map, file, issues);
    final errors = issues.where((i) => i.isError).toList();
    final label = ws?.name ?? file;
    for (final e in errors.take(5)) {
      add(DoctorLevel.fail, 'workspace $label', e.toString());
    }
    if (ws == null) return;
    add(DoctorLevel.ok, 'workspace ${ws.name}', '${ws.projects.length} project(s)');

    // One temp root per workspace: all worktrees are siblings, exactly like
    // runs/<id>/ws/<project>, so `path: ../<project>` dependencies resolve.
    final tmp = await Directory.systemTemp.createTemp('gantry_doctor_');
    final prepared = <_PreparedProject>[];
    try {
      for (final p in ws.projects) {
        final ready = await _prepareProject(ws, p, tmp.path, add);
        if (ready != null) prepared.add(ready);
      }
      if (units) {
        for (final r in prepared) {
          _unitRows(ws, r, add);
        }
      }
      for (final r in prepared) {
        await _checkToolchainAndGate(r, gates, add);
      }
    } finally {
      for (final r in prepared) {
        await git.worktreeRemove(r.handle.dir, r.worktree);
      }
      try {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      } catch (_) {
        // Temp leftovers are harmless.
      }
    }
  }

  /// Reads the snapshot files of the prepared project the review would see and adds its unit rows.
  void _unitRows(WorkspaceConfig ws, _PreparedProject r, _Add add) {
    final name = r.project.name;
    try {
      final single = WorkspaceConfig(
        file: ws.file,
        name: ws.name,
        projects: [r.project],
        edges: ws.edges,
        seams: ws.seams,
        knowledge: ws.knowledge,
        manualFiles: ws.manualFiles,
      );
      final reader = SnapshotReader(workspace: single, stacks: stacks, projectRoot: (_) => r.worktree);
      final files = [
        for (final f in reader.read().files)
          if (f.project == name) f,
      ];
      for (final row in doctorUnitRows(
        check: r.check,
        project: r.project,
        files: files,
        charsPerToken: machine.limits.charsPerToken,
        budgetTokens: machine.limits.reviewBudgetTokens,
        reviewWarnTokens: machine.limits.reviewWarnTokens,
      )) {
        add(row.level, row.check, row.detail);
      }
    } catch (error) {
      add(DoctorLevel.warn, '${r.check}/units', 'review units could not be read: $error');
    }
  }

  /// Reachability, target branch, manifest structure (first), detect files
  /// and the sibling worktree; null when the project cannot be checked further.
  Future<_PreparedProject?> _prepareProject(
    WorkspaceConfig ws,
    ProjectSpec p,
    String tmpRoot,
    _Add add,
  ) async {
    final check = '${ws.name}/${p.name}';
    try {
      await git.lsRemote(p.repo);
      add(DoctorLevel.ok, check, 'repo reachable: ${p.repo}');
    } catch (error) {
      add(DoctorLevel.fail, check, 'repo not reachable: ${p.repo} ($error)');
      return null;
    }
    final RepoHandle handle;
    try {
      handle = await repoCache.ensure(p);
    } catch (error) {
      add(DoctorLevel.fail, check, 'clone/fetch failed: $error');
      return null;
    }
    add(
      DoctorLevel.ok,
      check,
      'target branch: ${handle.targetBranch} (${handle.branchFromOverride ? 'workspace branch: override' : 'remote HEAD'})',
    );
    final stack = stacks[p.stack];
    if (stack == null) {
      add(DoctorLevel.fail, check, 'unknown stack "${p.stack}"');
      return null;
    }

    final content = await git.showFile(handle.dir, handle.baseRef, stack.manifest);
    if (content == null) {
      add(DoctorLevel.fail, check, 'manifest ${p.name}/${stack.manifest}: missing on ${handle.baseRef}');
      add(DoctorLevel.info, check, 'skipped: manifest invalid');
      return null;
    }
    final problems = checkManifest(stack.manifest, content);
    if (problems.isNotEmpty) {
      for (final problem in problems) {
        add(DoctorLevel.fail, check, 'manifest ${p.name}/${stack.manifest}: $problem');
      }
      add(DoctorLevel.info, check, 'skipped: manifest invalid');
      return null;
    }
    add(DoctorLevel.ok, check, 'manifest ${stack.manifest} parses');

    for (final f in stack.detect) {
      final present = await git.showFile(handle.dir, handle.baseRef, f) != null;
      add(
        present ? DoctorLevel.ok : DoctorLevel.warn,
        check,
        'detect file $f ${present ? 'present' : 'missing'} for stack ${stack.stack}',
      );
    }

    final wt = '$tmpRoot/${p.name}';
    try {
      await git.worktreeAdd(handle.dir, wt, baseRef: handle.baseRef, detach: true);
    } catch (error) {
      add(DoctorLevel.fail, check, 'throwaway worktree failed: $error');
      return null;
    }
    return _PreparedProject(
      check: check,
      project: p,
      stack: stack,
      handle: handle,
      worktree: wt,
      manifest: content,
    );
  }

  /// Toolchain version vs. manifest SDK, plus the optional gates; runs
  /// after ALL sibling worktrees of the workspace exist.
  Future<void> _checkToolchainAndGate(_PreparedProject r, bool gates, _Add add) async {
    final check = r.check;
    final stack = r.stack;
    try {
      final spec = machine.toolchains[stack.toolchain];
      if (spec == null) {
        add(
          DoctorLevel.fail,
          check,
          'toolchain "${stack.toolchain}" is not defined in machine.yaml toolchains',
        );
      } else {
        final version = await toolchains.version(stack.toolchain, r.worktree);
        if (version == null) {
          add(DoctorLevel.info, check, 'toolchain ${stack.toolchain}: no versionCmd configured');
        } else if (!version.ok) {
          add(
            DoctorLevel.fail,
            check,
            'toolchain ${stack.toolchain}: `${version.command}` failed (exit ${version.exitCode})',
          );
        } else if (stack.manifest == 'pubspec.yaml') {
          final sdk = ToolchainResolver.checkSdk(
            ToolchainResolver.sdkConstraintOf(r.manifest),
            version.version,
          );
          final level = switch (sdk.satisfied) {
            true => DoctorLevel.ok,
            false => DoctorLevel.fail,
            null => DoctorLevel.info,
          };
          add(level, check, 'toolchain ${stack.toolchain}: ${sdk.message}');
        } else {
          add(DoctorLevel.ok, check, 'toolchain ${stack.toolchain}: ${version.version ?? 'version unknown'}');
        }
      }
      if (gates) await _runGates(check, r.project.name, stack, r.worktree, add);
    } catch (error) {
      add(DoctorLevel.fail, check, 'toolchain/gate check failed: $error');
    }
  }

  /// INFO rows for missing expected levels, then every defined level
  /// except integration in the throwaway worktree.
  Future<void> _runGates(String check, String project, StackProfile stack, String wt, _Add add) async {
    for (final level in kDoctorExpectedGateLevels) {
      if (!stack.hasGate(level)) add(DoctorLevel.info, check, 'stack ${stack.stack} has no $level gate');
    }
    for (final level in doctorGateLevels(stack)) {
      await _runGate(check, project, stack, level, wt, add);
    }
  }

  static String _signatureLine(Signature s) {
    if (s.tool == 'test' && s.code == 'test_failure') return '${s.file}: ${s.message}';
    if (s.tool == 'test' && s.code == 'load_error') return '${s.file}: ${s.message}';
    final file = s.file.isEmpty ? '' : '${s.file} ';
    return '$file[${s.code}] ${s.message}';
  }

  /// Runs one gate level and judges it with GateOutputParser + envReasonOf:
  /// env is FAIL, a red unit gate is WARN with the failing tests, other red
  /// levels are FAIL, a pass is OK.
  Future<void> _runGate(
    String check,
    String project,
    StackProfile stack,
    String level,
    String wt,
    _Add add,
  ) async {
    final template = stack.gates[level]!;
    final String command;
    try {
      command = toolchains.resolveCommand(template, projectRoot: wt).command;
    } on UnknownToolchainException catch (error) {
      add(DoctorLevel.fail, check, '$level gate: ${error.message}');
      return;
    }
    final r = await shell.run(
      command,
      workingDirectory: wt,
      environment: toolchains.buildEnvironment(),
      timeout: machine.limits.commandTimeout,
    );
    final roots = <String>{wt};
    try {
      if (Directory(wt).existsSync()) roots.add(Directory(wt).resolveSymbolicLinksSync());
    } catch (_) {
      // Unresolvable roots are only a normalization aid.
    }
    final parsed = GateOutputParser.parse(r.output, exitCode: r.exitCode, project: project, roots: roots);
    final status = r.timedOut
        ? RunnerStatus.timeout
        : r.cancelled
        ? RunnerStatus.envFailure
        : r.isSuccess
        ? RunnerStatus.passed
        : RunnerStatus.failed;
    final envReason = envReasonOf(
      status: status,
      exitCode: r.exitCode,
      output: r.output,
      unparsed: parsed.unparsed,
      envPatterns: stack.envPatterns,
    );
    if (envReason != null) {
      add(
        DoctorLevel.fail,
        check,
        '$level gate environment failure ($envReason, exit ${r.exitCode}): $command\n'
        '${r.tail(lines: 15, chars: 2000)}',
      );
      return;
    }
    if (r.isSuccess) {
      add(DoctorLevel.ok, check, '$level gate passed: $command');
      return;
    }
    final sigs = parsed.signatures;
    if (level == 'unit') {
      final tests = sigs.where((s) => s.tool == 'test').toList();
      final listed = tests.isEmpty ? sigs : tests;
      final failing = tests.where((s) => s.code == 'test_failure' || s.code == 'load_error').length;
      final sb = StringBuffer(
        'unit gate red on the base commit (exit ${r.exitCode}, $failing failing test(s), not blocking): $command',
      );
      for (final s in listed.take(kDoctorMaxListedFailures)) {
        sb.write('\n- ${_signatureLine(s)}');
      }
      if (listed.length > kDoctorMaxListedFailures) {
        sb.write('\n- ... ${listed.length - kDoctorMaxListedFailures} more');
      }
      add(DoctorLevel.warn, check, sb.toString());
      return;
    }
    add(
      DoctorLevel.fail,
      check,
      '$level gate failed (exit ${r.exitCode}, ${sigs.length} signature(s)): $command\n'
      '${r.tail(lines: 15, chars: 2000)}',
    );
  }
}
