import '../context/surface_map.dart' show firstPathSegment, normalizeRelPath;
import 'glob.dart' show globToRegExp;
import 'validation.dart';
import 'workspace_config.dart';

/// The implicit unit of files matched by no declared unit.
const String kRestUnitName = 'rest';

/// The single implicit unit of a project without declared units.
const String kWholeProjectUnitName = 'all';

final Map<String, RegExp> _globCache = <String, RegExp>{};

RegExp _globRegExp(String glob) => _globCache.putIfAbsent(glob, () => globToRegExp(glob));

/// One declared review unit of a project: a name and the globs (relative to the repo root) of its files.
class ReviewUnitSpec {
  /// Creates a unit spec.
  const ReviewUnitSpec({required this.name, required this.paths, this.keyPath = '', this.review = true});

  /// The unit name (simple-name rule).
  final String name;

  /// The globs of the unit, trimmed, relative to the repo root.
  final List<String> paths;

  /// Key path of the unit in the workspace file (`projects[0].units[1]`).
  final String keyPath;

  /// False when the unit is gated but never reviewed (`review: false`).
  final bool review;

  /// True when any glob matches the project-relative [relPath].
  bool matches(String relPath) {
    final p = normalizeRelPath(relPath);
    if (p.isEmpty) return false;
    return paths.any((g) => _globRegExp(g).hasMatch(p));
  }

  /// Parses the `units` list of a project at [keyPath]; invalid items are dropped with issues, valid ones are returned in declaration order.
  static List<ReviewUnitSpec> parseList(
    Object? raw, {
    required String file,
    required String keyPath,
    required List<ValidationIssue> issues,
  }) {
    if (raw == null) return const <ReviewUnitSpec>[];
    if (raw is! List) {
      issues.add(ValidationIssue.error(file, keyPath, 'must be a list of {name, paths}, got ${describeType(raw)}'));
      return const <ReviewUnitSpec>[];
    }
    final out = <ReviewUnitSpec>[];
    final names = <String>{};
    final globOwner = <String, String>{};
    for (var i = 0; i < raw.length; i++) {
      final itemPath = '$keyPath[$i]';
      final map = asStringMap(raw[i], file, itemPath, issues, expected: 'a map {name, paths}');
      if (map == null) continue;
      final r = FieldReader(map, file, itemPath, issues);
      r.warnUnknownKeys(const ['name', 'paths', 'review']);
      final name = r.str('name', required: true);
      var valid = name != null;
      if (name != null) {
        if (!kSimpleNamePattern.hasMatch(name)) {
          r.error('name', '"$name" is not a valid unit name (letters, digits, _ . -)');
          valid = false;
        } else if (name == kRestUnitName || name == kWholeProjectUnitName) {
          r.error('name', 'unit name "$name" is reserved');
          valid = false;
        } else if (!names.add(name)) {
          r.error('name', 'duplicate unit name "$name"');
          valid = false;
        }
      }
      var review = true;
      if (map.containsKey('review')) {
        final rawReview = map['review'];
        if (rawReview is bool) {
          review = rawReview;
        } else if (rawReview != null) {
          r.error('review', 'review must be true or false');
        }
      }
      final rawGlobs = r.stringList('paths', required: true);
      if (rawGlobs.isEmpty && map['paths'] != null) {
        r.error('paths', 'must contain at least one glob');
        valid = false;
      }
      final globs = <String>[];
      for (final g in rawGlobs) {
        if (g.startsWith('/') || g.contains('\\') || g.split('/').contains('..')) {
          r.error('paths', 'glob "$g" must be relative to the repo root (no leading /, no .., no backslash)');
          valid = false;
          continue;
        }
        if (globs.contains(g)) continue;
        globs.add(g);
        if (name != null && valid) {
          final other = globOwner[g];
          if (other != null && other != name) {
            r.error('paths', 'glob "$g" is declared by units "$other" and "$name"');
            valid = false;
          } else {
            globOwner[g] = name;
          }
        }
      }
      if (!valid || name == null || globs.isEmpty) continue;
      out.add(ReviewUnitSpec(name: name, paths: List.unmodifiable(globs), keyPath: itemPath, review: review));
    }
    return out;
  }
}

