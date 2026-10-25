import 'package:ohlhof_software_ai_core/call.dart' show StructuredCallPart;
import 'package:ohlhof_software_ai_core/schema.dart';

import '../../config/plan_config.dart';
import '../../config/run_config.dart' show kDefaultReviewFailOn;
import '../../config/validation.dart';
import '../../context/decision_block.dart';
import '../../context/surface_map.dart';
import '../implement/implement_parts.dart' show kGantryPreamble;
import 'citation_validator.dart';

/// Review severities; minors are logged only.
const List<String> kReviewSeverities = ['blocker', 'major', 'minor'];

/// Statuses of one row of the review coverage table.
const List<String> kReviewCoverageStatuses = ['covered', 'partial', 'uncovered'];

/// Trigger kinds of a finding: a realistic path produces it, or only a hypothetical one.
const List<String> kReviewTriggerKinds = ['reachable', 'hypothetical'];

/// Statuses of a prior follow-up in a re-review.
const List<String> kFollowUpStatuses = ['closed', 'open'];

/// Prefix of a unit mapper assumption about code it only saw as surface (unverified, never a fact).
const String kUnverifiedSurfacePrefix = '[unverified: surface only]';

/// The unit mapper instruction: findings that depend on surface-only code are listed as unverified assumptions instead of guessed.
const String kReviewSurfaceOnlyInstruction =
    'Surface-only rule: the code of the units seen only as surface and of the other projects is visible to you only as '
    'signatures in the SURFACE MAP. When a finding depends on code you only see as surface, do not guess and do not raise '
    'it as a finding. Instead list it in assumptionsAboutOtherModules, prefixed with $kUnverifiedSurfacePrefix, naming the '
    'unit or file you would need attached in full to verify it.';

/// The heading of the reducer block that lists the units reviewed separately and how to judge their seams.
const String kReviewUnitSeamsHeading = 'UNIT SEAMS';

String _s(Object? v) => v == null || v is Map || v is List ? '' : '$v'.trim();

List<String> _strings(Object? raw) => [
  if (raw is List)
    for (final x in raw)
      if (_s(x).isNotEmpty) _s(x),
];

List<String> _citations(Object? raw) {
  if (raw is List) return _strings(raw);
  final s = _s(raw);
  if (s.isEmpty) return const <String>[];
  return [
    for (final p in s.split(RegExp(r'[,;\n]')))
      if (p.trim().isNotEmpty) p.trim(),
  ];
}

String _oneLine(String s) => s.replaceAll(RegExp(r'\s+'), ' ').trim();

String _followUpKey(String title) =>
    _oneLine(title).toLowerCase().replaceFirst(RegExp(r'^\[(blocker|major)\]\s*'), '');

void _writeCoverDecisions(StringBuffer sb, String heading, List<RunDecision> decisions) {
  if (decisions.isEmpty) return;
  sb
    ..writeln()
    ..writeln('### $heading ###');
  for (final d in decisions) {
    sb.writeln('- [${d.id.trim()}] ${_oneLine(d.text)}');
  }
  sb.writeln('### END ###');
}

const String _kReviewMapInstructions = '''
$kGantryPreamble
[context]
This is the REVIEW step (map). The run is implemented and gated. You review ONE project of the workspace: every file of that project is attached in full, the other projects appear only in the SURFACE MAP. The prompt names the project and contains the run intent, the binding decisions, the plan overview, the diff of this project against its base commit, the gate results of this project, the dossier summary if there was one and my focus. After a fix round the prompt also contains a RE-REVIEW block with the prior follow-ups and the files the fix changed.
[/context]
[goal]
Tell me whether THIS project does what the intent, the plan and the binding decisions say - with path:line citations, not impressions - and write down every assumption you make about the other projects, so the reducer can check the seams.
[/goal]
[tasks]
Check, in this order:
1. Red gates first: a red gate in this project is a blocker finding.
2. The intent and the work packages as far as they live in this project: trace them through the code, do not assume.
3. Executor claims: the diff and the comments may contain words like "harmless", "temporary", "for the review stage", "not needed", "handled later", "covered elsewhere". Treat every such claim as unverified until you can cite the line that proves it; an unproven claim that hides a gap is a finding.
4. Real-runtime evidence: for every route, endpoint, screen or CLI command this change adds or alters, is there a test that exercises it the way it runs for real (the real route and handler wiring, not only a helper unit)? A changed route without such a test is a major finding naming the route.
5. Seams: every place this project talks to another project (HTTP calls, DTOs, events, imports from the surface map). For each write one line into assumptionsAboutOtherModules: "I assume <the other side> <does X>".
6. Consistency inside the project: dangling imports, calls to members the surface map does not show, duplicated helpers, obvious compile breakers.
7. Binding decisions: for every decision listed under DECISIONS TO REPORT ON, one decisionContributions entry - decisionId; contribution = what THIS project contributes to it ('nothing in this project' is a fine answer); citation = 'path:line' of the code that implements it ('' when none); test = 'path:line' of a test that exercises it the way it runs for real ('' when none). A safety check or assertion that can never fail is no contribution - say so. Same citation rule as for findings. Empty when the prompt lists no decisions.
8. Re-review (only with a RE-REVIEW block): check first whether each prior follow-up is fixed; new findings matter only where the fix changed code - findings in other files are kept as notes and never fail the review.
Every finding: severity blocker (breaks the intent, the build or a gate) | major (a promised piece is missing or wrong, I would notice) | minor (cosmetic - logged only, never fixed); text; path = the file; citation = 'path:line' or 'path:line-line' into a file attached in full to THIS call; triggerKind = reachable (a realistic path in this run's usage produces the bug: normal inputs, real callers, real configuration) or hypothetical (only an unusual caller, a misconfiguration or a scenario the intent does not cover would produce it); trigger = one line naming that realistic path. Gantry downgrades every blocker or major with triggerKind hypothetical or an empty trigger to minor. Gantry drops findings and citations that point at a file that is not attached in full or outside its lines - they are never acted on.
<important>No taste review: if it is not in the intent, the plan, the decisions or my focus, it is not a finding. Cite, do not impress. Do not judge the other projects - assume, and write the assumption down.</important>
[/tasks]
[output]
findings => severity, text, path, citation, triggerKind, trigger;
assumptionsAboutOtherModules => one sentence each;
decisionContributions => decisionId, contribution, citation, test; empty when no decisions are listed;
summary => short markdown;
[/output]
''';

