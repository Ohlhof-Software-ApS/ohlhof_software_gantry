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
This is the REVIEW step (map). The run is implemented and gated. You review ONE project of the workspace: every file of that project is attached in full, the other projects appear only in the SURFACE MAP. The prompt names the project and contains the run intent, the binding decisions, the plan overview, the diff of this project against its base commit, the gate results of this project, the dossier summary if there was one and my focus.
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
Every finding: severity blocker (breaks the intent, the build or a gate) | major (a promised piece is missing or wrong, I would notice) | minor (cosmetic - logged only, never fixed); text; path = the file; citation = 'path:line' or 'path:line-line' into a file attached in full to THIS call. Gantry drops findings and citations that point at a file that is not attached in full or outside its lines - they are never acted on.
<important>No taste review: if it is not in the intent, the plan, the decisions or my focus, it is not a finding. Cite, do not impress. Do not judge the other projects - assume, and write the assumption down.</important>
[/tasks]
[output]
findings => severity, text, path, citation;
assumptionsAboutOtherModules => one sentence each;
decisionContributions => decisionId, contribution, citation, test; empty when no decisions are listed;
summary => short markdown;
[/output]
''';

const String _kReviewReduceInstructions = '''
$kGantryPreamble
[context]
This is the REVIEW step (reduce). Every touched project was reviewed by a mapper that saw only its own project in full. The prompt contains all mapper outputs (findings and decision contributions whose citations Gantry already validated, assumptions about the other modules), the workspace seams, the final gate results, the run intent, the binding decisions and the plan overview. No code is attached - your job is the picture the mappers could not see.
[/context]
[goal]
The verdict on the whole change: do the projects fit together at the seams, is the intent reachable, is every binding decision really covered - plus the follow-up work packages for the real gaps and the lessons worth keeping.
[/goal]
[tasks]
1. Gates first: a red final gate means NOT PASSED, whatever else checks out - Gantry enforces this regardless of your answer.
2. Seams: cross-check the assumption lists against each other and against the workspace seams. An assumption one mapper makes that the other project contradicts is a seam conflict - one line each in seamConflicts, naming both sides.
3. Intent: reachable end to end across the projects given the findings and the seams? Trace it.
4. Findings: merge the blockers and majors, drop duplicates, keep the paths. Minors go into the verdict only.
5. Coverage: one coverage row per decision listed under DECISIONS TO COVER (none listed: an empty list). Merge the mappers' decision contributions across the projects: status covered (implemented AND a test exercises it), partial (implemented but no test exercises it, or only part of it is implemented), uncovered (nothing implements it, or the only 'implementation' is a safety assertion or check that can never fail). evidence = the path:line citations from the mapper contributions that prove it (Gantry validates them; a covered row without a valid citation becomes partial); note = one sentence.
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
followUpWorkPackages => blockers/majors/coverage gaps only, plan-package shape;
manualTasksToVerify => manual steps to check;
lessonCandidates => short durable lessons;
[/output]
''';

/// One finding of a review mapper.
class ReviewFinding {
  /// Creates a finding.
  const ReviewFinding({required this.severity, required this.text, this.path = '', this.citation = '', this.project = ''});

  /// Parses one mapper finding; unknown severities become minor, an empty
  /// path is taken from the citation.
  factory ReviewFinding.fromJson(Map<String, dynamic> json, {String project = ''}) {
    final sev = _s(json['severity']).toLowerCase();
    final citation = _s(json['citation']);
    var path = normalizeRelPath(_s(json['path']));
    if (path.isEmpty) path = CitationValidator.parse(citation)?.path ?? '';
    return ReviewFinding(
      severity: kReviewSeverities.contains(sev) ? sev : 'minor',
      text: _s(json['text']),
      path: path,
      citation: citation,
      project: project,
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

  /// True for blocker and major findings.
  bool get isFollowUpWorthy => severity != 'minor';

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'severity': severity,
    'text': text,
    'path': path,
    'citation': citation,
    'project': project,
  };

  /// `- [major] text (path) @ citation`.
  String toPromptLine() =>
      '- [$severity] $text${path.isEmpty ? '' : ' ($path)'}${citation.isEmpty ? '' : ' @ $citation'}';
}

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

/// The output of one review mapper (one project).
class ReviewMapOutput {
  /// Creates an output.
  const ReviewMapOutput({
    required this.project,
    this.findings = const [],
    this.assumptions = const [],
    this.summary = '',
    this.rejectedCount = 0,
    this.contributions = const [],
  });

  /// Parses the mapper JSON for [project].
  static ReviewMapOutput parse(Map<String, dynamic> json, {required String project}) {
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
    );
  }

  /// The reviewed project.
  final String project;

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
  );

  /// A copy with the validated [kept] decision contributions.
  ReviewMapOutput withContributions(List<ReviewDecisionContribution> kept) => ReviewMapOutput(
    project: project,
    findings: findings,
    assumptions: assumptions,
    summary: summary,
    rejectedCount: rejectedCount,
    contributions: kept,
  );

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'project': project,
    'findings': [for (final f in findings) f.toJson()],
    'assumptionsAboutOtherModules': assumptions,
    'decisionContributions': [for (final c in contributions) c.toJson()],
    'summary': summary,
    'rejectedCount': rejectedCount,
  };

  /// The block the reducer sees for this project.
  String toMarkdown() {
    final sb = StringBuffer()
      ..writeln('## Project: $project')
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
/// judged it not passed, a finding has a severity in [failOn], a seam conflict
/// is open (counts as major), a coverage row is uncovered, or a coverage row
/// is partial (counts as major).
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
  for (final f in findings) {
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

/// Stage `review_map`: one project in full -> cited findings + assumptions.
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
      'Review of one project: findings by severity with path:line citations, assumptions about the other modules, per-decision contributions, summary.';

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
  /// [decisions] become the binding-decisions block after the intent and
  /// [coverDecisions] the decisions the mapper reports contributions for.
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
  }) {
    final sb = StringBuffer()
      ..writeln('### REVIEW MAP — project $project ###')
      ..writeln('You review ONLY this project. Every file of it is attached in full; other projects appear only in the SURFACE MAP.')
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
  });

  static final RegExp _severityPrefix = RegExp(r'^\s*\[(blocker|major)\]', caseSensitive: false);

  /// Parses the reducer JSON (passed accepts 1, true or "1").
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
    );
  }

  /// Markdown verdict.
  final String verdict;

  /// The (enforced) pass flag.
  final bool passed;

  /// Seam conflicts.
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
  );

  /// The honest oracle: the coverage table is normalized to one row per
  /// deliverable decision of [decisions], the pass flag comes from
  /// [computeReviewVerdict] over [findings], the seam conflicts, the coverage
  /// and [failOn]; follow-ups are kept only with a blocker or major title
  /// prefix and only when a blocker/major finding, a seam conflict or a
  /// coverage gap exists.
  ReviewReduceOutput enforce({
    required bool finalGatesRed,
    required List<ReviewFinding> findings,
    List<String> failOn = kDefaultReviewFailOn,
    List<RunDecision> decisions = const [],
  }) {
    final notes = <String>[];
    final normalized = ReviewCoverageRow.normalize(coverage, decisions);
    notes.addAll(normalized.notes);
    final rows = normalized.rows;
    final result = computeReviewVerdict(
      finalGatesRed: finalGatesRed,
      findings: findings,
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
    final blockerOrMajor = findings.where((f) => f.isFollowUpWorthy).length;
    final gaps = rows.where((r) => !r.isCovered).length;
    final allow = blockerOrMajor > 0 || seamConflicts.isNotEmpty || gaps > 0;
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
    return ReviewReduceOutput(
      verdict: verdict,
      passed: result.passed,
      seamConflicts: seamConflicts,
      followUps: kept,
      droppedFollowUps: dropped,
      manualTasksToVerify: manualTasksToVerify,
      lessonCandidates: lessonCandidates,
      toolNotes: notes,
      coverage: rows,
      reducerPassed: reducerPassed,
      verdictReasons: result.reasons,
    );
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
      'Workspace-wide review verdict from the per-project mapper outputs: passed flag, seam conflicts, decision coverage table, follow-up work packages, manual tasks to verify, lesson candidates.';

  /// The reducer input (no code); [decisions] become the binding-decisions
  /// block right after the intent and [coverDecisions] the decisions the
  /// coverage table must list.
  static String buildInput({
    required String intent,
    required List<ReviewMapOutput> maps,
    required String seams,
    required String finalGates,
    required bool finalGatesRed,
    required String planOverview,
    List<RunDecision> decisions = const [],
    List<RunDecision> coverDecisions = const [],
  }) {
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
    sb
      ..writeln()
      ..writeln('### FINAL GATE RESULTS ###')
      ..writeln(finalGatesRed ? 'At least one final gate is RED - the review cannot pass.' : 'No final gate is red.')
      ..writeln(finalGates.trim().isEmpty ? '(no gate step ran - do not count that as green)' : finalGates.trim())
      ..writeln('### END FINAL GATE RESULTS ###')
      ..writeln()
      ..writeln('### WORKSPACE SEAMS ###')
      ..writeln(seams.trim().isEmpty ? '(none declared)' : seams.trim())
      ..writeln('### END WORKSPACE SEAMS ###')
      ..writeln()
      ..writeln('### MAPPER OUTPUTS (one per touched project) ###');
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
