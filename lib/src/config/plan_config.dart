import 'validation.dart';

String _s(Object? v) => v == null || v is Map || v is List ? '' : '$v'.trim();

List<String> _sl(Object? v) {
  if (v is String) return v.trim().isEmpty ? <String>[] : <String>[v.trim()];
  if (v is! List) return <String>[];
  return [
    for (final e in v)
      if (_s(e).isNotEmpty) _s(e),
  ];
}

int _i(Object? v, int fallback) {
  if (v is num) return v.toInt();
  return int.tryParse(_s(v)) ?? fallback;
}

/// One assumption of a Shaper work plan.
class PlanAssumption {
  /// `a1`, `a2`, ...
  final String id;

  /// The assumption.
  final String text;

  /// The planner's recommendation.
  final String recommendation;

  /// open | confirmed | adjusted.
  final String status;

  /// Frank's answer.
  final String userNote;

  /// Creates an assumption.
  const PlanAssumption({
    required this.id,
    required this.text,
    this.recommendation = '',
    this.status = 'open',
    this.userNote = '',
  });

  /// Tolerant parse; [position] gives the `a{n}` fallback id.
  factory PlanAssumption.fromMap(Map<String, dynamic> m, int position) {
    final id = _s(m['id']);
    final status = _s(m['status']).toLowerCase();
    return PlanAssumption(
      id: id.isEmpty ? 'a${position + 1}' : id,
      text: _s(m['text']),
      recommendation: _s(m['recommendation']),
      status: status.isEmpty ? 'open' : status,
      userNote: _s(m['userNote']),
    );
  }
}

/// One acceptance check of a work package.
class PlanAcceptance {
  /// test (runs a gate level) | code (checked by reading code).
  final String kind;

  /// Project of a test check.
  final String project;

  /// Gate level of a test check (plans never carry shell commands).
  final String command;

  /// Human-readable criterion.
  final String text;

  /// Creates an acceptance check.
  const PlanAcceptance({required this.kind, this.project = '', this.command = '', this.text = ''});

  /// True for test checks.
  bool get isTest => kind == 'test';
}

/// One work package of a Shaper work plan.
class PlanWorkPackage {
  /// 1-based execution index.
  final int index;

  /// Title.
  final String title;

  /// One-line goal.
  final String goal;

  /// Verifiable deliverable.
  final String deliverable;

  /// Owned files (project-prefixed).
  final List<String> files;

  /// Hub files touched additively (project-prefixed).
  final List<String> hubFiles;

  /// Self-contained executor instructions.
  final String details;

  /// Parked manual tasks.
  final List<String> manualTasks;

  /// Acceptance checks.
  final List<PlanAcceptance> acceptance;

  /// Position in the source file's `workPackages` list.
  final int sourcePosition;

  /// Decision ids (plan or run decisions) this package covers.
  final List<String> covers;

  /// Creates a work package.
  const PlanWorkPackage({
    required this.index,
    required this.title,
    this.goal = '',
    this.deliverable = '',
    this.files = const [],
    this.hubFiles = const [],
    this.details = '',
    this.manualTasks = const [],
    this.acceptance = const [],
    this.sourcePosition = 0,
    this.covers = const [],
  });

  /// `workPackages[i]` in the source file.
  String get keyPath => 'workPackages[$sourcePosition]';

  /// Every file the package writes (owned + hub).
  List<String> get writtenFiles => [...files, ...hubFiles];

  /// A copy with another [index].
  PlanWorkPackage withIndex(int index) => PlanWorkPackage(
    index: index,
    title: title,
    goal: goal,
    deliverable: deliverable,
    files: files,
    hubFiles: hubFiles,
    details: details,
    manualTasks: manualTasks,
    acceptance: acceptance,
    sourcePosition: sourcePosition,
    covers: covers,
  );

  /// Tolerant parse of `workPackages[position]`.
  static PlanWorkPackage fromMap(Map<String, dynamic> m, String file, int position, List<ValidationIssue> issues) {
    final keyPath = 'workPackages[$position]';
    final acceptance = <PlanAcceptance>[];
    final rawAcceptance = m['acceptance'];
    if (rawAcceptance is List) {
      for (var k = 0; k < rawAcceptance.length; k++) {
        final item = rawAcceptance[k];
        final kp = '$keyPath.acceptance[$k]';
        if (item is String && item.trim().isNotEmpty) {
          acceptance.add(PlanAcceptance(kind: 'code', text: item.trim()));
          continue;
        }
        if (item is! Map) {
          issues.add(ValidationIssue.warning(file, kp, 'ignored: acceptance entries are maps {kind, project, command, text}'));
          continue;
        }
        var kind = _s(item['kind']).toLowerCase();
        if (kind != 'test' && kind != 'code') {
          if (kind.isNotEmpty) {
            issues.add(ValidationIssue.warning(file, '$kp.kind', 'unknown kind "$kind" (test | code) - treated as code'));
          }
          kind = 'code';
        }
        final a = PlanAcceptance(
          kind: kind,
          project: _s(item['project']),
          command: _s(item['command']),
          text: _s(item['text']),
        );
        if (a.isTest && a.project.isEmpty) {
          issues.add(ValidationIssue.error(file, '$kp.project', 'kind test requires the project whose gate runs'));
        }
        if (a.isTest && a.command.isEmpty) {
          issues.add(ValidationIssue.error(file, '$kp.command', "kind test requires command (a gate level of the project's stack)"));
        }
        acceptance.add(a);
      }
    }
    return PlanWorkPackage(
      index: _i(m['index'], position + 1),
      title: _s(m['title']),
      goal: _s(m['goal']),
      deliverable: _s(m['deliverable']),
      files: List.unmodifiable(_sl(m['files'])),
      hubFiles: List.unmodifiable(_sl(m['hubFiles'])),
      details: m['details'] is String ? (m['details'] as String).trim() : '',
      manualTasks: List.unmodifiable(_sl(m['manualTasks'])),
      acceptance: List.unmodifiable(acceptance),
      sourcePosition: position,
      covers: List.unmodifiable(_sl(m['covers'])),
    );
  }
}