const String _kReviewReduceInstructions = '''
$kGantryPreamble
[context]
This is the REVIEW step (reduce). Every touched project was reviewed by a mapper that saw only its own project in full. The prompt contains all mapper outputs (findings and decision contributions whose citations Gantry already validated, assumptions about the other modules), the workspace seams, the final gate results, the run intent, the binding decisions and the plan overview. After a fix round it also contains a RE-REVIEW block with the prior follow-ups and the files the fix changed. No code is attached - your job is the picture the mappers could not see.
[/context]
[goal]
The verdict on the whole change: do the projects fit together at the seams, is the intent reachable, is every binding decision really covered - plus the follow-up work packages for the real gaps and the lessons worth keeping.
[/goal]
[tasks]
1. Gates first: a red final gate means NOT PASSED, whatever else checks out - Gantry enforces this regardless of your answer.
2. Seams: cross-check the assumption lists against each other and against the workspace seams. An assumption one mapper makes that the other project contradicts is a seam conflict - one line each in seamConflicts, naming both sides.
3. Intent: reachable end to end across the projects given the findings and the seams? Trace it.
4. Findings: merge the blockers and majors, drop duplicates, keep the paths. Minors go into the verdict only. A blocker or major needs a realistic trigger; Gantry already downgraded the hypothetical ones.
5. Coverage: one coverage row per decision listed under DECISIONS TO COVER (none listed: an empty list). Merge the mappers' decision contributions across the projects: status covered (implemented AND a test exercises it), partial (implemented but no test exercises it, or only part of it is implemented), uncovered (nothing implements it, or the only 'implementation' is a safety assertion or check that can never fail). evidence = the path:line citations from the mapper contributions that prove it (Gantry validates them; a covered row without a valid citation becomes partial); note = one sentence.
6. Re-review (only with a RE-REVIEW block): one followUpStatus row per prior follow-up - title verbatim, status closed (the mappers' evidence shows it is fixed) or open, evidence one sentence. New blockers and majors count only when their citation lies in a file the fix changed; Gantry turns everything else into notes outside failOn. Without such a block followUpStatus is an empty list.
verdict (markdown): findings by severity, seam conflicts, coverage, the intent traced, what is fine.
passed = 1 unless a final gate is red, a blocker is open, a seam conflict is open or the intent is not reachable end to end. Majors and coverage do not need to lower it: Gantry applies the run's failOn severities and the coverage table itself (an uncovered decision always fails, a partial one counts as a major finding).
followUpWorkPackages: only for blockers, majors and coverage gaps, title prefixed [blocker] or [major] (a coverage gap is [major]); self-contained details, exact '<project>/...' paths inside the write scopes (never manifests), hub files, manual tasks. Gantry drops every follow-up without such a prefix and all follow-ups when no blocker/major finding, no seam conflict and no coverage gap exists. An empty list is a fine answer.
manualTasksToVerify: manual steps I must have done for this to work (env vars, assets, migrations).
lessonCandidates: 0-5 durable one-sentence lessons for the workspace knowledge (a convention that was violated, a trap that cost a fix round) - no run-specific detail.
<important>Judge from the mappers' evidence; a claim without a citation is not established. No taste review. Minors never become follow-ups.</important>
[/tasks]
[output]
verdict => markdown;
passed => 1 or 0;
seamConflicts => one line each, both sides named;
coverage => decisionId, status covered|partial|uncovered, evidence (path:line list), note; one row per listed decision;
followUpStatus => title, status closed|open, evidence; one row per prior follow-up in a re-review, empty otherwise;
followUpWorkPackages => blockers/majors/coverage gaps only, plan-package shape;
manualTasksToVerify => manual steps to check;
lessonCandidates => short durable lessons;
[/output]
''';

/// One finding of a review mapper.
class ReviewFinding {
  /// Creates a finding; a null [triggerKind] means the mapper reported no trigger fields at all.
  const ReviewFinding({
    required this.severity,
    required this.text,
    this.path = '',
    this.citation = '',
    this.project = '',
    this.triggerKind,
    this.trigger = '',
    this.downgradedFrom = '',
  });

  /// Parses one mapper finding; unknown severities become minor, an empty
  /// path is taken from the citation, trigger fields are kept as reported.
  factory ReviewFinding.fromJson(Map<String, dynamic> json, {String project = ''}) {
    final sev = _s(json['severity']).toLowerCase();
    final citation = _s(json['citation']);
    var path = normalizeRelPath(_s(json['path']));
    if (path.isEmpty) path = CitationValidator.parse(citation)?.path ?? '';
    final reported = json.containsKey('triggerKind') || json.containsKey('trigger');
    return ReviewFinding(
      severity: kReviewSeverities.contains(sev) ? sev : 'minor',
      text: _s(json['text']),
      path: path,
      citation: citation,
      project: project,
      triggerKind: reported ? _s(json['triggerKind']).toLowerCase() : null,
      trigger: _s(json['trigger']),
    );
  }

  /// blocker | major | minor.
  final String severity;

  /// What is wrong.
  final String text;

  /// The file the finding is about.
  final String path;

  /// `path:line[-line]`.
  final String citation;

  /// The reviewed project.
  final String project;

  /// reachable | hypothetical as reported ('' when empty, null when the mapper sent no trigger fields).
  final String? triggerKind;

  /// One line: the realistic path that produces the bug.
  final String trigger;

  /// The original severity when the trigger rule downgraded this finding ('' otherwise).
  final String downgradedFrom;

  /// True for blocker and major findings.
  bool get isFollowUpWorthy => severity != 'minor';

  /// True when the trigger is hypothetical or empty; absent trigger fields count as empty.
  bool get hasUnreachableTrigger {
    final kind = triggerKind ?? '';
    return kind == 'hypothetical' || trigger.trim().isEmpty;
  }

  /// The path of the citation (or [path] when the citation does not parse).
  String get citedPath => CitationValidator.parse(citation)?.path ?? normalizeRelPath(path);

  /// This finding after the trigger rule: a blocker or major with an unreachable (or absent) trigger becomes minor.
  ReviewFinding withTriggerRule() {
    if (!isFollowUpWorthy || !hasUnreachableTrigger) return this;
    return ReviewFinding(
      severity: 'minor',
      text: text,
      path: path,
      citation: citation,
      project: project,
      triggerKind: triggerKind,
      trigger: trigger,
      downgradedFrom: severity,
    );
  }

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'severity': severity,
    'text': text,
    'path': path,
    'citation': citation,
    'project': project,
    if (triggerKind != null) 'triggerKind': triggerKind,
    if (trigger.isNotEmpty) 'trigger': trigger,
    if (downgradedFrom.isNotEmpty) 'downgradedFrom': downgradedFrom,
  };

  /// `- [major] text (path) @ citation`, plus the trigger and a downgrade note when present.
  String toPromptLine() {
    final kind = triggerKind;
    final triggerPart = trigger.isEmpty
        ? ''
        : ' - trigger${kind == null || kind.isEmpty ? '' : ' ($kind)'}: ${_oneLine(trigger)}';
    final downgrade = downgradedFrom.isEmpty
        ? ''
        : ' (downgraded from $downgradedFrom: ${kind == 'hypothetical' ? 'hypothetical trigger' : 'no realistic trigger given'})';
    return '- [$severity] $text${path.isEmpty ? '' : ' ($path)'}${citation.isEmpty ? '' : ' @ $citation'}$triggerPart$downgrade';
  }
}

/// [findings] after the trigger rule (see ReviewFinding.withTriggerRule); idempotent.
List<ReviewFinding> applyTriggerRule(Iterable<ReviewFinding> findings) => [
  for (final f in findings) f.withTriggerRule(),
];

/// What one mapper says its project contributes to one binding decision.
class ReviewDecisionContribution {
  /// Creates a contribution.
  const ReviewDecisionContribution({required this.decisionId, this.contribution = '', this.citation = '', this.test = ''});

  /// Parses one `decisionContributions` entry.
  factory ReviewDecisionContribution.fromJson(Map<String, dynamic> json) => ReviewDecisionContribution(
    decisionId: _s(json['decisionId']),
    contribution: _s(json['contribution']),
    citation: _s(json['citation']),
    test: _s(json['test']),
  );

  /// Parses the `decisionContributions` array; entries without a decision id are dropped.
  static List<ReviewDecisionContribution> parseList(Object? raw) => [
    if (raw is List)
      for (final item in raw)
        if (item is Map && _s(item['decisionId']).isNotEmpty)
          ReviewDecisionContribution.fromJson(Map<String, dynamic>.from(item)),
  ];

  /// The decision id.
  final String decisionId;

  /// What the project contributes.
  final String contribution;

  /// Citation of the implementing code ('' when none or rejected).
  final String citation;

  /// Citation of a test exercising it ('' when none or rejected).
  final String test;

  /// True when a (valid) test citation exists.
  bool get isTested => test.isNotEmpty;

