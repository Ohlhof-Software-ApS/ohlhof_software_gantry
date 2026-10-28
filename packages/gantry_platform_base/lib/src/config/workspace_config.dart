import '../context/surface_map.dart';
import 'glob.dart';
import 'review_units.dart';
import 'validation.dart';

/// Kinds of a workspace edge.
const List<String> kEdgeKinds = ['path', 'http_contract', 'other'];

/// Codemagic app binding of a project.
class CodemagicSpec {
  /// Codemagic application id.
  final String appId;

  /// Workflow id to trigger.
  final String workflow;

  /// Creates a codemagic spec.
  const CodemagicSpec({required this.appId, required this.workflow});
}

/// One repository of a workspace.
class ProjectSpec {
  /// Project name (first path segment in plans, scopes and knowledge).
  final String name;

  /// Git URL or absolute local path.
  final String repo;

  /// Optional branch override; null = the remote default branch, resolved
  /// at runtime from origin/HEAD (never an assumed master).
  final String? branch;

  /// Stack id.
  final String stack;

  /// Project-relative write scopes (`lib`, `test`, ...).
  final List<String> writeScopes;

  /// Gate level -> runner id (unlisted levels run on `local`).
  final Map<String, String> runners;

  /// Codemagic binding (optional).
  final CodemagicSpec? codemagic;

  /// Key path of this project in the workspace file (`projects[0]`).
  final String keyPath;

  /// Declared review units (empty = one implicit unit covering the project).
  final List<ReviewUnitSpec> units;

  /// Path globs, relative to the repo root, of the files that form the project's HTTP/API contract; empty means not declared.
  final List<String> apiSurface;

  /// Creates a project spec.
  const ProjectSpec({
    required this.name,
    required this.repo,
    this.branch,
    required this.stack,
    this.writeScopes = const [],
    this.runners = const {},
    this.codemagic,
    this.keyPath = '',
    this.units = const [],
    this.apiSurface = const [],
  });

  /// The runner id for gate [level].
  String runnerFor(String level) => runners[level] ?? 'local';

  /// True when [repo] is an absolute local path.
  bool get isLocalRepo => repo.startsWith('/');

  /// True when the project declares review units.
  bool get hasUnits => units.isNotEmpty;

  /// True when the project declares an API surface.
  bool get hasApiSurface => apiSurface.isNotEmpty;

  /// True when any project-relative path of [relPaths] matches any API surface glob.
  bool touchesApiSurface(Iterable<String> relPaths) {
    if (apiSurface.isEmpty) return false;
    final patterns = [for (final g in apiSurface) globToRegExp(g)];
    for (final raw in relPaths) {
      final p = normalizeRelPath(raw);
      if (p.isEmpty) continue;
      if (patterns.any((re) => re.hasMatch(p))) return true;
    }
    return false;
  }

  /// True when the project-relative [relPath] lies inside a write scope.
  bool isWritable(String relPath) => writeScopes.any((s) => relPath == s || relPath.startsWith('$s/'));

  /// The normalized scope of [raw], or null when unsafe (absolute, `..`,
  /// empty, whole project).
  static String? normalizeWriteScope(String raw) {
    var s = raw.replaceAll('\\', '/').trim();
    while (s.startsWith('./')) {
      s = s.substring(2);
    }
    while (s.endsWith('/')) {
      s = s.substring(0, s.length - 1);
    }
    if (s.isEmpty || s == '.' || s.startsWith('/') || s.contains('//')) return null;
    if (s.split('/').any((seg) => seg == '..' || seg == '.')) return null;
    return s;
  }

  static bool _isRepoRef(String repo) =>
      repo.startsWith('/') ||
      RegExp(r'^[A-Za-z][A-Za-z0-9+.-]*://').hasMatch(repo) ||
      RegExp(r'^[\w.-]+@[\w.-]+:').hasMatch(repo);

  static String? _branch(FieldReader r) {
    if (!r.data.containsKey('branch')) return null;
    final raw = r.data['branch'];
    const hint = 'omit `branch:` to use the remote default branch (origin/HEAD)';
    if (raw == null || raw is Map || raw is List || '$raw'.trim().isEmpty) {
      r.error('branch', 'must be a non-empty branch name when present - $hint');
      return null;
    }
    final value = '$raw';
    if (RegExp(r'\s').hasMatch(value) || value.contains('..')) {
      r.error('branch', 'invalid branch name "$value" (no whitespace, no "..")');
      return null;
    }
    return value;
  }

