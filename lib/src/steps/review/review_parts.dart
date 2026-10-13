import 'package:ohlhof_software_ai_core/call.dart' show StructuredCallPart;
import 'package:ohlhof_software_ai_core/schema.dart';

import '../../config/plan_config.dart';
import '../../config/validation.dart';
import '../../context/decision_block.dart';
import '../../context/surface_map.dart';
import '../implement/implement_parts.dart' show kGantryPreamble;
import 'citation_validator.dart';

/// Review severities; minors are logged only.
const List<String> kReviewSeverities = ['blocker', 'major', 'minor'];

String _s(Object? v) => v == null || v is Map || v is List ? '' : '$v'.trim();

List<String> _strings(Object? raw) => [
  if (raw is List)
    for (final x in raw)
      if (_s(x).isNotEmpty) _s(x),
];

const String _kReviewMapInstructions = '''
$kGantryPreamble
[context]
This is the REVIEW step (map). The run is implemented and gated. You review ONE project of the workspace: every file of that project is attached in full, the other projects appear only in the SURFACE MAP. The prompt names the project and contains the run intent, the plan overview, the diff of this project against its base commit, the gate results of this project, the dossier summary if there was one and my focus.
[/context]
[goal]
Tell me whether THIS project does what the intent and the plan say - with path:line citations, not impressions - and write down every assumption you make about the other projects, so the reducer can check the seams.
[/goal]
[tasks]
Check, in this order:
1. Red gates first: a red gate in this project is a blocker finding.
2. The intent and the work packages as far as they live in this project: trace them through the code, do not assume.
3. Executor claims: the diff and the comments may contain words like "harmless", "temporary", "for the review stage", "not needed", "handled later", "covered elsewhere". Treat every such claim as unverified until you can cite the line that proves it; an unproven claim that hides a gap is a finding.
4. Real-runtime evidence: for every route, endpoint, screen or CLI command this change adds or alters, is there a test that exercises it the way it runs for real (the real route and handler wiring, not only a helper unit)? A changed route without such a test is a major finding naming the route.
5. Seams: every place this project talks to another project (HTTP calls, DTOs, events, imports from the surface map). For each write one line into assumptionsAboutOtherModules: "I assume <the other side> <does X>".
6. Consistency inside the project: dangling imports, calls to members the surface map does not show, duplicated helpers, obvious compile breakers.
Every finding: severity blocker (breaks the intent, the build or a gate) | major (a promised piece is missing or wrong, I would notice) | minor (cosmetic - logged only, never fixed); text; path = the file; citation = 'path:line' or 'path:line-line' into a file attached in full to THIS call. Gantry drops findings whose citation points at a file that is not attached in full or outside its lines - they are never acted on.
<important>No taste review: if it is not in the intent, the plan or my focus, it is not a finding. Cite, do not impress. Do not judge the other projects - assume, and write the assumption down.</important>
[/tasks]
[output]
findings => severity, text, path, citation;
assumptionsAboutOtherModules => one sentence each;
summary => short markdown;
[/output]
''';