/// A file matched by two declared units.
class UnitOverlap {
  /// Creates an overlap record.
  const UnitOverlap({required this.path, required this.first, required this.second});

  /// The file matched by both units.
  final String path;

  /// The first matching unit in declaration order.
  final String first;

  /// The further matching unit.
  final String second;

  /// `file 'path' is matched by units 'first' and 'second'`.
  String get message => "file '$path' is matched by units '$first' and '$second'";

  /// The overlap as a validation error anchored at [file] and [keyPath].
  ValidationIssue toIssue(String file, String keyPath) => ValidationIssue.error(file, keyPath, message);
}

/// The unit membership of a set of files of one project.
class UnitMembership {
  /// Creates a membership result.
  const UnitMembership({
    required this.project,
    required this.declared,
    required this.files,
    this.overlaps = const <UnitOverlap>[],
  });

  /// The project name.
  final String project;

  /// True when the project declares units.
  final bool declared;

  /// Unit name to its sorted paths: declared units in order (empty included), then `rest` when non-empty; `all` without declared units.
  final Map<String, List<String>> files;

  /// Files matched by more than one unit (a hard error for consumers).
  final List<UnitOverlap> overlaps;

  /// The unit names in order.
  List<String> get unitNames => files.keys.toList(growable: false);

  /// The paths of [unit] (empty when unknown).
  List<String> filesOf(String unit) => files[unit] ?? const <String>[];

  /// The unit [path] belongs to, or null when the path is not part of the result.
  String? unitOf(String path) {
    final p = normalizeRelPath(path);
    for (final e in files.entries) {
      if (e.value.contains(p)) return e.key;
    }
    return null;
  }

  /// True when at least one file is matched by two units.
  bool get hasOverlaps => overlaps.isNotEmpty;

  /// The files of the implicit rest unit.
  List<String> get restFiles => filesOf(kRestUnitName);

  /// One validation error per overlap.
  List<ValidationIssue> issues(String file, String keyPath) => [for (final o in overlaps) o.toIssue(file, keyPath)];
}

/// The one shared membership function: assigns [paths] of [project] to its declared units, the implicit `rest` unit or (without units) the single implicit `all` unit; with [prefixed] only `project/...` paths are considered and kept with their prefix.
UnitMembership computeUnitMembership(ProjectSpec project, Iterable<String> paths, {bool prefixed = false}) {
  final declared = project.hasUnits;
  final buckets = <String, Set<String>>{
    if (declared)
      for (final u in project.units) u.name: <String>{}
    else
      kWholeProjectUnitName: <String>{},
  };
  final rest = <String>{};
  final overlaps = <UnitOverlap>[];
  final seen = <String>{};
  for (final raw in paths) {
    final full = normalizeRelPath(raw);
    if (full.isEmpty) continue;
    String rel;
    if (prefixed) {
      if (!full.contains('/') || firstPathSegment(full) != project.name) continue;
      rel = full.substring(project.name.length + 1);
    } else {
      rel = full;
    }
    if (rel.isEmpty || !seen.add(full)) continue;
    if (!declared) {
      buckets[kWholeProjectUnitName]!.add(full);
      continue;
    }
    final matched = [
      for (final u in project.units)
        if (u.matches(rel)) u.name,
    ];
    if (matched.isEmpty) {
      rest.add(full);
      continue;
    }
    buckets[matched.first]!.add(full);
    for (final other in matched.skip(1)) {
      overlaps.add(UnitOverlap(path: full, first: matched.first, second: other));
    }
  }
  final files = <String, List<String>>{
    for (final e in buckets.entries) e.key: List.unmodifiable(e.value.toList()..sort()),
    if (rest.isNotEmpty) kRestUnitName: List.unmodifiable(rest.toList()..sort()),
  };
  return UnitMembership(
    project: project.name,
    declared: declared,
    files: Map.unmodifiable(files),
    overlaps: List.unmodifiable(overlaps),
  );
}