/// A Shaper work plan (JSON), parsed tolerantly like the Shaper helpers.
class PlanConfig {
  /// The file this plan was loaded from.
  final String file;

  /// Plan name.
  final String name;

  /// Goal markdown.
  final String goal;

  /// The value moment.
  final String valueMoment;

  /// The core risk.
  final String coreRisk;

  /// Assumptions.
  final List<PlanAssumption> assumptions;

  /// Work packages sorted by index.
  final List<PlanWorkPackage> workPackages;

  /// Binding numbered decisions of the plan (optional, ids unique).
  final List<RunDecision> decisions;

  /// Creates a plan.
  const PlanConfig({
    required this.file,
    required this.name,
    this.goal = '',
    this.valueMoment = '',
    this.coreRisk = '',
    this.assumptions = const [],
    this.workPackages = const [],
    this.decisions = const [],
  });

  /// The work package with [index], or null.
  PlanWorkPackage? workPackage(int index) {
    for (final wp in workPackages) {
      if (wp.index == index) return wp;
    }
    return null;
  }

  /// Checks the per-WP `covers` of [plan] against the plan decisions and
  /// [runDecisions]: an id known in neither is an error, a deliverable
  /// decision no work package covers is a warning; constraints are exempt
  /// (covering one is accepted silently).
  static void validateDecisionCoverage(
    PlanConfig plan,
    List<RunDecision> runDecisions,
    List<ValidationIssue> issues,
  ) {
    final all = <RunDecision>[];
    final known = <String>{};
    for (final d in [...plan.decisions, ...runDecisions]) {
      if (known.add(d.id)) all.add(d);
    }
    final covered = <String>{};
    for (final wp in plan.workPackages) {
      for (var k = 0; k < wp.covers.length; k++) {
        final id = wp.covers[k];
        if (!known.contains(id)) {
          issues.add(
            ValidationIssue.error(
              plan.file,
              '${wp.keyPath}.covers[$k]',
              'unknown decision id "$id" (known: ${known.isEmpty ? '(none)' : (known.toList()..sort()).join(', ')})',
            ),
          );
          continue;
        }
        covered.add(id);
      }
    }
    for (final d in all) {
      if (d.isConstraint || covered.contains(d.id)) continue;
      issues.add(ValidationIssue.warning(plan.file, 'decisions', 'decision "${d.id}" is covered by no work package'));
    }
  }

  /// Tolerant parse: titleless work packages are dropped, duplicate or
  /// non-positive indexes are renumbered in list order (both with warnings).
  static PlanConfig fromMap(Map<String, dynamic> map, String file, List<ValidationIssue> issues) {
    checkFormatVersion(map, file, issues, optional: true);
    final name = _s(map['name']);
    if (name.isEmpty) issues.add(ValidationIssue.warning(file, 'name', 'plan has no name'));

    final assumptions = <PlanAssumption>[];
    final rawAssumptions = map['assumptions'];
    if (rawAssumptions is List) {
      for (var i = 0; i < rawAssumptions.length; i++) {
        final item = rawAssumptions[i];
        if (item is! Map) continue;
        final a = PlanAssumption.fromMap(item.map((k, v) => MapEntry(k.toString(), v)), i);
        if (a.text.isNotEmpty) assumptions.add(a);
      }
    }

    final decisions = parseDecisionList(FieldReader(map, file, '', issues), 'decisions', source: 'plan');

    var wps = <PlanWorkPackage>[];
    final rawWps = map['workPackages'];
    if (rawWps != null && rawWps is! List) {
      issues.add(ValidationIssue.error(file, 'workPackages', 'must be a list, got ${describeType(rawWps)}'));
    } else if (rawWps is List) {
      for (var i = 0; i < rawWps.length; i++) {
        final item = rawWps[i];
        if (item is! Map) {
          issues.add(ValidationIssue.warning(file, 'workPackages[$i]', 'dropped: not a map'));
          continue;
        }
        final wp = PlanWorkPackage.fromMap(item.map((k, v) => MapEntry(k.toString(), v)), file, i, issues);
        if (wp.title.isEmpty) {
          issues.add(ValidationIssue.warning(file, 'workPackages[$i]', 'dropped: work package without title'));
          continue;
        }
        wps.add(wp);
      }
    }

    final seen = <int>{};
    final broken = wps.any((wp) => wp.index < 1 || !seen.add(wp.index));
    if (broken) {
      issues.add(ValidationIssue.warning(file, 'workPackages', 'duplicate or non-positive indexes - renumbered 1..n in list order'));
      wps = [for (var i = 0; i < wps.length; i++) wps[i].withIndex(i + 1)];
    } else {
      wps.sort((a, b) => a.index.compareTo(b.index));
    }

    return PlanConfig(
      file: file,
      name: name,
      goal: m(map['goal']),
      valueMoment: _s(map['valueMoment']),
      coreRisk: _s(map['coreRisk']),
      assumptions: List.unmodifiable(assumptions),
      workPackages: List.unmodifiable(wps),
      decisions: List.unmodifiable(decisions),
    );
  }

  /// Multi-line text field, trimmed ('' for non-strings).
  static String m(Object? v) => v is String ? v.trim() : _s(v);
}