  /// A copy with the given citations replaced.
  ReviewDecisionContribution copyWith({String? citation, String? test}) => ReviewDecisionContribution(
    decisionId: decisionId,
    contribution: contribution,
    citation: citation ?? this.citation,
    test: test ?? this.test,
  );

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'decisionId': decisionId,
    'contribution': contribution,
    'citation': citation,
    'test': test,
  };

  /// One prompt line for the reducer.
  String toPromptLine() =>
      '- [$decisionId] ${contribution.isEmpty ? '(no text)' : contribution} '
      '(code: ${citation.isEmpty ? 'none' : citation}; test: ${test.isEmpty ? 'none' : test})';

  /// Checks code and test citations against [attached] (path to line count):
  /// invalid citations are blanked in the kept copy and listed as rejected.
  static ({List<ReviewDecisionContribution> kept, List<Map<String, Object?>> rejected}) validate(
    Iterable<ReviewDecisionContribution> items,
    Map<String, int> attached,
  ) {
    final kept = <ReviewDecisionContribution>[];
    final rejected = <Map<String, Object?>>[];
    for (final c in items) {
      var citation = c.citation;
      var test = c.test;
      for (final (value, kind) in [(c.citation, 'code'), (c.test, 'test')]) {
        if (value.isEmpty) continue;
        final reason = CitationValidator.problem(value, attached);
        if (reason == null) continue;
        rejected.add({
          'text': 'decision ${c.decisionId} ($kind): ${c.contribution}',
          'citation': value,
          'reason': reason,
          'decisionId': c.decisionId,
        });
        if (kind == 'code') {
          citation = '';
        } else {
          test = '';
        }
      }
      kept.add(c.copyWith(citation: citation, test: test));
    }
    return (kept: kept, rejected: rejected);
  }
}

/// The output of one review mapper (one project, or one unit of a project with declared units).
class ReviewMapOutput {
  /// Creates an output; [unit] is '' for a project without declared units.
  const ReviewMapOutput({
    required this.project,
    this.findings = const [],
    this.assumptions = const [],
    this.summary = '',
    this.rejectedCount = 0,
    this.contributions = const [],
    this.unit = '',
  });

  /// Parses the mapper JSON for [project] (and [unit] when the mapper reviewed one unit).
  static ReviewMapOutput parse(Map<String, dynamic> json, {required String project, String unit = ''}) {
    final raw = json['findings'];
    return ReviewMapOutput(
      project: project,
      findings: [
        if (raw is List)
          for (final f in raw)
            if (f is Map && _s(f['text']).isNotEmpty)
              ReviewFinding.fromJson(Map<String, dynamic>.from(f), project: project),
      ],
      assumptions: _strings(json['assumptionsAboutOtherModules']),
      summary: (json['summary'] ?? '').toString().trim(),
      contributions: ReviewDecisionContribution.parseList(json['decisionContributions']),
      unit: unit,
    );
  }

  /// The reviewed project.
  final String project;

  /// The reviewed unit, '' for a project without declared units.
  final String unit;

  /// Findings (validated once [withFindings] was applied).
  final List<ReviewFinding> findings;

  /// Assumptions about other modules.
  final List<String> assumptions;

  /// Markdown summary.
  final String summary;

  /// Findings dropped for invalid citations.
  final int rejectedCount;

  /// Per-decision contributions of this project.
  final List<ReviewDecisionContribution> contributions;

  /// A copy with the validated [kept] findings.
  ReviewMapOutput withFindings(List<ReviewFinding> kept, {int rejectedCount = 0}) => ReviewMapOutput(
    project: project,
    findings: kept,
    assumptions: assumptions,
    summary: summary,
    rejectedCount: rejectedCount,
    contributions: contributions,
    unit: unit,
  );

  /// A copy with the validated [kept] decision contributions.
  ReviewMapOutput withContributions(List<ReviewDecisionContribution> kept) => ReviewMapOutput(
    project: project,
    findings: findings,
    assumptions: assumptions,
    summary: summary,
    rejectedCount: rejectedCount,
    contributions: kept,
    unit: unit,
  );

  /// JSON representation; `unit` only appears for a unit review.
  Map<String, Object?> toJson() => {
    'project': project,
    if (unit.isNotEmpty) 'unit': unit,
    'findings': [for (final f in findings) f.toJson()],
    'assumptionsAboutOtherModules': assumptions,
    'decisionContributions': [for (final c in contributions) c.toJson()],
    'summary': summary,
    'rejectedCount': rejectedCount,
  };

  /// The block the reducer sees for this project (or unit).
  String toMarkdown() {
    final sb = StringBuffer()
      ..writeln(unit.isEmpty ? '## Project: $project' : '## Project: $project / unit $unit')
      ..writeln('Summary: ${summary.isEmpty ? '(none)' : summary}')
      ..writeln('Findings (citations validated by Gantry; $rejectedCount rejected and dropped):');
    if (findings.isEmpty) sb.writeln('- (none)');
    for (final f in findings) {
      sb.writeln(f.toPromptLine());
    }
    sb.writeln('Assumptions about other modules:');
    if (assumptions.isEmpty) sb.writeln('- (none)');
    for (final a in assumptions) {
      sb.writeln('- $a');
    }
    if (contributions.isNotEmpty) {
      sb.writeln('Decision contributions (citations validated by Gantry; rejected ones shown as none):');
      for (final c in contributions) {
        sb.writeln(c.toPromptLine());
      }
    }
    return sb.toString();
  }
}

/// What a re-review after a fix round judges: the prior follow-ups and the files the fix work packages changed.
class ReReviewContext {
  /// Creates the context.
  const ReReviewContext({
    required this.round,
    this.followUps = const [],
    this.fixFiles = const [],
    this.greenFollowUps = const [],
  });

  /// The fix round that ran before this re-review (1-based).
  final int round;

  /// The follow-ups the fix round executed.
  final List<PlanWorkPackage> followUps;

  /// Project-prefixed files written or deleted by the fix work packages.
  final List<String> fixFiles;

  /// Titles of the prior follow-ups whose fix work packages all ended green.
  final List<String> greenFollowUps;

  /// True when [path] is a file the fix changed.
  bool touches(String path) {
    final p = normalizeRelPath(path);
    if (p.isEmpty) return false;
    return fixFiles.any((f) => normalizeRelPath(f) == p);
  }

  /// True when the citation (or path) of [f] lies in a file the fix changed.
  bool coversFinding(ReviewFinding f) => touches(f.citedPath);

  /// True when the fix work packages of the follow-up [title] all ended green.
  bool fixedGreen(String title) {
    final key = _followUpKey(title);
    return greenFollowUps.any((t) => _followUpKey(t) == key);
  }

  /// The prompt block of mapper and reducer.
  String toPromptBlock() {
    final sb = StringBuffer()
      ..writeln('### RE-REVIEW AFTER FIX ROUND $round ###')
      ..writeln(
        'The previous review raised the follow-ups below; fix work packages changed exactly the files listed. '
        'Judge (1) whether each follow-up is closed or still open, with evidence, and (2) new findings only where the fix changed code. '
        'Findings in any other file are recorded as notes and never fail the review.',
      )
      ..writeln('Prior follow-ups:');
    if (followUps.isEmpty) sb.writeln('- (none)');
    for (final wp in followUps) {
      sb.writeln('- ${wp.title}${wp.files.isEmpty ? '' : ' (files: ${wp.writtenFiles.join(', ')})'}');
    }
    sb.writeln('Files changed by the fix:');
    if (fixFiles.isEmpty) sb.writeln('- (none)');
    for (final f in fixFiles) {
      sb.writeln('- $f');
    }
    sb.writeln('### END RE-REVIEW ###');
    return sb.toString();
  }

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'round': round,
    'followUps': [for (final wp in followUps) wp.title],
    'fixFiles': fixFiles,
    'greenFollowUps': greenFollowUps,
  };
}