  static List<String> _apiSurface(FieldReader r) {
    if (!r.data.containsKey('apiSurface')) return const [];
    final raw = r.data['apiSurface'];
    if (raw == null) return const [];
    if (raw is! List) {
      r.error('apiSurface', 'must be a list of path globs relative to the repo root, got ${describeType(raw)}');
      return const [];
    }
    final out = <String>[];
    for (var i = 0; i < raw.length; i++) {
      final item = raw[i];
      if (item is! String) {
        r.issues.add(
          ValidationIssue.error(r.file, '${r.path('apiSurface')}[$i]', 'must be a path glob, got ${describeType(item)}'),
        );
        continue;
      }
      final t = item.trim();
      if (t.isNotEmpty && !out.contains(t)) out.add(t);
    }
    return out;
  }

  /// Parses one `projects[i]` item; null when unusable (issues recorded).
  static ProjectSpec? fromReader(FieldReader r) {
    r.warnUnknownKeys(const [
      'name',
      'repo',
      'branch',
      'stack',
      'scopes',
      'runners',
      'codemagic',
      'units',
      'apiSurface',
    ]);
    final name = r.str('name', required: true);
    final validName = name != null && kSimpleNamePattern.hasMatch(name);
    if (name != null && !validName) {
      r.error('name', '"$name" is not a valid project name (letters, digits, _ . -)');
    }
    final repo = r.str('repo', required: true);
    if (repo != null && !_isRepoRef(repo)) {
      r.error('repo', 'must be a git URL (https://..., ssh://..., git@host:path) or an absolute local path, got "$repo"');
    }
    final branch = _branch(r);
    final stack = r.str('stack', required: true);

    final writeScopes = <String>[];
    final scopes = r.child('scopes');
    if (scopes != null) {
      scopes.warnUnknownKeys(const ['write']);
      final raw = scopes.stringList('write');
      for (var i = 0; i < raw.length; i++) {
        final s = normalizeWriteScope(raw[i]);
        if (s == null) {
          r.issues.add(
            ValidationIssue.error(
              r.file,
              '${scopes.path('write')}[$i]',
              'invalid write scope "${raw[i]}" (project-relative folder, no "..", no whole-project scope)',
            ),
          );
        } else if (!writeScopes.contains(s)) {
          writeScopes.add(s);
        }
      }
    }
    if (writeScopes.isEmpty && validName) {
      r.warning('scopes', 'project "$name" has no write scopes - Gantry can read it but never write to it');
    }

    final runners = r.mapOf<String>('runners', (level, v, kp) {
      if (v is String && v.trim().isNotEmpty) return v.trim();
      r.issues.add(ValidationIssue.error(r.file, kp, 'must be a runner id, got ${describeType(v)}'));
      return null;
    });

    CodemagicSpec? codemagic;
    final cm = r.child('codemagic');
    if (cm != null) {
      cm.warnUnknownKeys(const ['appId', 'workflow']);
      final appId = cm.str('appId', required: true);
      final workflow = cm.str('workflow', required: true);
      if (appId != null && workflow != null) codemagic = CodemagicSpec(appId: appId, workflow: workflow);
    }

    final units = ReviewUnitSpec.parseList(
      r.data['units'],
      file: r.file,
      keyPath: r.path('units'),
      issues: r.issues,
    );

    final apiSurface = _apiSurface(r);

    if (!validName || repo == null || stack == null) return null;
    return ProjectSpec(
      name: name,
      repo: repo,
      branch: branch,
      stack: stack,
      writeScopes: List.unmodifiable(writeScopes),
      runners: Map.unmodifiable(runners),
      codemagic: codemagic,
      keyPath: r.pathPrefix,
      units: List.unmodifiable(units),
      apiSurface: List.unmodifiable(apiSurface),
    );
  }
}

/// A dependency between two projects: [from] depends on [to].
class WorkspaceEdge {
  /// The depending project.
  final String from;

  /// The project depended on.
  final String to;

  /// path | http_contract | other.
  final String kind;

  /// Files that carry the dependency (project-prefixed paths).
  final List<String> files;

  /// Key path in the workspace file (`edges[0]`).
  final String keyPath;

  /// Creates an edge.
  const WorkspaceEdge({
    required this.from,
    required this.to,
    this.kind = 'other',
    this.files = const [],
    this.keyPath = '',
  });

  /// Parses one `edges[i]` item.
  static WorkspaceEdge? fromReader(FieldReader r) {
    r.warnUnknownKeys(const ['from', 'to', 'kind', 'files']);
    final from = r.str('from', required: true);
    final to = r.str('to', required: true);
    final kind = r.oneOf('kind', kEdgeKinds, fallback: 'other') ?? 'other';
    final files = r.stringList('files');
    if (from == null || to == null) return null;
    return WorkspaceEdge(from: from, to: to, kind: kind, files: List.unmodifiable(files), keyPath: r.pathPrefix);
  }
}