const String _kReviewReduceInstructions = '''
$kGantryPreamble
[context]
This is the REVIEW step (reduce). Every touched project was reviewed by a mapper that saw only its own project in full. The prompt contains all mapper outputs (findings whose citations Gantry already validated, assumptions about the other modules), the workspace seams, the final gate results, the run intent and the plan overview. No code is attached - your job is the picture the mappers could not see.
[/context]
[goal]
The verdict on the whole change: do the projects fit together at the seams, is the intent reachable - plus the follow-up work packages for the real gaps and the lessons worth keeping.
[/goal]
[tasks]
1. Gates first: a red final gate means NOT PASSED, whatever else checks out - Gantry enforces this regardless of your answer.
2. Seams: cross-check the assumption lists against each other and against the workspace seams. An assumption one mapper makes that the other project contradicts is a seam conflict - one line each in seamConflicts, naming both sides.
3. Intent: reachable end to end across the projects given the findings and the seams? Trace it.
4. Findings: merge the blockers and majors, drop duplicates, keep the paths. Minors go into the verdict only.
verdict (markdown): findings by severity, seam conflicts, the intent traced, what is fine.
passed = 1 only when all final gates are green, no blocker is open and no seam conflict is open.
followUpWorkPackages: only for blockers and majors, title prefixed [blocker] or [major]; self-contained details, exact '<project>/...' paths inside the write scopes (never manifests), hub files, manual tasks. Gantry drops every follow-up without such a prefix and all follow-ups when no blocker/major finding and no seam conflict exists. An empty list is a fine answer.
manualTasksToVerify: manual steps I must have done for this to work (env vars, assets, migrations).
lessonCandidates: 0-5 durable one-sentence lessons for the workspace knowledge (a convention that was violated, a trap that cost a fix round) - no run-specific detail.
<important>Judge from the mappers' evidence; a claim without a citation is not established. No taste review. Minors never become follow-ups.</important>
[/tasks]
[output]
verdict => markdown;
passed => 1 or 0;
seamConflicts => one line each, both sides named;
followUpWorkPackages => blockers/majors only, plan-package shape;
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

/// The output of one review mapper (one project).
class ReviewMapOutput {
  /// Creates an output.
  const ReviewMapOutput({
    required this.project,
    this.findings = const [],
    this.assumptions = const [],
    this.summary = '',
    this.rejectedCount = 0,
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

  /// A copy with the validated [kept] findings.
  ReviewMapOutput withFindings(List<ReviewFinding> kept, {int rejectedCount = 0}) => ReviewMapOutput(
    project: project,
    findings: kept,
    assumptions: assumptions,
    summary: summary,
    rejectedCount: rejectedCount,
  );

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'project': project,
    'findings': [for (final f in findings) f.toJson()],
    'assumptionsAboutOtherModules': assumptions,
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
    return sb.toString();
  }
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
    StringProperty('summary'),
  ];

  @override
  String get outputName => 'gantry_review_map';

  @override
  String get outputDescription =>
      'Review of one project: findings by severity with path:line citations, assumptions about the other modules, summary.';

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

  /// The mapper input; the project files and the surface travel separately
  /// and [decisions] become the binding-decisions block after the intent.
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
      seamConflicts: _strings(json['seamConflicts']),
      followUps: ups,
      manualTasksToVerify: _strings(json['manualTasksToVerify']),
      lessonCandidates: _strings(json['lessonCandidates']),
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

  /// The honest oracle: a red final gate forces NOT PASSED; follow-ups are
  /// kept only with a [blocker]/[major] title prefix and only when a
  /// blocker/major finding or a seam conflict exists.
  ReviewReduceOutput enforce({required bool finalGatesRed, required int blockerOrMajorFindings}) {
    final notes = <String>[];
    var ok = passed;
    if (finalGatesRed) {
      if (ok) notes.add('the reducer said passed, but a final gate is red - NOT PASSED (tool-enforced)');
      ok = false;
    }
    final allow = blockerOrMajorFindings > 0 || seamConflicts.isNotEmpty;
    final kept = <PlanWorkPackage>[];
    final dropped = <String>[];
    for (final wp in followUps) {
      if (!allow) {
        dropped.add(wp.title);
        continue;
      }
      if (!_severityPrefix.hasMatch(wp.title)) {
        dropped.add(wp.title);
        continue;
      }
      kept.add(wp);
    }
    if (dropped.isNotEmpty) {
      notes.add(
        allow
            ? '${dropped.length} follow-up(s) without a [blocker]/[major] prefix dropped - minors never become follow-ups'
            : '${dropped.length} follow-up(s) dropped - no blocker/major finding and no seam conflict exists',
      );
    }
    return ReviewReduceOutput(
      verdict: verdict,
      passed: ok,
      seamConflicts: seamConflicts,
      followUps: kept,
      droppedFollowUps: dropped,
      manualTasksToVerify: manualTasksToVerify,
      lessonCandidates: lessonCandidates,
      toolNotes: notes,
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
      'Workspace-wide review verdict from the per-project mapper outputs: passed flag, seam conflicts, follow-up work packages, manual tasks to verify, lesson candidates.';

  /// The reducer input (no code); [decisions] become the binding-decisions
  /// block right after the intent.
  static String buildInput({
    required String intent,
    required List<ReviewMapOutput> maps,
    required String seams,
    required String finalGates,
    required bool finalGatesRed,
    required String planOverview,
    List<RunDecision> decisions = const [],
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