/// The reducer's judgement of one prior follow-up in a re-review.
class FollowUpStatus {
  /// Creates a row.
  const FollowUpStatus({required this.title, required this.status, this.evidence = ''});

  /// Parses one `followUpStatus` entry; an unknown status counts as open.
  factory FollowUpStatus.fromJson(Map<String, dynamic> json) {
    final raw = _s(json['status']).toLowerCase();
    final known = kFollowUpStatuses.contains(raw);
    final evidence = _s(json['evidence']);
    return FollowUpStatus(
      title: _s(json['title']),
      status: known ? raw : 'open',
      evidence: known ? evidence : '(status "${raw.isEmpty ? '(none)' : raw}" counted as open) $evidence'.trim(),
    );
  }

  /// Parses the `followUpStatus` array; entries without a title are dropped.
  static List<FollowUpStatus> parseList(Object? raw) => [
    if (raw is List)
      for (final item in raw)
        if (item is Map && _s(item['title']).isNotEmpty) FollowUpStatus.fromJson(Map<String, dynamic>.from(item)),
  ];

  /// The follow-up title.
  final String title;

  /// closed | open.
  final String status;

  /// One sentence of evidence.
  final String evidence;

  /// True for closed follow-ups.
  bool get isClosed => status == 'closed';

  /// JSON representation.
  Map<String, Object?> toJson() => {'title': title, 'status': status, 'evidence': evidence};

  /// Exactly one row per follow-up of [prior] (matched by title, a missing
  /// [blocker]/[major] prefix tolerated); rows for unknown titles are dropped.
  /// A follow-up without a row is closed when [fixedGreen] says its fix work
  /// packages ended green or the reducer judged the re-review passed
  /// ([reducerPassed]); otherwise it is open.
  static ({List<FollowUpStatus> rows, List<String> notes}) normalize(
    List<FollowUpStatus> rows,
    List<PlanWorkPackage> prior, {
    bool Function(String title)? fixedGreen,
    bool reducerPassed = false,
  }) {
    final byKey = <String, FollowUpStatus>{};
    for (final r in rows) {
      byKey.putIfAbsent(_followUpKey(r.title), () => r);
    }
    final out = <FollowUpStatus>[];
    final missing = <String>[];
    final inferred = <String>[];
    final seen = <String>{};
    for (final wp in prior) {
      final key = _followUpKey(wp.title);
      if (!seen.add(key)) continue;
      final r = byKey.remove(key);
      if (r != null) {
        out.add(FollowUpStatus(title: wp.title, status: r.status, evidence: r.evidence));
        continue;
      }
      final green = fixedGreen?.call(wp.title) ?? false;
      if (green || reducerPassed) {
        inferred.add(wp.title);
        out.add(FollowUpStatus(
          title: wp.title,
          status: 'closed',
          evidence: green
              ? 'the reducer reported no status; the fix work package(s) of this follow-up ended green'
              : 'the reducer reported no status and judged the re-review passed',
        ));
      } else {
        missing.add(wp.title);
        out.add(FollowUpStatus(
          title: wp.title,
          status: 'open',
          evidence: 'the reducer reported no status for this follow-up',
        ));
      }
    }
    final notes = <String>[
      if (byKey.isNotEmpty)
        '${byKey.length} follow-up status row(s) for unknown title(s) dropped: ${byKey.values.map((r) => r.title).join('; ')}',
      if (inferred.isNotEmpty)
        '${inferred.length} follow-up(s) without a status counted as closed (green fix or reducer passed): ${inferred.join('; ')}',
      if (missing.isNotEmpty)
        '${missing.length} follow-up(s) without a status counted as open: ${missing.join('; ')}',
    ];
    return (rows: out, notes: notes);
  }
}

/// One row of the review coverage table: how well one binding decision is covered.
class ReviewCoverageRow {
  /// Creates a row.
  const ReviewCoverageRow({required this.decisionId, required this.status, this.evidence = const [], this.note = ''});

  /// Parses one reducer `coverage` entry; an unknown status counts as uncovered.
  factory ReviewCoverageRow.fromJson(Map<String, dynamic> json) {
    final raw = _s(json['status']).toLowerCase();
    final known = kReviewCoverageStatuses.contains(raw);
    final note = _s(json['note']);
    return ReviewCoverageRow(
      decisionId: _s(json['decisionId']),
      status: known ? raw : 'uncovered',
      evidence: _citations(json['evidence']),
      note: known ? note : '(status "${raw.isEmpty ? '(none)' : raw}" counted as uncovered) $note'.trim(),
    );
  }

  /// Parses the `coverage` array; entries without a decision id are dropped.
  static List<ReviewCoverageRow> parseList(Object? raw) => [
    if (raw is List)
      for (final item in raw)
        if (item is Map && _s(item['decisionId']).isNotEmpty)
          ReviewCoverageRow.fromJson(Map<String, dynamic>.from(item)),
  ];

  /// The decision id.
  final String decisionId;

  /// covered | partial | uncovered.
  final String status;

  /// Citations proving the coverage.
  final List<String> evidence;

  /// One sentence of explanation.
  final String note;

  /// True for covered rows.
  bool get isCovered => status == 'covered';

  /// True for partial rows.
  bool get isPartial => status == 'partial';

  /// True for uncovered rows.
  bool get isUncovered => status == 'uncovered';

  /// 0 for covered, 1 for partial, 2 for uncovered.
  int get rank => isCovered ? 0 : (isPartial ? 1 : 2);

  /// A copy with the given fields replaced.
  ReviewCoverageRow copyWith({String? status, List<String>? evidence, String? note}) => ReviewCoverageRow(
    decisionId: decisionId,
    status: status ?? this.status,
    evidence: evidence ?? this.evidence,
    note: note ?? this.note,
  );

  /// JSON representation.
  Map<String, Object?> toJson() => {'decisionId': decisionId, 'status': status, 'evidence': evidence, 'note': note};

  /// Exactly one row per deliverable decision of [decisions] in their order:
  /// constraints get no row (rows for them are dropped silently), rows for
  /// unknown ids are dropped, a decision without a row becomes uncovered.
  static ({List<ReviewCoverageRow> rows, List<String> notes}) normalize(
    List<ReviewCoverageRow> rows,
    List<RunDecision> decisions,
  ) {
    final constraints = {
      for (final d in decisions)
        if (d.isConstraint) d.id.trim(),
    };
    final known = {
      for (final d in decisions)
        if (!d.isConstraint) d.id.trim(),
    };
    final byId = <String, ReviewCoverageRow>{};
    final dropped = <String>[];
    for (final r in rows) {
      final id = r.decisionId.trim();
      if (constraints.contains(id) && !known.contains(id)) continue;
      if (!known.contains(id)) {
        dropped.add(id);
        continue;
      }
      byId.putIfAbsent(id, () => r);
    }
    final out = <ReviewCoverageRow>[];
    final missing = <String>[];
    final seen = <String>{};
    for (final d in decisions) {
      if (d.isConstraint) continue;
      final id = d.id.trim();
      if (id.isEmpty || !seen.add(id)) continue;
      final row = byId[id];
      if (row == null) {
        missing.add(id);
        out.add(
          ReviewCoverageRow(
            decisionId: id,
            status: 'uncovered',
            note: 'the reducer reported no coverage row for this decision',
          ),
        );
      } else {
        out.add(row);
      }
    }
    final notes = <String>[
      if (dropped.isNotEmpty)
        '${dropped.length} coverage row(s) for unknown decision id(s) dropped: ${dropped.join(', ')}',
      if (missing.isNotEmpty)
        '${missing.length} decision(s) without a coverage row counted as uncovered: ${missing.join(', ')}',
    ];
    return (rows: out, notes: notes);
  }