/// A group of files across projects that must change together.
class WorkspaceSeam {
  /// Project-prefixed paths of the seam.
  final List<String> paths;

  /// Key path in the workspace file (`seams[0]`).
  final String keyPath;

  /// Creates a seam.
  const WorkspaceSeam({required this.paths, required this.keyPath});
}

/// `workspaces/<name>/workspace.yaml`: the repositories a run may touch.
class WorkspaceConfig {
  /// The file this config was loaded from.
  final String file;

  /// Workspace name.
  final String name;

  /// The projects.
  final List<ProjectSpec> projects;

  /// Dependencies between projects.
  final List<WorkspaceEdge> edges;

  /// Cross-project seams.
  final List<WorkspaceSeam> seams;

  /// Project-prefixed knowledge files every run sees.
  final List<String> knowledge;

  /// Basenames that are never written (manual files such as manifests).
  final List<String> manualFiles;

  /// Creates a workspace config.
  const WorkspaceConfig({
    required this.file,
    required this.name,
    this.projects = const [],
    this.edges = const [],
    this.seams = const [],
    this.knowledge = const [],
    this.manualFiles = const [],
  });

  /// The project named [name], or null.
  ProjectSpec? project(String name) {
    for (final p in projects) {
      if (p.name == name) return p;
    }
    return null;
  }

  /// All project names.
  Set<String> get projectNames => projects.map((p) => p.name).toSet();

  /// True when the basename of [path] is a manual file (case-insensitive).
  bool isManualFile(String path) {
    final base = path.replaceAll('\\', '/').split('/').last.toLowerCase();
    return manualFiles.any((m) => m.toLowerCase() == base);
  }

  /// Parses `workspace.yaml`; null when unusable (issues recorded).
  static WorkspaceConfig? fromMap(Map<String, dynamic> map, String file, List<ValidationIssue> issues) {
    checkFormatVersion(map, file, issues);
    final r = FieldReader(map, file, '', issues);
    r.warnUnknownKeys(const ['gantry', 'workspace', 'projects', 'edges', 'seams', 'knowledge', 'manualFiles']);
    final name = r.str('workspace', required: true);
    if (name != null && !kSimpleNamePattern.hasMatch(name)) {
      r.error('workspace', '"$name" is not a valid workspace name');
    }

    final projects = <ProjectSpec>[];
    final seen = <String>{};
    final rawProjects = map['projects'];
    if (rawProjects is List && rawProjects.isEmpty) {
      r.error('projects', 'must contain at least one project');
    }
    for (final pr in r.mapItems('projects', required: true)) {
      final p = ProjectSpec.fromReader(pr);
      if (p == null) continue;
      if (!seen.add(p.name)) {
        issues.add(ValidationIssue.error(file, '${pr.pathPrefix}.name', 'duplicate project name "${p.name}"'));
        continue;
      }
      projects.add(p);
    }

    final edges = <WorkspaceEdge>[];
    for (final er in r.mapItems('edges')) {
      final e = WorkspaceEdge.fromReader(er);
      if (e != null) edges.add(e);
    }

    final seams = <WorkspaceSeam>[];
    final rawSeams = r.list('seams') ?? const <dynamic>[];
    for (var i = 0; i < rawSeams.length; i++) {
      final item = rawSeams[i];
      final keyPath = 'seams[$i]';
      if (item is! List) {
        issues.add(ValidationIssue.error(file, keyPath, 'must be a list of project-prefixed paths'));
        continue;
      }
      final paths = [
        for (final p in item)
          if (p != null && p is! Map && p is! List && '$p'.trim().isNotEmpty) '$p'.trim(),
      ];
      if (paths.length < 2) {
        issues.add(ValidationIssue.warning(file, keyPath, 'a seam needs at least two paths to mean anything'));
      }
      seams.add(WorkspaceSeam(paths: List.unmodifiable(paths), keyPath: keyPath));
    }

    final knowledge = r.stringList('knowledge');
    final manualFiles = r.stringList('manualFiles');
    for (var k = 0; k < manualFiles.length; k++) {
      if (manualFiles[k].contains('/') || manualFiles[k].contains('\\')) {
        issues.add(ValidationIssue.error(file, 'manualFiles[$k]', 'must be a bare file name like pubspec.yaml'));
      }
    }

    if (name == null || !kSimpleNamePattern.hasMatch(name)) return null;
    return WorkspaceConfig(
      file: file,
      name: name,
      projects: List.unmodifiable(projects),
      edges: List.unmodifiable(edges),
      seams: List.unmodifiable(seams),
      knowledge: List.unmodifiable(knowledge),
      manualFiles: List.unmodifiable(manualFiles),
    );
  }
}