  /// Re-review coverage: a row worse than its [first]-review row keeps the
  /// first-review status unless one of its evidence citations lies in a file
  /// the fix changed ([reReview]); such rows are returned as worsened.
  static ({List<ReviewCoverageRow> rows, List<ReviewCoverageRow> worsened, List<String> notes}) keepFirstReviewStatus(
    List<ReviewCoverageRow> rows,
    List<ReviewCoverageRow> first,
    ReReviewContext reReview,
  ) {
    final firstById = <String, ReviewCoverageRow>{};
    for (final r in first) {
      firstById.putIfAbsent(r.decisionId.trim(), () => r);
    }
    final out = <ReviewCoverageRow>[];
    final worsened = <ReviewCoverageRow>[];
    final restored = <String>[];
    for (final r in rows) {
      final prior = firstById[r.decisionId.trim()];
      if (prior == null || r.rank <= prior.rank) {
        out.add(r);
        continue;
      }
      final inDiff = r.evidence.any((e) => reReview.touches(CitationValidator.parse(e)?.path ?? e));
      if (inDiff) {
        out.add(r);
        worsened.add(r);
        continue;
      }
      restored.add(r.decisionId);
      out.add(prior.copyWith(
        note: '${prior.note} (re-review: first-review status kept - the downgrade to ${r.status} cites no file changed by the fix)'
            .trim(),
      ));
    }
    final notes = <String>[
      if (restored.isNotEmpty)
        '${restored.length} decision(s) kept their first-review coverage status (downgraded only outside the fix diff): ${restored.join(', ')}',
    ];
    return (rows: out, worsened: worsened, notes: notes);
  }

  /// Checks every evidence citation against [attached] (path to line count):
  /// invalid ones are dropped and listed as rejected; a covered row without a
  /// valid citation is downgraded to partial.
  static ({List<ReviewCoverageRow> rows, List<Map<String, Object?>> rejected}) validateEvidence(
    List<ReviewCoverageRow> rows,
    Map<String, int> attached,
  ) {
    final out = <ReviewCoverageRow>[];
    final rejected = <Map<String, Object?>>[];
    for (final r in rows) {
      final kept = <String>[];
      for (final e in r.evidence) {
        final reason = CitationValidator.problem(e, attached);
        if (reason == null) {
          if (!kept.contains(e)) kept.add(e);
        } else {
          rejected.add({'text': 'coverage ${r.decisionId}', 'citation': e, 'reason': reason, 'decisionId': r.decisionId});
        }
      }
      if (r.isCovered && kept.isEmpty) {
        out.add(
          r.copyWith(
            status: 'partial',
            evidence: kept,
            note: '${r.note} (no valid evidence citation - downgraded from covered to partial)'.trim(),
          ),
        );
      } else {
        out.add(r.copyWith(evidence: kept));
      }
    }
    return (rows: out, rejected: rejected);
  }

  /// The coverage table as markdown; [decisions] supply the decision texts.
  static String toMarkdown(List<ReviewCoverageRow> rows, List<RunDecision> decisions) {
    final texts = <String, String>{};
    for (final d in decisions) {
      texts.putIfAbsent(d.id.trim(), () => d.text);
    }
    String cell(String s) => _oneLine(s.replaceAll('|', '/'));
    final sb = StringBuffer()
      ..writeln('| decision | text | status | evidence | note |')
      ..writeln('|---|---|---|---|---|');
    for (final r in rows) {
      sb.writeln(
        '| ${r.decisionId} | ${cell(texts[r.decisionId] ?? '')} | ${r.isCovered ? 'covered' : r.status.toUpperCase()} | '
        '${r.evidence.isEmpty ? '-' : cell(r.evidence.join(', '))} | ${cell(r.note)} |',
      );
    }
    return sb.toString();
  }
}

/// The tool-computed review verdict and the reasons it failed.
class ReviewVerdict {
  /// Creates a verdict.
  const ReviewVerdict({required this.passed, this.reasons = const []});

  /// True when no verdict rule fails.
  final bool passed;

  /// One line per failed rule (empty when passed).
  final List<String> reasons;
}

/// The pure review verdict: NOT PASSED when a final gate is red, the reducer
/// judged it not passed, a finding (after the trigger rule: hypothetical or
/// trigger-less blockers and majors count as minor) has a severity in
/// [failOn], a seam conflict is open (counts as major), a coverage row is
/// uncovered, or a coverage row is partial (counts as major).
ReviewVerdict computeReviewVerdict({
  required bool finalGatesRed,
  List<ReviewFinding> findings = const [],
  List<String> seamConflicts = const [],
  List<ReviewCoverageRow> coverage = const [],
  List<String> failOn = kDefaultReviewFailOn,
  bool reducerPassed = true,
}) {
  final fail = {for (final s in failOn) s.trim().toLowerCase()};
  final label = fail.isEmpty ? '(none)' : fail.join(', ');
  final reasons = <String>[];
  if (finalGatesRed) reasons.add('a final gate is red');
  if (!reducerPassed) reasons.add('the reducer judged the change not passed');
  final counts = <String, int>{};
  for (final f in applyTriggerRule(findings)) {
    final s = f.severity.trim().toLowerCase();
    counts[s] = (counts[s] ?? 0) + 1;
  }
  for (final s in kReviewSeverities) {
    final n = counts[s] ?? 0;
    if (n > 0 && fail.contains(s)) reasons.add('$n $s finding(s) open (failOn: $label)');
  }
  if (seamConflicts.isNotEmpty && fail.contains('major')) {
    reasons.add('${seamConflicts.length} seam conflict(s) open (count as major)');
  }
  final uncovered = [
    for (final r in coverage)
      if (r.isUncovered) r.decisionId,
  ];
  if (uncovered.isNotEmpty) reasons.add('decision(s) uncovered: ${uncovered.join(', ')}');
  final partial = [
    for (final r in coverage)
      if (r.isPartial) r.decisionId,
  ];
  if (partial.isNotEmpty && fail.contains('major')) {
    reasons.add('decision(s) only partially covered (count as major): ${partial.join(', ')}');
  }
  return ReviewVerdict(passed: reasons.isEmpty, reasons: List.unmodifiable(reasons));
}

/// The re-review verdict after a fix round: NOT PASSED only for a red final
/// gate, an open follow-up, a finding in a file changed by the fix ([findings]
/// must already be limited to those; trigger rule applied) with a severity in
/// [failOn], or a coverage row the fix itself made worse ([worsened]).
ReviewVerdict computeReReviewVerdict({
  required bool finalGatesRed,
  List<ReviewFinding> findings = const [],
  List<FollowUpStatus> followUps = const [],
  List<ReviewCoverageRow> worsened = const [],
  List<String> failOn = kDefaultReviewFailOn,
}) {
  final fail = {for (final s in failOn) s.trim().toLowerCase()};
  final label = fail.isEmpty ? '(none)' : fail.join(', ');
  final reasons = <String>[];
  if (finalGatesRed) reasons.add('a final gate is red');
  final open = [
    for (final r in followUps)
      if (!r.isClosed) r.title,
  ];
  if (open.isNotEmpty) reasons.add('${open.length} follow-up(s) still open: ${open.join('; ')}');
  final counts = <String, int>{};
  for (final f in applyTriggerRule(findings)) {
    final s = f.severity.trim().toLowerCase();
    counts[s] = (counts[s] ?? 0) + 1;
  }
  for (final s in kReviewSeverities) {
    final n = counts[s] ?? 0;
    if (n > 0 && fail.contains(s)) reasons.add('$n $s finding(s) in files changed by the fix (failOn: $label)');
  }
  if (worsened.isNotEmpty) {
    reasons.add('decision coverage made worse by the fix: ${worsened.map((r) => '${r.decisionId} (${r.status})').join(', ')}');
  }
  return ReviewVerdict(passed: reasons.isEmpty, reasons: List.unmodifiable(reasons));
}

/// Stage `review_map`: one project (or one unit of it) in full -> cited findings + assumptions.
class ReviewMapPart implements StructuredCallPart {
  /// Creates the part.
  const ReviewMapPart();

  /// The focus when none is given.
  static const String defaultFocus =
      'No specific focus given. Check the intent, every work package placed in this project, executor claims and real-runtime tests per changed route.';

  @override
  String get systemInstructions => _kReviewMapInstructions;

  @override
  List<JsonProperty> get properties => [
    ArrayProperty(
      'findings',
      itemsType: JsonPropertyType.object,
      objectProperties: {
        'severity': StringProperty('severity'),
        'text': StringProperty('text'),
        'path': StringProperty('path'),
        'citation': StringProperty('citation'),
        'triggerKind': StringProperty('triggerKind'),
        'trigger': StringProperty('trigger'),
      },
    ),
    ArrayProperty('assumptionsAboutOtherModules', itemsType: JsonPropertyType.string),
    ArrayProperty(
      'decisionContributions',
      itemsType: JsonPropertyType.object,
      objectProperties: {
        'decisionId': StringProperty('decisionId'),
        'contribution': StringProperty('contribution'),
        'citation': StringProperty('citation'),
        'test': StringProperty('test'),
      },
    ),
    StringProperty('summary'),
  ];

  @override
  String get outputName => 'gantry_review_map';

  @override
  String get outputDescription =>
      'Review of one project: findings by severity with path:line citations and triggers, assumptions about the other modules, per-decision contributions, summary.';

  /// A compact overview of [plan] for review prompts.
  static String planOverview(PlanConfig? plan) {
    if (plan == null) return '(no plan - no work packages were recorded)';
    final sb = StringBuffer()..writeln('Plan: ${plan.name.isEmpty ? '(unnamed)' : plan.name}');
    if (plan.goal.isNotEmpty) {
      sb
        ..writeln('Goal:')
        ..writeln(plan.goal);
    }
    for (final wp in plan.workPackages) {
      sb.writeln(
        '- WP ${wp.index} ${wp.title}${wp.deliverable.isEmpty ? '' : ' — ${wp.deliverable}'}'
        '${wp.files.isEmpty ? '' : ' (files: ${wp.files.join(', ')})'}',
      );
    }
    return sb.toString().trim();
  }

  /// The mapper input; the project files and the surface travel separately,
  /// [decisions] become the binding-decisions block after the intent,
  /// [coverDecisions] the decisions the mapper reports contributions for and
  /// [reReview] the re-review block after a fix round. With [unit] set the
  /// header names the unit, [unitsInFull] (default: the unit) and
  /// [surfaceUnits] are stated and the surface-only instruction is added;
  /// without it the text is exactly the project review text.
  static String buildInput({
    required String intent,
    required String project,
    required String planOverview,
    required String diff,
    required String gateLines,
    required String contextExplanation,
    String dossierSummary = '',
    String focus = '',
    List<RunDecision> decisions = const [],
    List<RunDecision> coverDecisions = const [],
    ReReviewContext? reReview,
    String? unit,
    List<String> unitsInFull = const [],
    List<String> surfaceUnits = const [],
  }) {
    final sb = StringBuffer();
    final unitName = unit?.trim() ?? '';
    if (unitName.isEmpty) {
      sb
        ..writeln('### REVIEW MAP — project $project ###')
        ..writeln('You review ONLY this project. Every file of it is attached in full; other projects appear only in the SURFACE MAP.');
    } else {
      final full = [
        for (final u in unitsInFull.isEmpty ? [unitName] : unitsInFull)
          if (u.trim().isNotEmpty) u.trim(),
      ];
      final surface = [
        for (final u in surfaceUnits)
          if (u.trim().isNotEmpty) u.trim(),
      ];
      sb
        ..writeln('### REVIEW MAP — project $project, unit $unitName ###')
        ..writeln('You review ONLY unit $unitName of project $project.')
        ..writeln(
          'Units attached in full: ${full.map((u) => 'unit $u').join(', ')}. Every file of these units is attached in full - '
          '${full.map((u) => 'unit $u attached in full').join(', ')}.',
        )
        ..writeln(
          'Units of this project seen only as surface (SURFACE MAP): ${surface.isEmpty ? 'none' : surface.join(', ')}. '
          'Other projects appear only in the SURFACE MAP.',
        )
        ..writeln(kReviewSurfaceOnlyInstruction);
    }
    sb
      ..writeln('### END ###')
      ..writeln()
      ..writeln('### MY FOCUS FOR THIS REVIEW (highest priority) ###')
      ..writeln(focus.trim().isEmpty ? defaultFocus : focus.trim())
      ..writeln('### END ###')
      ..writeln()
      ..writeln('### RUN INTENT ###')
      ..writeln(intent.trim().isEmpty ? '(none)' : intent.trim())
      ..writeln('### END RUN INTENT ###');
    writeDecisionBlock(sb, decisions);
    _writeCoverDecisions(sb, 'DECISIONS TO REPORT ON (one decisionContributions entry each)', coverDecisions);
    if (reReview != null) {
      sb
        ..writeln()
        ..write(reReview.toPromptBlock());
    }
    sb
      ..writeln()
      ..writeln('### THE WORK PLAN AS EXECUTED (overview) ###')
      ..writeln(planOverview.trim())
      ..writeln('### END WORK PLAN ###')
      ..writeln()
      ..writeln('### GATE RESULTS OF THIS PROJECT ###')
      ..writeln(gateLines.trim().isEmpty ? '(no gate ran for this project - do not count that as green)' : gateLines.trim())
      ..writeln('### END GATE RESULTS ###')
      ..writeln()
      ..writeln('### DIFF OF THIS PROJECT (against the base commit, capped) ###')
      ..writeln('```diff')
      ..writeln(diff.trim().isEmpty ? '(no changes)' : diff.trim())
      ..writeln('```')
      ..writeln('### END DIFF ###');
    if (dossierSummary.trim().isNotEmpty) {
      sb
        ..writeln()
        ..writeln('### INVESTIGATION DOSSIER (summary) ###')
        ..writeln(dossierSummary.trim())
        ..writeln('### END DOSSIER ###');
    }
    sb
      ..writeln()
      ..writeln('### CONTEXT YOU HAVE ###')
      ..writeln(contextExplanation.trim())
      ..writeln('Only files attached in full can be cited.')
      ..writeln('### END CONTEXT YOU HAVE ###');
    return sb.toString();
  }
}

/// The output of the review reducer, before and after tool enforcement.
class ReviewReduceOutput {
  /// Creates an output.
  const ReviewReduceOutput({
    this.verdict = '',
    this.passed = false,
    this.seamConflicts = const [],
    this.followUps = const [],
    this.droppedFollowUps = const [],
    this.manualTasksToVerify = const [],
    this.lessonCandidates = const [],
    this.toolNotes = const [],
    this.coverage = const [],
    this.reducerPassed = false,
    this.verdictReasons = const [],
    this.followUpStatus = const [],
    this.notes = const [],
    this.notedFindings = const [],
    this.reReview = false,
  });

  static final RegExp _severityPrefix = RegExp(r'^\s*\[(blocker|major)\]', caseSensitive: false);

  /// Parses the reducer JSON (passed accepts 1, true or "1"; a missing followUpStatus is empty).
  static ReviewReduceOutput parse(Map<String, dynamic> json) {
    final p = json['passed'];
    final passed = p == true || (p is num && p >= 1) || '$p'.trim() == '1';
    final raw = json['followUpWorkPackages'];
    final ups = <PlanWorkPackage>[];
    if (raw is List) {
      for (var i = 0; i < raw.length; i++) {
        final item = raw[i];
        if (item is! Map) continue;
        final wp = PlanWorkPackage.fromMap(
          item.map((k, v) => MapEntry('$k', v)),
          'review.json',
          i,
          <ValidationIssue>[],
        );
        if (wp.title.isNotEmpty) ups.add(wp);
      }
    }
    return ReviewReduceOutput(
      verdict: (json['verdict'] ?? '').toString().trim(),
      passed: passed,
      reducerPassed: passed,
      seamConflicts: _strings(json['seamConflicts']),
      followUps: ups,
      manualTasksToVerify: _strings(json['manualTasksToVerify']),
      lessonCandidates: _strings(json['lessonCandidates']),
      coverage: ReviewCoverageRow.parseList(json['coverage']),
      followUpStatus: FollowUpStatus.parseList(json['followUpStatus']),
    );
  }

  /// Markdown verdict.
  final String verdict;

  /// The (enforced) pass flag.
  final bool passed;

  /// Seam conflicts (moved to [notes] in a re-review).
  final List<String> seamConflicts;

  /// Follow-up work packages (blocker/major only after enforcement).
  final List<PlanWorkPackage> followUps;

  /// Titles of follow-ups the tool dropped.
  final List<String> droppedFollowUps;

  /// Manual steps to verify.
  final List<String> manualTasksToVerify;

  /// Lesson candidates for the workspace knowledge.
  final List<String> lessonCandidates;

  /// What the tool overrode and why.
  final List<String> toolNotes;

  /// The coverage table (one row per decision after enforcement).
  final List<ReviewCoverageRow> coverage;

  /// The pass flag as the reducer answered it.
  final bool reducerPassed;

  /// Why the tool verdict failed (empty when passed or before enforcement).
  final List<String> verdictReasons;

  /// Closed/open per prior follow-up (re-review only; one row per follow-up after enforcement).
  final List<FollowUpStatus> followUpStatus;

  /// Notes outside failOn: findings outside the fix diff and seam conflicts of a re-review.
  final List<String> notes;

  /// The blocker/major findings that became notes (outside the fix diff).
  final List<ReviewFinding> notedFindings;

  /// True when this output was enforced in re-review mode.
  final bool reReview;

  /// A copy with another coverage table (e.g. after citation validation).
  ReviewReduceOutput withCoverage(List<ReviewCoverageRow> rows) => ReviewReduceOutput(
    verdict: verdict,
    passed: passed,
    seamConflicts: seamConflicts,
    followUps: followUps,
    droppedFollowUps: droppedFollowUps,
    manualTasksToVerify: manualTasksToVerify,
    lessonCandidates: lessonCandidates,
    toolNotes: toolNotes,
    coverage: rows,
    reducerPassed: reducerPassed,
    verdictReasons: verdictReasons,
    followUpStatus: followUpStatus,
    notes: notes,
    notedFindings: notedFindings,
    reReview: reReview,
  );

  /// The honest oracle: the trigger rule downgrades hypothetical or
  /// trigger-less blockers and majors to minor, the coverage table is
  /// normalized to one row per deliverable decision of [decisions], the pass
  /// flag comes from [computeReviewVerdict] (or, with [reReview], from
  /// [computeReReviewVerdict]: findings outside the fix diff and seam
  /// conflicts become notes, open follow-ups fail, coverage rows downgraded
  /// only outside the fix diff keep their [firstCoverage] status); follow-ups
  /// are kept only with a blocker or major title prefix and only when
  /// something fails the review (open prior follow-ups are re-added).
  ReviewReduceOutput enforce({
    required bool finalGatesRed,
    required List<ReviewFinding> findings,
    List<String> failOn = kDefaultReviewFailOn,
    List<RunDecision> decisions = const [],
    ReReviewContext? reReview,
    List<ReviewCoverageRow> firstCoverage = const [],
  }) {
    final notes = <String>[];
    final normalized = ReviewCoverageRow.normalize(coverage, decisions);
    notes.addAll(normalized.notes);
    var rows = normalized.rows;
    final effective = applyTriggerRule(findings);
    final downgraded = effective.where((f) => f.downgradedFrom.isNotEmpty).length;
    if (downgraded > 0) {
      notes.add('$downgraded blocker/major finding(s) downgraded to minor - hypothetical or no realistic trigger');
    }

    if (reReview == null) {
      final result = computeReviewVerdict(
        finalGatesRed: finalGatesRed,
        findings: effective,
        seamConflicts: seamConflicts,
        coverage: rows,
        failOn: failOn,
        reducerPassed: reducerPassed,
      );
      if (reducerPassed && !result.passed) {
        notes.add(
          finalGatesRed
              ? 'the reducer said passed, but a final gate is red - NOT PASSED (tool-enforced)'
              : 'the reducer said passed, but ${result.reasons.join('; ')} - NOT PASSED (tool-enforced)',
        );
      }
      final blockerOrMajor = effective.where((f) => f.isFollowUpWorthy).length;
      final gaps = rows.where((r) => !r.isCovered).length;
      final allow = blockerOrMajor > 0 || seamConflicts.isNotEmpty || gaps > 0;
      final filtered = _filterFollowUps(allow, notes);
      return ReviewReduceOutput(
        verdict: verdict,
        passed: result.passed,
        seamConflicts: seamConflicts,
        followUps: filtered.kept,
        droppedFollowUps: filtered.dropped,
        manualTasksToVerify: manualTasksToVerify,
        lessonCandidates: lessonCandidates,
        toolNotes: notes,
        coverage: rows,
        reducerPassed: reducerPassed,
        verdictReasons: result.reasons,
      );
    }

    final inDiff = <ReviewFinding>[];
    final noted = <ReviewFinding>[];
    for (final f in effective) {
      if (reReview.coversFinding(f)) {
        inDiff.add(f);
      } else if (f.isFollowUpWorthy) {
        noted.add(f);
      }
    }
    final status = FollowUpStatus.normalize(
      followUpStatus,
      reReview.followUps,
      fixedGreen: reReview.fixedGreen,
      reducerPassed: reducerPassed,
    );
    notes.addAll(status.notes);
    final kept = ReviewCoverageRow.keepFirstReviewStatus(rows, firstCoverage, reReview);
    rows = kept.rows;
    notes.addAll(kept.notes);
    final result = computeReReviewVerdict(
      finalGatesRed: finalGatesRed,
      findings: inDiff,
      followUps: status.rows,
      worsened: kept.worsened,
      failOn: failOn,
    );
    if (reducerPassed != result.passed) {
      notes.add(
        result.passed
            ? 're-review: the reducer said not passed, but every follow-up is closed and nothing inside the fix diff fails - PASSED (tool-enforced)'
            : 're-review: the reducer said passed, but ${result.reasons.join('; ')} - NOT PASSED (tool-enforced)',
      );
    }
    final reviewNotes = <String>[
      for (final f in noted) 'finding outside the fix diff: ${f.toPromptLine().substring(2)}',
      for (final s in seamConflicts) 'seam conflict (re-review, outside the fix diff): $s',
    ];
    final open = [
      for (final r in status.rows)
        if (!r.isClosed) r,
    ];
    final allow = inDiff.any((f) => f.isFollowUpWorthy) || open.isNotEmpty || kept.worsened.isNotEmpty;
    final filtered = _filterFollowUps(allow, notes);
    final ups = [...filtered.kept];
    for (final r in open) {
      final key = _followUpKey(r.title);
      if (ups.any((wp) => _followUpKey(wp.title) == key)) continue;
      for (final wp in reReview.followUps) {
        if (_followUpKey(wp.title) == key) {
          ups.add(wp);
          break;
        }
      }
    }
    return ReviewReduceOutput(
      verdict: verdict,
      passed: result.passed,
      followUps: ups,
      droppedFollowUps: filtered.dropped,
      manualTasksToVerify: manualTasksToVerify,
      lessonCandidates: lessonCandidates,
      toolNotes: notes,
      coverage: rows,
      reducerPassed: reducerPassed,
      verdictReasons: result.reasons,
      followUpStatus: status.rows,
      notes: reviewNotes,
      notedFindings: noted,
      reReview: true,
    );
  }

  ({List<PlanWorkPackage> kept, List<String> dropped}) _filterFollowUps(bool allow, List<String> notes) {
    final kept = <PlanWorkPackage>[];
    final dropped = <String>[];
    for (final wp in followUps) {
      if (!allow || !_severityPrefix.hasMatch(wp.title)) {
        dropped.add(wp.title);
        continue;
      }
      kept.add(wp);
    }
    if (dropped.isNotEmpty) {
      notes.add(
        allow
            ? '${dropped.length} follow-up(s) without a [blocker]/[major] prefix dropped - minors never become follow-ups'
            : '${dropped.length} follow-up(s) dropped - no blocker/major finding, no seam conflict and no coverage gap exists',
      );
    }
    return (kept: kept, dropped: dropped);
  }

  /// The plan-package JSON of a follow-up.
  static Map<String, Object?> followUpJson(PlanWorkPackage wp) => {
    'index': wp.index,
    'title': wp.title,
    'goal': wp.goal,
    'deliverable': wp.deliverable,
    'files': wp.files,
    'hubFiles': wp.hubFiles,
    'details': wp.details,
    'manualTasks': wp.manualTasks,
  };
}

/// Stage `review_reduce`: mapper outputs + seams + final gates, no code.
class ReviewReducePart implements StructuredCallPart {
  /// Creates the part.
  const ReviewReducePart();

  @override
  String get systemInstructions => _kReviewReduceInstructions;

  @override
  List<JsonProperty> get properties => [
    StringProperty('verdict'),
    NumberProperty('passed', minimum: 0, maximum: 1),
    ArrayProperty('seamConflicts', itemsType: JsonPropertyType.string),
    ArrayProperty(
      'coverage',
      itemsType: JsonPropertyType.object,
      objectProperties: {
        'decisionId': StringProperty('decisionId'),
        'status': StringProperty('status'),
        'evidence': ArrayProperty('evidence', itemsType: JsonPropertyType.string),
        'note': StringProperty('note'),
      },
    ),
    ArrayProperty(
      'followUpStatus',
      itemsType: JsonPropertyType.object,
      objectProperties: {
        'title': StringProperty('title'),
        'status': StringProperty('status'),
        'evidence': StringProperty('evidence'),
      },
    ),
    ArrayProperty(
      'followUpWorkPackages',
      itemsType: JsonPropertyType.object,
      objectProperties: {
        'index': NumberProperty('index'),
        'title': StringProperty('title'),
        'goal': StringProperty('goal'),
        'deliverable': StringProperty('deliverable'),
        'files': ArrayProperty('files', itemsType: JsonPropertyType.string),
        'hubFiles': ArrayProperty('hubFiles', itemsType: JsonPropertyType.string),
        'details': StringProperty('details'),
        'manualTasks': ArrayProperty('manualTasks', itemsType: JsonPropertyType.string),
      },
    ),
    ArrayProperty('manualTasksToVerify', itemsType: JsonPropertyType.string),
    ArrayProperty('lessonCandidates', itemsType: JsonPropertyType.string),
  ];

  @override
  String get outputName => 'gantry_review_reduce';

  @override
  String get outputDescription =>
      'Workspace-wide review verdict from the per-project mapper outputs: passed flag, seam conflicts, decision coverage table, follow-up status of a re-review, follow-up work packages, manual tasks to verify, lesson candidates.';

  /// The reducer input (no code); [decisions] become the binding-decisions
  /// block right after the intent, [coverDecisions] the decisions the
  /// coverage table must list and [reReview] the re-review block. Maps with a
  /// unit add the UNIT SEAMS block, judged like seams between projects.
  static String buildInput({
    required String intent,
    required List<ReviewMapOutput> maps,
    required String seams,
    required String finalGates,
    required bool finalGatesRed,
    required String planOverview,
    List<RunDecision> decisions = const [],
    List<RunDecision> coverDecisions = const [],
    ReReviewContext? reReview,
  }) {
    final unitMaps = [
      for (final m in maps)
        if (m.unit.isNotEmpty) m,
    ];
    final sb = StringBuffer()
      ..writeln('### REVIEW REDUCE ###')
      ..writeln('${maps.length} mapper output(s) follow; no code is attached - judge from their evidence.')
      ..writeln('### END ###')
      ..writeln()
      ..writeln('### RUN INTENT ###')
      ..writeln(intent.trim().isEmpty ? '(none)' : intent.trim())
      ..writeln('### END RUN INTENT ###');
    writeDecisionBlock(sb, decisions);
    _writeCoverDecisions(sb, 'DECISIONS TO COVER (one coverage row each)', coverDecisions);
    if (reReview != null) {
      sb
        ..writeln()
        ..write(reReview.toPromptBlock());
    }
    sb
      ..writeln()
      ..writeln('### FINAL GATE RESULTS ###')
      ..writeln(finalGatesRed ? 'At least one final gate is RED - the review cannot pass.' : 'No final gate is red.')
      ..writeln(finalGates.trim().isEmpty ? '(no gate step ran - do not count that as green)' : finalGates.trim())
      ..writeln('### END FINAL GATE RESULTS ###')
      ..writeln()
      ..writeln('### WORKSPACE SEAMS ###')
      ..writeln(seams.trim().isEmpty ? '(none declared)' : seams.trim())
      ..writeln('### END WORKSPACE SEAMS ###');
    if (unitMaps.isNotEmpty) {
      final byProject = <String, List<String>>{};
      for (final m in unitMaps) {
        final units = byProject.putIfAbsent(m.project, () => <String>[]);
        if (!units.contains(m.unit)) units.add(m.unit);
      }
      sb
        ..writeln()
        ..writeln('### $kReviewUnitSeamsHeading ###');
      for (final e in byProject.entries) {
        sb.writeln('- ${e.key}: units reviewed separately: ${e.value.join(', ')}');
      }
      sb
        ..writeln(
          'Each unit mapper saw only its own unit in full; the other units of the project and the other projects '
          'appeared to it only as surface.',
        )
        ..writeln(
          'Judge the seams between units exactly like seams between projects: cross-check each unit mapper\'s '
          'assumptions against the other units\' mappers.',
        )
        ..writeln('A contradiction is a seamConflict naming both units as project/unit.')
        ..writeln(
          'Assumptions prefixed $kUnverifiedSurfacePrefix about a unit no mapper reviewed in full are unverified. '
          'List them in the verdict and do not treat them as facts.',
        )
        ..writeln('### END $kReviewUnitSeamsHeading ###');
    }
    sb
      ..writeln()
      ..writeln(
        unitMaps.isEmpty
            ? '### MAPPER OUTPUTS (one per touched project) ###'
            : '### MAPPER OUTPUTS (one per touched project and unit) ###',
      );
    if (maps.isEmpty) sb.writeln('(no mapper output - the review cannot pass)');
    for (final m in maps) {
      sb
        ..write(m.toMarkdown())
        ..writeln();
    }
    sb
      ..writeln('### END MAPPER OUTPUTS ###')
      ..writeln()
      ..writeln('### THE WORK PLAN AS EXECUTED (overview) ###')
      ..writeln(planOverview.trim())
      ..writeln('### END WORK PLAN ###');
    return sb.toString();
  }
}
